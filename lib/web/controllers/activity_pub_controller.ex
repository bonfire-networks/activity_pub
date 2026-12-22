defmodule ActivityPub.Web.ActivityPubController do
  @moduledoc """

  Endpoints for serving objects and collections, so the ActivityPub API can be used to read information from the server.

  Even though we store the data in AS format, some changes need to be applied to the entity before serving it in the AP REST response. This is done in `ActivityPub.Web.ActivityPubView`.
  """

  use ActivityPub.Web, :controller

  import Untangle
  import ActivityPub.Config

  alias ActivityPub.Config
  alias ActivityPub.Actor
  # alias ActivityPub.Federator.Fetcher
  alias ActivityPub.Object
  alias ActivityPub.Utils
  alias ActivityPub.Federator.Transformer
  alias ActivityPub.Federator.Adapter
  # alias ActivityPub.Instances
  # alias ActivityPub.Safety.Containment

  alias ActivityPub.Web.ActorView
  # alias ActivityPub.Federator
  alias ActivityPub.Web.ObjectView

  plug :rate_limit,
    key_prefix: :api,
    scale_ms: 120_000,
    limit: 3000

  # when action == :object

  def ap_route_helper(uuid) do
    ap_base_path = System.get_env("AP_BASE_PATH", "/pub")

    "#{ActivityPub.Web.base_url()}#{ap_base_path}/objects/#{uuid}"
  end

  def object(conn, %{"uuid" => uuid}) do
    cond do
      get_format(conn) == "html" ->
        ActivityPub.Web.RedirectController.object(conn, %{"uuid" => uuid})

      Config.federating?() != false ->
        json_object_with_cache(conn, uuid)

      true ->
        Utils.error_json(conn, "this instance is not currently federating", 403)
    end
  end

  @doc """
  The same stored activity as `object/2`, rendered in its FEP-1b12 shape (announcing the activity rather than the object).

  A group relay is delivered as both shapes, because the threadiverse accepts only the wrapped one and the Pleroma/Misskey/GoToSocial family only the other. Both ids therefore have to resolve, and each has to return what was delivered under it: a receiver that re-fetched this id and got the object form would get back exactly the shape it could not parse.

  One stored row, two ids, the path choosing the rendering.
  """
  def activity_object(conn, %{"uuid" => uuid}) do
    cond do
      get_format(conn) == "html" ->
        ActivityPub.Web.RedirectController.object(conn, %{"uuid" => uuid})

      Config.federating?() != false ->
        # take the CACHED compat json and transform that, rather than caching a second shape: both ids key on the same uuid, so a second entry would need a variant dimension in shared cache code, and without one the first shape fetched is served for the other. Transforming costs a single lookup for the `Create`, on a path that is rarely hit since the threadiverse trusts a relayed activity inline and Mastodon re-fetches the OBJECT rather than the announce
        with {:ok, %{json: json, meta: meta}} <-
               Utils.get_with_cache(&object_json/2, :ap_object_cache, :json, uuid, []),
             %{} = wrapped <- Transformer.wrapped_relay_data(json) do
          maybe_return_json(conn, meta, wrapped, [])
        else
          _ -> Utils.error_json(conn, "not found", 404)
        end

      true ->
        Utils.error_json(conn, "this instance is not currently federating", 403)
    end
  end

  def json_object_with_cache(conn \\ nil, id, opts \\ [])

  def json_object_with_cache(conn_or_nil, id, opts) do
    Utils.json_with_cache(
      conn_or_nil,
      &object_json/2,
      :ap_object_cache,
      id,
      &maybe_return_json/4,
      opts
    )
  end

  defp maybe_return_json(conn, meta, json, opts) do
    # debug(json)

    is_deletion? = is_in(json["type"], ["Delete", "Tombstone"])

    if is_deletion? || opts[:exporting] == true ||
         may_serve_actor?(Map.get(json, "actor"), conn) do
      # If published date is in the future, do not return the object
      published_in_future? =
        case is_deletion? || json["published"] do
          true ->
            false

          nil ->
            false

          date when is_binary(date) ->
            case DateTime.from_iso8601(date) do
              {:ok, dt, _} -> DateTime.compare(dt, DateTime.utc_now()) == :gt
              _ -> false
            end

          _ ->
            false
        end

      if published_in_future? do
        Utils.error_json(conn, "not found", 404)
      else
        return_json_gone_if_tombstone(conn, meta, json)
      end
    else
      Utils.error_json(conn, "this actor is not currently federating", 403)
    end
  end

  # a deleted object or actor answers 410 Gone with its Tombstone as the body, as Mastodon does: some software treats 404 as "try later"
  defp return_json_gone_if_tombstone(conn, meta, json, _opts \\ []) do
    conn =
      if json["type"] == "Tombstone",
        do: Plug.Conn.put_status(conn, :gone),
        else: conn

    Utils.return_json(conn, meta, json)
  end

  defp object_json([json: id], opts) when is_binary(id) do
    #  TODO: support prefixed UUIDs?
    if Utils.is_ulid?(id) do
      debug(id, "querying by pointer - handle local objects")

      #  true <- object.id != id, # huh?
      #  current_user <- Map.get(conn.assigns, :current_user, nil) |> debug("current_user"), # TODO: should/how users make authenticated requested?
      # || Containment.visible_for_user?(object, current_user)) |> debug("public or visible for current_user?") 
      maybe_object_json(
        Object.get_cached!(pointer: id) ||
          Object.get_cached!(ap_id: ap_route_helper(id)) ||
          Adapter.maybe_publish_object(id, opts |> Keyword.put(:manually_fetching?, true)),
        opts
      )
    else
      debug(id, "query by ap_id based on UUID")

      ap_id =
        ap_route_helper(id)
        |> debug("resolved AP id")

      maybe_object_json(Object.get_cached!(ap_id: ap_id) |> debug("object from cache"), opts)
    end
    |> debug("generated json for cache")
  end

  defp object_json([json: %ActivityPub.Object{} = object], opts) do
    maybe_object_json(
      object,
      opts
    )
  end

  defp maybe_object_json(%{public: true} = object, opts) do
    # debug(object)
    {:ok,
     %{
       json: ObjectView.render("object.json", %{object: object, opts: opts}),
       meta: %{updated_at: object.updated_at}
     }}
  end

  defp maybe_object_json(%{data: %{"type" => type}} = object, opts)
       when is_in(type, ["Accept", "Undo", "Delete", "Tombstone"]) do
    debug(
      "workaround for being able to delete, and accept follow and unfollow without HTTP Signatures"
    )

    {:ok,
     %{
       json: ObjectView.render("object.json", %{object: object, opts: opts}),
       meta: %{updated_at: object.updated_at}
     }}
  end

  defp maybe_object_json({:ok, object}, opts) do
    maybe_object_json(object, opts)
  end

  defp maybe_object_json(%Object{}, _opts) do
    # TODO: support authenticated fetching for non-public objects (especially needed for C2S)
    warn(
      "someone attempted to fetch a non-public object, we acknowledge its existence but do not return it"
    )

    {:error, 401, "authentication required"}
  end

  defp maybe_object_json(other, _opts) do
    debug(other, "Pointable not found")
    {:error, 404, "not found"}
  end

  def actor(conn, %{"username" => username}) do
    cond do
      get_format(conn) == "html" ->
        ActivityPub.Web.RedirectController.actor(conn, %{"username" => username})

      may_serve_actor?(username, conn) ->
        maybe_canonical_redirect(conn, username) || actor_with_cache(conn, username)

      true ->
        Utils.error_json(conn, "this instance is not currently federating", 403)
    end
  end

  # 301 a non-canonical ULID/username actor URL to its canonical form, so remotes that key actors by fetch URL never end up with duplicates. The cached Actor's `ap_id` IS the canonical URL (generated per the ULID cutoff). Scoped to ULID-vs-username mismatches only, existing non-canonical aliases (`/actor/:username`, `/users/:username`) keep serving 200.
  defp maybe_canonical_redirect(conn, username) do
    with {:ok, %{ap_id: ap_id}} when is_binary(ap_id) <- Actor.get_cached(username: username),
         canonical_path when is_binary(canonical_path) <- URI.parse(ap_id).path,
         true <- conn.request_path != canonical_path,
         true <- ulid_actor_path?(conn.request_path) or ulid_actor_path?(canonical_path) do
      conn
      |> put_status(:moved_permanently)
      |> redirect(external: ap_id)
      |> halt()
    else
      _ -> nil
    end
  end

  defp ulid_actor_path?(path) when is_binary(path),
    do: String.contains?(path, ["/person/", "/group/", "/application/"])

  defp ulid_actor_path?(_), do: false

  # ULID-based actor URLs (/pub/person|group|application/:id) resolve the actor by
  # pointer id, then reuse the username-keyed serving/collection logic. The served actor JSON
  # carries the canonical (ULID) `id`, and `maybe_canonical_redirect` (in the username actions)
  # 301s any non-canonical URL form to the canonical one so remotes never dup the actor.
  def actor_by_id(conn, %{"id" => id} = params),
    do: delegate_by_actor_id(conn, id, params, &actor/2)

  def following_by_id(conn, %{"id" => id} = params),
    do: delegate_by_actor_id(conn, id, params, &following/2)

  def followers_by_id(conn, %{"id" => id} = params),
    do: delegate_by_actor_id(conn, id, params, &followers/2)

  def outbox_by_id(conn, %{"id" => id} = params),
    do: delegate_by_actor_id(conn, id, params, &outbox/2)

  def maybe_inbox_by_id(conn, %{"id" => id} = params),
    do: delegate_by_actor_id(conn, id, params, &maybe_inbox/2)

  def mls_messages_by_id(conn, %{"id" => id} = params),
    do: delegate_by_actor_id(conn, id, params, &mls_messages/2)

  defp delegate_by_actor_id(conn, id, params, fun) do
    case Actor.get_cached(pointer: id) do
      {:ok, %{username: username} = actor} when is_binary(username) ->
        fun.(conn, Map.put(params, "username", local_tombstone_username(actor) || username))

      _ ->
        case local_tombstone_username(local_tombstone_by_ap_id(conn, id)) do
          username when is_binary(username) -> fun.(conn, Map.put(params, "username", username))
          nil -> Utils.error_json(conn, "not found", 404)
        end
    end
  end

  # a deleted local actor's tombstone can lose its link to the actor's id: `pointer_id` is set null when the actor's pointer row is deleted, as it is for a deleted user. Its AP id is the id URL (for actors created since the ULID cutoff), so it is found by that instead
  # public, as `EnsureHTTPSignaturePlug` finds a deleted actor's tombstone the same way before the controller runs
  # defp local_tombstone_by_ap_id(conn, id) do
  @doc false
  def local_tombstone_by_ap_id(conn, id) do
    with [segment | _] <- conn.path_info |> Enum.take_while(&(&1 != id)) |> Enum.reverse(),
         {:ok, %Object{local: true, data: %{"type" => "Tombstone"}} = tombstone} <-
           Object.get_cached(ap_id: "#{Utils.ap_base_url()}/#{segment}/#{id}") do
      tombstone
    else
      _ -> nil
    end
  end

  # a deleted local actor is found by pointer as its tombstone, formatted like a remote actor, so its username is `name@host`, while the username routes look a local one up by its bare name (`actor_json/1` finds the tombstone by `preferredUsername`). Without this a peer re-fetching a deleted actor by its id URL, its AP id since the ULID cutoff, gets a "not found" instead of the tombstone. Only for a local tombstone: for a remote actor the bare name could be someone else here
  defp local_tombstone_username(%{
         local: true,
         data: %{"type" => "Tombstone", "preferredUsername" => username}
       })
       when is_binary(username),
       do: username

  defp local_tombstone_username(_), do: nil

  defp actor_with_cache(conn, username) do
    Utils.json_with_cache(
      conn,
      &actor_json/1,
      :ap_actor_cache,
      username,
      &return_json_gone_if_tombstone/4
    )
  end

  defp actor_json(json: username) do
    with {:ok, actor} <- Actor.get_cached(username: username) do
      {:ok,
       %{
         json: ActorView.render("actor.json", %{actor: actor}),
         meta: %{updated_at: actor.updated_at}
       }}
    else
      _ ->
        with {:ok, actor} <- Object.get_cached(username: username, local: true) do
          # for Tombstone
          {:ok,
           %{
             json: ActorView.render("actor.json", %{actor: actor}),
             meta: %{updated_at: actor.updated_at}
           }}
        else
          _ ->
            {:error, 404, "not found"}
        end
    end
  end

  def following(conn, %{"username" => username} = params) do
    with {:ok, actor} <- Actor.get_cached(username: username),
         true <- may_serve_actor?(actor, conn) do
      conn
      |> put_resp_content_type("application/activity+json")
      |> put_view(ActorView)
      |> render("following.json", %{actor: actor, page: page_number(params["page"])})
    else
      # not servable, or not found: the same answer for both, so a refusal says nothing a missing actor wouldn't
      _ -> Utils.error_json(conn, "not found", 404)
    end
  end

  def followers(conn, %{"username" => username} = params) do
    with {:ok, actor} <- Actor.get_cached(username: username),
         true <- may_serve_actor?(actor, conn) do
      conn
      |> put_resp_content_type("application/activity+json")
      |> put_view(ActorView)
      |> render("followers.json", %{actor: actor, page: page_number(params["page"])})
    else
      _ -> Utils.error_json(conn, "not found", 404)
    end
  end

  def outbox(conn, %{"username" => username} = params) do
    with {:ok, actor} <- Actor.get_cached(username: username),
         true <- may_serve_actor?(actor, conn) do
      conn
      |> put_resp_content_type("application/activity+json")
      |> put_view(ObjectView)
      |> render("outbox.json", %{actor: actor, page: page_number(params["page"])})
    else
      e ->
        warn(e, "Outbox of an actor that is not servable, or not found")
        Utils.error_json(conn, "not found", 404)
    end
  end

  def collection(conn, %{"type" => type, "uuid" => uuid} = params) do
    with {:ok, collection} <- get_servable_collection(type, uuid, conn) do
      conn
      |> put_resp_content_type("application/activity+json")
      |> put_view(ObjectView)
      |> render("collection.json", %{
        collection: collection,
        page: page_number(params["page"]),
        embed: params["embed"] == "true",
        # who signed the request, if anyone: a host may list a collection to some requesters only
        requester: conn.assigns[:current_actor]
      })
    else
      e ->
        error(e, "Invalid collection")
        Utils.error_json(conn, "Not Found", 404)
    end
  end

  # Serve an already-persisted collection by id, or build one for a servable singleton-per-actor
  # collection of a local actor. Store-vs-adapter ownership is inferred cheaply (no member queries).
  defp get_servable_collection(type, uuid, conn) do
    id = ActivityPub.Utils.collection_ap_id(type, uuid)

    case Object.get_cached(ap_id: id) do
      {:ok, %Object{} = collection} ->
        {:ok, collection}

      _ ->
        case build_servable_collection(type, uuid, conn) do
          %Object{} = collection -> {:ok, collection}
          _ -> {:error, :not_found}
        end
    end
  end

  defp build_servable_collection(type, uuid, conn) do
    # only singleton-per-actor collections (uuid = owner actor id) are served here; non-singleton
    # types fall through to 404
    with true <- Config.type_in?(type, :singleton_collection_types),
         {:ok, %{local: true} = actor} <- Actor.get_cached(pointer: uuid),
         true <- may_serve_actor?(actor.username, conn) do
      if ActivityPub.Federator.Adapter.adapter_handles?({:collection, type}) do
        # adapter/extension-owned (e.g. Pins/featured): synthesise an envelope; membership comes
        # from the adapter (no persisted store object needed)
        coll_type =
          if Config.type_in?(type, :ordered_collection_types),
            do: "OrderedCollection",
            else: "Collection"

        %Object{
          data: %{
            "id" => ActivityPub.Utils.collection_ap_id(type, uuid),
            "type" => coll_type,
            "attributedTo" => actor.ap_id
          }
        }
      else
        # store-backed (e.g. keyPackages): persist a metadata object (anchors membership FK)
        case ActivityPub.GenericCollectionStore.get_or_create_collection(type, uuid, actor.ap_id) do
          {:ok, collection} -> collection
          _ -> nil
        end
      end
    else
      _ -> nil
    end
  end

  def shared_outbox(conn, params) do
    if Config.env() != :prod and Config.federating?() do
      conn
      |> put_resp_content_type("application/activity+json")
      |> put_view(ObjectView)
      |> render("outbox.json", %{outbox: :shared_outbox, page: page_number(params["page"])})
    else
      Utils.error_json(conn, "Not allowed", 400)
    end
  end

  def maybe_inbox(conn, %{"username" => request_username} = params) do
    # Check if this is a C2S request with Bearer token

    with %{username: current_username} = current_actor <- conn.assigns[:current_actor],
         true <- current_username == request_username do
      # {:ok, actor} <- Actor.get_cached(username: username),
      # ["Bearer " <> _token] <-  get_req_header(conn, "authorization") do

      # For C2S requests with Bearer token, render the shared inbox for now
      # TODO: This is a minimal implementation - should check token validity and show user-specific inbox
      conn
      |> put_resp_content_type("application/activity+json")
      |> put_view(ObjectView)
      |> render("inbox.json", %{actor: current_actor, page: page_number(params["page"])})
    else
      false ->
        warn(
          conn.assigns[:current_actor],
          "Requested user `#{request_username}` does not match current_actor username"
        )

        Utils.error_json(
          conn,
          "this API endpoint only accepts POST requests, or authenticated GET requests",
          403
        )

      e ->
        warn(e, "Not a C2S request with Bearer token")
        # This is a federation request - return error for GET
        Utils.error_json(
          conn,
          "this API endpoint only accepts POST requests, or authenticated GET requests",
          403
        )
    end
  end

  def maybe_inbox(conn, params) do
    if Config.env() != :prod and Config.federating?() do
      conn
      |> put_resp_content_type("application/activity+json")
      |> put_view(ObjectView)
      |> render("inbox.json", %{inbox: :shared_inbox, page: page_number(params["page"])})
    else
      Utils.error_json(conn, "this API path only accepts POST requests", 403)
    end
  end

  # MLS-over-ActivityPub `mls:messages`: the actor's received MLS activities, so an E2EE client can skip
  # scanning the inbox. Owner-only (like the inbox), since the envelope metadata is private even though
  # payloads are encrypted.
  def mls_messages(conn, %{"username" => request_username} = params) do
    with %{username: current_username} = current_actor <- conn.assigns[:current_actor],
         true <- current_username == request_username do
      conn
      |> put_resp_content_type("application/activity+json")
      |> put_view(ObjectView)
      |> render("mls_messages.json", %{
        actor: current_actor,
        page: page_number(params["page"]),
        paged: Map.has_key?(params, "page")
      })
    else
      _ ->
        Utils.error_json(
          conn,
          "this endpoint only accepts authenticated GET requests by the owner",
          403
        )
    end
  end

  # `local_actor` is a loaded actor where the route has one (passed on whole, so the host starts from the character it carries rather than looking it up again), else its username or AP id
  defp may_serve_actor?(local_actor, conn) do
    # the local actor whose data is being served is the LOCAL party (`by_actor`); the requesting
    # actor (from the HTTP signature, may be nil) is the `subject` checked against. This honors the
    # served actor's own per-user federation setting (e.g. `user_federating: false`) and "does this
    # actor allow the requester", matching the by_actor=local / subject=remote convention elsewhere.
    Adapter.federate_actor?(
      Map.get(conn.assigns, :current_user) || Map.get(conn.assigns, :current_actor),
      :out,
      local_actor
    ) != false
  end

  defp page_number("true"), do: 1

  # untrusted input: a page < 1 reaches SQL as a negative OFFSET (rejected by Postgres) and
  # `Integer.parse/1` returns a bare `:error` for junk — both become page 1 rather than a 500.
  defp page_number(page) when is_binary(page) do
    case Integer.parse(page) do
      {n, _} when n > 0 -> n
      _ -> 1
    end
  end

  defp page_number(_), do: nil
end
