defmodule ActivityPub.Actor do
  @moduledoc """
  An ActivityPub Actor type and functions for dealing with actors.

  See [4. Actors](https://www.w3.org/TR/activitypub/#actors) in the
  ActivityPub specification for more information on Actors.
  """
  import ActivityPub.Utils
  use Arrows
  import Untangle
  # import Ecto.Query

  alias ActivityPub.Config
  import ActivityPub.Config, only: [is_in: 2]

  alias ActivityPub.Actor
  alias ActivityPub.Federator.Adapter
  alias ActivityPub.Federator.Fetcher
  alias ActivityPub.Safety.Keys
  alias ActivityPub.Federator.WebFinger
  alias ActivityPub.Object
  alias ActivityPub.Utils

  @typedoc """
  Your app's internal ID for an `Actor`.

  ## Examples

      "c1688a22-4e9c-42d7-935b-1f17e1d0cf58"

      "1234"
  """
  @type id :: String.t()

  @typedoc """
  The ActivityPub ID of an object, which must be a publicly-dereferencable URI,
  or `nil` if the object is anonymous.

  Note that since the URI must be publicly-dereferencable,
  you should set this value to `ActivityPub.Federator.Adapter.base_url() <> ~p"/pub/actors/\#{username}"`.
  This path is defined in `ActivityPub.Web.Endpoint` and serves data provided
  by the functions in `ActivityPub.Federator.Adapter`.

  See section [3.1 Object Identifiers](https://www.w3.org/TR/activitypub/#obj-id)
  in the ActivityPub spec for more information on the format.

  ## Examples

      "https://kenzoishii.example.com/"

      "http://localhost:4000/pub/actors/rosa"
  """
  @type ap_id :: String.t()

  @typedoc """
  An `Actor`'s user name, used as part of its ActivityPub ID.

  ## Examples

      "alyssa"

      "ben"
  """
  @type username :: String.t()

  @typedoc """
  A ULID ID (eg. using the `Needle.ULID`library) that links an `Actor` to its object in the app's database.
  """
  @type pointer_id :: String.t()

  @typedoc """
  An association (by default a `Needle.Pointer`) that references an `Actor`.

  Pointers consist of a table ID, referencing a database table,
  and a pointer ID, referencing a row in that table.
  Table and pointer IDs are both `Pointers.ULID` strings, which is UUID-like.
  """
  @type pointer :: String.t()

  @typedoc """
  An ActivityPub Actor.
  """
  @type t :: %Actor{
          id: id() | nil,
          data: map(),
          local: boolean() | nil,
          keys: binary() | nil,
          ap_id: ap_id() | nil,
          username: username() | nil,
          deactivated: boolean() | nil,
          pointer_id: pointer_id() | nil,
          pointer: pointer() | nil,
          updated_at: DateTime.t() | NaiveDateTime.t() | nil
        }

  defstruct [
    :id,
    :data,
    :local,
    :keys,
    :ap_id,
    :username,
    :deactivated,
    :pointer_id,
    :pointer,
    :updated_at
  ]

  defimpl Inspect do
    def inspect(%Actor{} = a, opts) do
      a
      |> Map.put(:keys, "***")
      |> Inspect.Any.inspect(opts)
    end
  end

  @doc """
  Fetches an actor given its AP ID / URI, or username@domain, or by a pointer id 

  Remote actors are just checked if they exist in AP or adapter's database and are NOT fetched remotely if they don't.

  Remote actors are also automatically updated every X hours (defaults to 24h).
  """
  @spec get(ap_id: ap_id()) :: {:ok, Actor.t()} | {:error, any()}
  def get_cached(id: id), do: do_get_cached(:id, id)

  # def get_cached(pointer: %{id: id} = pointer),
  #   do: get_cached(pointer: id) ~> Map.put(:pointer, pointer) |> ok()

  def get_cached(pointer: id), do: do_get_cached(:pointer, Utils.uid(id))
  def get_cached(username: username), do: do_get_cached(:username, username)
  def get_cached(ap_id: ap_id) when is_binary(ap_id), do: do_get_cached(:ap_id, ap_id)

  def get_cached(_: %Actor{} = actor), do: actor

  def get_cached(id: %{id: id}) when is_binary(id), do: get_cached(id: id)
  def get_cached([{_, %{ap_id: ap_id}}]) when is_binary(ap_id), do: get_cached(ap_id: ap_id)
  def get_cached([{_, %{"id" => ap_id}}]) when is_binary(ap_id), do: get_cached(ap_id: ap_id)

  def get_cached([{_, %{data: %{"id" => ap_id}}}]) when is_binary(ap_id),
    do: get_cached(ap_id: ap_id)

  def get_cached(username: "@" <> username), do: get_cached(username: username)

  def get_cached(id) when is_binary(id) do
    {kind, _id} = Utils.classify_ref(id)
    get_cached([{kind, id}])
  end

  def get_cached(opts), do: get(opts)

  defp do_get_cached(key, val), do: Utils.get_with_cache(&get/1, :ap_actor_cache, key, val)

  def get_cached!(opts) do
    with {:ok, actor} <- get_cached(opts) do
      actor
    else
      {:error, _e} -> nil
    end
  end

  @doc """
  Batched sibling of `get_cached/1` (avoids n+1): resolves many actor refs in one pass — **remote**
  actors via a single `ap_object` query, **local** actors via the Adapter's batch `get_actors_by_ids/1`
  — caching each as `%Actor{}` and returning in input order (missing dropped unless `opts[:keep_nil]`).
  Primarily used with pointer-id refs (followers/following/recipients).
  """
  def list_cached(refs, opts \\ []) when is_list(refs) do
    Utils.list_with_cache(
      refs,
      :ap_actor_cache,
      %{fetch: &list_fetch/2, kind_key: &list_kind_key/2, cache_keys: &list_cache_keys/1},
      opts
    )
  end

  # remote actors live in `ap_object`; local actors come from the Adapter's batch getter. A `:pointer`
  # ref can be either, so query ap_object first and ask the Adapter for the (local) misses.
  # remote actors live in `ap_object`; local actors resolve via the Adapter. So each kind queries
  # ap_object first, then falls back to the Adapter for the (local) misses — `:pointer` via the batch
  # `get_actors_by_ids`, others per-item via the existing single getters (no batch by ap_id/username).
  defp list_fetch(:pointer, ids) do
    remote = actors_from_objects(ActivityPub.Object.query(pointer_id: ids))
    found = MapSet.new(remote, & &1.pointer_id)
    remote ++ Adapter.get_actors_by_ids(Enum.reject(ids, &MapSet.member?(found, &1)))
  end

  defp list_fetch(:ap_id, ids) do
    ActivityPub.Object.query(ap_id: ids)
    |> actors_from_objects()
    |> with_local_fallback(ids, & &1.ap_id, &Adapter.get_actor_by_ap_id/1)
  end

  defp list_fetch(:username, ids) do
    ActivityPub.Object.query(username: ids)
    |> actors_from_objects()
    |> with_local_fallback(ids, & &1.username, &Adapter.get_actor_by_username/1)
  end

  # uuid is the `ap_object` PK (remote actors only; local actors aren't keyed by it)
  defp list_fetch(:id, ids), do: actors_from_objects(ActivityPub.Object.query(id: ids))

  defp with_local_fallback(remote, ids, key_fun, adapter_fun) do
    found = MapSet.new(remote, key_fun)

    locals =
      ids
      |> Enum.reject(&MapSet.member?(found, &1))
      |> Enum.flat_map(fn id ->
        case adapter_fun.(id) do
          {:ok, %Actor{} = actor} -> [actor]
          _ -> []
        end
      end)

    remote ++ locals
  end

  defp actors_from_objects(query) do
    query
    # through `Object.many/1`, so a row stored as it arrived (`data_received`) comes with its data merged
    |> ActivityPub.Object.many()
    |> Enum.flat_map(fn
      %{data: %{"type" => type}} = object
      when is_in(type, :supported_actor_types) or type == "Tombstone" ->
        [format_remote_actor(object)]

      _ ->
        []
    end)
  end

  defp list_kind_key(:pointer, %Actor{pointer_id: pid}), do: pid
  defp list_kind_key(:ap_id, %Actor{ap_id: ap_id}), do: ap_id
  defp list_kind_key(:id, %Actor{id: id}), do: id
  defp list_kind_key(:username, %Actor{username: u}), do: u

  # alias keys matching `set_cache/1` (id/ap_id/username/pointer)
  defp list_cache_keys(%Actor{} = actor) do
    ([{:id, actor.id}, {:ap_id, actor.ap_id}, {:username, actor.username}] ++
       if(actor.pointer_id, do: [{:pointer, actor.pointer_id}], else: []))
    |> Enum.map(fn {k, v} -> Utils.ap_cache_key(k, v) end)
  end

  defp get(username: "@" <> username), do: get(username: username)

  defp get(username: username) do
    with {:ok, actor} <- Adapter.get_actor_by_username(username) do
      {:ok, actor}
    else
      {:error, :not_found} ->
        error(username, "Adapter did not find a local actor with this username")
        {:error, :not_found}

      e ->
        error(e, "Adapter could not find a local actor with this username")
        {:error, :not_found}
    end
  end

  defp get(id: id) when not is_nil(id) do
    # TODO: avoid also caching the Object?
    with {:ok, actor} <- ActivityPub.Object.get_cached(id: id) do
      {:ok, format_remote_actor(actor)}
    else
      e ->
        error(e, "Not a remote actor (so cannot query by UUID)")
        {:error, :not_found}
    end
  end

  defp get(pointer: id) when not is_nil(id) do
    # TODO: avoid also caching the Object?
    with {:ok, %{data: %{"type" => type}} = actor}
         when is_in(type, :supported_actor_types) or type == "Tombstone" <-
           ActivityPub.Object.get_cached(pointer: id) do
      {:ok, format_remote_actor(actor)}
    else
      _ ->
        with {:ok, actor} <- Adapter.get_actor_by_id(id) do
          {:ok, actor}
        else
          {:error, :not_found} ->
            error(id, "Adapter did not find a local actor with this ID")
            {:error, :not_found}

          e ->
            error(e, "Adapter could not find a local actor with this ID")
            {:error, :not_found}
        end
    end
  end

  defp get(ap_id: "https://www.w3.org/ns/activitystreams#Public"), do: {:error, :not_an_actor}

  defp get(ap_id: id) when not is_nil(id) do
    if ActivityPub.Utils.has_as_public?(id) do
      {:error, :not_an_actor}
    else
      # TODO: avoid also caching the Object?
      with {:ok, %{data: %{"type" => type}} = actor}
           when is_in(type, :supported_actor_types) or type == "Tombstone" <-
             ActivityPub.Object.get_cached(ap_id: id) do
        {:ok, format_remote_actor(actor)}
      else
        other ->
          warn(
            other,
            "Could not find a valid actor Object, will check with the Adapter in case it's an uncached local actor"
          )

          with {:ok, actor} <- Adapter.get_actor_by_ap_id(id) do
            {:ok, actor}
          else
            {:error, :not_found} ->
              warn(id, "Adapter did not return an actor, must not be local")
              {:error, :not_found}

            e ->
              error(e, "Adapter did not return an actor")
              {:error, :not_found}
          end
      end
    end
  end

  defp get(%{data: %{"id" => ap_id}}) when is_binary(ap_id), do: get(ap_id: ap_id)
  defp get(%{"id" => ap_id}) when is_binary(ap_id), do: get(ap_id: ap_id)
  defp get(ap_id: ap_id), do: get(ap_id)

  defp get(opts) do
    error(opts, "Unexpected args")
    # raise "Unexpected args when attempting to get an actor"
  end

  def get_non_cached(opts) do
    get(opts)
  end

  @doc """
  Tries to get a local or cache actor, or fetches it given its AP ID / URI, or username@domain, or by a pointer id.

  Remote actors are first checked if they exist in in AP or adapter's database and ARE fetched remotely if they don't.

  Remote actors are also automatically updated every X hours (defaults to 24h).
  """
  def get_cached_or_fetch(filters, opts \\ [])

  def get_cached_or_fetch([ap_id: ap_id], opts) when is_binary(ap_id) do
    with {:ok, actor} <- get_cached(ap_id: ap_id) do
      maybe_extract_generator_from_actor(actor)
      {:ok, actor}
    else
      e ->
        debug(e, "not a cached actor")
        # storm attribution: remote-actor fetch on cache miss (StormRecorder)
        Logger.metadata(action: "fetch_actor")

        # case get_remote_actor(ap_id) |> debug() do
        #   {:ok, actor} ->
        #     {:ok, actor}

        #   other ->
        #     debug(ap_id, "not an known local or remote actor, try fetching")

        # a fetch of it failed a moment ago (`Fetcher.cache_fetch_error/1`), so don't ask again for each object naming it, eg. every post of a deleted account in an imported outbox
        case Object.get_cached(ap_id: ap_id) do
          {:error, {:remote_error, _}} ->
            {:error, :not_found}

          _ ->
            Fetcher.fetch_fresh_object_from_id(ap_id, opts)
            |> debug("fresh actor fetched")
        end

        # end
    end
  end

  def get_cached_or_fetch([username: "@" <> username], opts),
    do: get_cached_or_fetch([username: username], opts)

  def get_cached_or_fetch([username: username], opts) do
    with {:ok, actor} <- get_cached(username: username) do
      {:ok, actor}
    else
      _e ->
        with [_nick, domain] <- String.split(username, "@"),
             false <- domain == ActivityPub.Utils.authority(Adapter.base_url()),
             {:ok, actor} <- fetch_by_username(username, opts) do
          {:ok, actor}
        else
          %ActivityPub.Actor{} = actor -> {:ok, actor}
          true -> get_cached(username: hd(String.split(username, "@")))
          {:error, reason} -> error(reason)
          e -> error(e, "Actor not found: #{username}")
        end
    end
  end

  # fallbacks
  def get_cached_or_fetch(username_or_uri, opts) when is_binary(username_or_uri) do
    if String.starts_with?(username_or_uri, "http"),
      do: get_cached_or_fetch([ap_id: username_or_uri], opts),
      else: get_cached_or_fetch([username: username_or_uri], opts)
  end

  def get_cached_or_fetch([username: other], opts), do: get_cached_or_fetch(other, opts)
  def get_cached_or_fetch([ap_id: other], opts), do: get_cached_or_fetch(other, opts)

  def get_cached_or_fetch(%{data: %{"id" => ap_id}}, opts) when is_binary(ap_id),
    do: get_cached_or_fetch([ap_id: ap_id], opts)

  def get_cached_or_fetch(%{"id" => ap_id}, opts) when is_binary(ap_id),
    do: get_cached_or_fetch([ap_id: ap_id], opts)

  def get_cached_or_fetch(%{data: %{"preferredUsername" => username}}, opts)
      when is_binary(username),
      do: get_cached_or_fetch([username: username], opts)

  def get_cached_or_fetch(%{"preferredUsername" => username}, opts) when is_binary(username),
    do: get_cached_or_fetch([username: username], opts)

  def get_cached_or_fetch(%Actor{data: _} = actor, _opts), do: {:ok, actor}

  # TODO?
  # def get_remote_actor(ap_id, maybe_create \\ true) do
  #   # raise "STOOOP"

  #   with {:ok, %{data: %{"type" => type}} = actor_object}
  #        when is_in(type, :supported_actor_types) or type == "Tombstone" <-
  #          Object.get_cached(ap_id: ap_id) |> debug("gct"),
  #        false <- check_if_time_to_update(actor_object),
  #        actor <- format_remote_actor(actor_object),
  #        {:ok, adapter_actor} <-
  #          if(maybe_create and type != "Tombstone",
  #            do: Adapter.maybe_create_remote_actor(actor),
  #            else: {:ok, nil}
  #          ),
  #        actor <- Map.put(actor, :pointer, adapter_actor) do
  #     {:ok, actor}
  #   else
  #     true ->
  #       update_actor(ap_id)

  #     {:error, :not_found} ->
  #       if maybe_create, do: update_actor(ap_id), else: {:error, :not_found}

  #     nil ->
  #       error(ap_id, "Remote actor not found")

  #     {:ok, actor} ->
  #       {:ok, actor}

  #     %Actor{} = actor ->
  #       {:ok, actor}

  #     {:error, e} ->
  #       {:error, e}
  #   end
  # end

  @doc """
  Fetches a remote actor by username in `username@domain.tld` format
  """
  def fetch_by_username(username, opts \\ [])
  def fetch_by_username("@" <> username, opts), do: fetch_by_username(username, opts)

  def fetch_by_username(username, opts) do
    with federating? when federating? != false <- Config.federating?(),
         {:ok, %{"id" => ap_id}} when not is_nil(ap_id) <-
           WebFinger.finger(username, opts) do
      Fetcher.fetch_object_from_id(
        ap_id,
        opts |> Keyword.put(:triggered_by, "Actor.fetch_by_username")
      )
    else
      # why the lookup failed (eg. `:not_allowed` for an instance we don't federate with), which is not that there is no id
      {:error, _} = e ->
        e

      false ->
        {:error, "Federation is disabled"}

      e ->
        msg = "No AP id in WebFinger"
        error(e, msg)
        {:error, msg}
    end
  end

  @doc """
  Updates an existing actor struct by its AP ID.
  """
  # `authenticated` is how the data given (with no refetch) was vouched for: by default it was fetched from the actor's origin
  def update_actor(
        actor_id,
        data,
        fetch_remote? \\ nil,
        local? \\ false,
        authenticated \\ :fetched
      )

  def update_actor(actor_id, %{data: data}, fetch_remote?, local?, authenticated),
    do: update_actor(actor_id, data, fetch_remote?, local?, authenticated)

  def update_actor(actor_id, data, _fetch_remote?, _local? = true, _authenticated) do
    with {:ok, actor} <-
           Adapter.update_local_actor(
             actor_id,
             data
           )
           |> debug("adapter updated local actor"),
         {:ok, actor} <- Actor.set_cache(actor) do
      {:ok, actor}
    end
  end

  def update_actor(
        actor_id,
        %{"id" => ap_id, "type" => "Tombstone"} = data,
        _fetch_remote?,
        _local?,
        _authenticated
      ) do
    debug(actor_id, "Making tombstone for actor")

    with {:ok, _object} <-
           save_actor_tombstone(
             %Actor{data: data, local: nil, ap_id: ap_id},
             Map.drop(data, ["@context"])
           ),
         {:ok, actor} <- get(ap_id: actor_id) do
      set_cache(actor)
    end
  end

  def update_actor(actor_id, data, fetch_remote?, _local?, authenticated) do
    # read before the update overwrites it, to tell the adapter when its origin lifted a suspension
    was_suspended? =
      case Object.get_cached(ap_id: actor_id) do
        {:ok, held} -> Object.is_suspended?(held)
        _ -> false
      end

    with {:ok, object} <- update_actor_data(actor_id, data, fetch_remote?, authenticated),
         # an adapter that could not apply the update (eg. to the profile's name or avatar) says so, rather than us reporting success
         :ok <-
           adapter_applied(
             Adapter.update_remote_actor(maybe_mark_unsuspended(object, was_suspended?))
           ),
         {:ok, actor} <- get(ap_id: actor_id) do
      set_cache(actor)
    else
      {:no_update, object} ->
        debug("there was no update, so we skip updating the adapter or cache")
        {:ok, object}

      other ->
        other
    end
  end

  # the `update_remote_actor` callback returns `:ok` or `{:error, _}`, and adapters may also return `{:ok, _}`
  defp adapter_applied({:error, _} = error), do: error
  defp adapter_applied(_), do: :ok

  # An actor's document says `suspended: true` while its origin suspends it, and leaves the key out once that is lifted (Mastodon), so the lifting is marked `false` for the adapter, which only knows the new document. Only for the adapter: what is stored is the document as its origin serves it
  defp maybe_mark_unsuspended(%{data: data} = object, true = _was_suspended?)
       when is_map(data) do
    if Object.is_suspended?(data),
      do: object,
      else: %{object | data: Map.put(data, "suspended", false)}
  end

  defp maybe_mark_unsuspended(object, _was_suspended?), do: object

  # defp check_if_time_to_update(actor) do
  #   (NaiveDateTime.diff(NaiveDateTime.utc_now(Calendar.ISO), actor.updated_at) >= 86_400)
  #   |> info("Time to update the actor?")
  # end

  # defp username_from_ap_id(ap_id) do
  #   ap_id
  #   |> String.split("/")
  #   |> List.last()
  # end

  def format_username(%{data: data}), do: format_username(data)

  def format_username(%{"id" => ap_id, "preferredUsername" => nick}) do
    format_username(ap_id, nick)
  end

  def format_username(ap_id) when is_binary(ap_id) do
    uri = URI.parse(ap_id)

    # a username in a URL path is percent-encoded (e.g. `/user/%D0%B8%D0%B2%D0%B0%D0%BD` for `иван`)
    format_username(
      uri,
      String.split(uri.path, "/") |> List.last() |> ActivityPub.Utils.safe_percent_decode()
    )
  end

  def format_username(%{"object" => object}) do
    format_username(object)
  end

  # an actor with no `preferredUsername` (which is optional): from its id, as for a bare id
  def format_username(%{"id" => ap_id}) when is_binary(ap_id) do
    format_username(ap_id)
  end

  def format_username(other) do
    warn(other, "Dunno how to format_username for")
    nil
  end

  def format_username(ap_id, nick) when is_binary(ap_id) do
    format_username(URI.parse(ap_id), nick)
  end

  def format_username(%URI{} = uri, nick) do
    "#{nick}@#{ActivityPub.Utils.authority(uri)}"
  end

  def format_remote_actor(%Object{data: data} = object) do
    # debug(actor)

    data =
      cond do
        Map.has_key?(data, "collections") ->
          Map.put_new(data, "type", "Group")

        # Map.has_key?(data, "resources") ->
        #   Map.put(data, "type", "MN:Collection")

        true ->
          data
      end

    %__MODULE__{
      id: object.id,
      data: data,
      keys: extract_public_key_pem(data["publicKey"]),
      local: object.local,
      ap_id: data["id"],
      username: format_username(data),
      deactivated: deactivated?(object),
      pointer_id: object.pointer_id,
      pointer: object.pointer,
      updated_at: object.updated_at
    }
  end

  def format_remote_actor(%__MODULE__{} = actor) do
    actor
  end

  defp extract_public_key_pem(%{"publicKeyPem" => pem}) when is_binary(pem), do: pem
  defp extract_public_key_pem([%{"publicKeyPem" => pem} | _]) when is_binary(pem), do: pem
  defp extract_public_key_pem(_), do: nil

  def create_or_update_actor_from_object(actor, opts \\ []) do
    # normalise the vendor variants once, here rather than in each consumer, because an actor reaches us both by fetch and through the inbox and both land here
    actor = maybe_fix_actor_data(actor)

    case do_maybe_create_or_update_actor_from_object(actor, opts) do
      {:ok, %Actor{} = actor} ->
        debug("Actor created or updated")
        {:ok, actor}

      {:ok, %{} = object} ->
        warn(object, "Not an actor?")
        {:ok, object}

      e ->
        error(e, "Could not find or create an actor")
    end
  end

  # raw AS2 arrives as a plain map; an `%Object{}` or `%Actor{}` has already been through here
  defp maybe_fix_actor_data(%{"type" => _} = data),
    do: ActivityPub.Federator.Transformer.fix_openness(data)

  defp maybe_fix_actor_data(%{data: %{"type" => _} = data} = object),
    do: Map.put(object, :data, ActivityPub.Federator.Transformer.fix_openness(data))

  defp maybe_fix_actor_data(other), do: other

  defp do_maybe_create_or_update_actor_from_object(%{"type" => type} = data, opts)
       when is_in(type, :supported_actor_types) do
    debug("create from AP JSON data")
    maybe_extract_generator_from_data(data)
    ActivityPub.Safety.HTTP.Signatures.maybe_note_multikey_algs(data)

    case create_or_update_ap_object_for_actor(
           data,
           !!opts[:already_fetched],
           opts[:authenticated] || :fetched
         ) do
      {:ok, %Object{} = object} ->
        debug("created object, now try actor")
        do_maybe_create_or_update_actor_from_object(object, opts)

      {:ok, %Actor{} = actor} ->
        {:ok, actor}

      other ->
        other
        |> warn("unexpected")
    end
  end

  defp do_maybe_create_or_update_actor_from_object(%{data: %{"type" => type}} = actor, _opts)
       when is_in(type, :supported_actor_types) do
    debug("create actor from AP Object")

    with actor <- format_remote_actor(actor),
         {:ok, actor} <- set_cache(actor),
         {:ok, adapter_actor} <- Adapter.maybe_create_remote_actor(actor),
         {:ok, actor} <- set_cache(actor) do
      {:ok, actor |> Map.put(:pointer, adapter_actor)}
    end
  end

  # defp do_maybe_create_or_update_actor_from_object(ap_id) when is_binary(ap_id) do
  #   with {:ok, object} <- Fetcher.fetch_fresh_object_from_id(ap_id) |> info() do
  #     do_maybe_create_or_update_actor_from_object(object)
  #   end
  # end
  defp do_maybe_create_or_update_actor_from_object({:ok, object}, opts),
    do: do_maybe_create_or_update_actor_from_object(object, opts)

  defp do_maybe_create_or_update_actor_from_object(object, _opts),
    do: error(object, "Actor to update not recognised")

  defp maybe_extract_generator_from_actor(%{data: %{"id" => id, "generator" => _} = data}) do
    host = URI.parse(id) |> ActivityPub.Utils.authority()

    if host && is_nil(ActivityPub.Safety.HTTP.Signatures.get_signature_format(host)) do
      ActivityPub.Safety.HTTP.Signatures.maybe_extract_generator_info(host, data)
    end
  end

  defp maybe_extract_generator_from_actor(_), do: :ok

  defp maybe_extract_generator_from_data(%{"id" => id, "generator" => _} = data) do
    host = URI.parse(id) |> ActivityPub.Utils.authority()

    if host do
      ActivityPub.Safety.HTTP.Signatures.maybe_extract_generator_info(host, data)
    end
  end

  defp maybe_extract_generator_from_data(_), do: :ok

  # one of our own actors, listed in full in a document from elsewhere (eg. a collection of moderators or subgroups): ours is what we serve, so a copy of it is never stored, which would then stand in for it
  defp create_or_update_ap_object_for_actor(%{"id" => id} = data, already_fetched, authenticated)
       when is_binary(id) do
    if String.starts_with?(id, ActivityPub.Web.base_url()) do
      debug(id, "an actor of ours from elsewhere, not stored: using our own")
      Adapter.get_actor_by_ap_id(id)
    else
      do_create_or_update_ap_object_for_actor(data, already_fetched, authenticated)
    end
  end

  defp do_create_or_update_ap_object_for_actor(
         %{"id" => id} = data,
         true = _already_fetched,
         authenticated
       ) do
    # or a fetch of it failed a moment ago (`Fetcher.cache_fetch_error/2`), which this fetch has just answered
    with {:error, not_held}
         when not_held == :not_found or
                (is_tuple(not_held) and elem(not_held, 0) == :remote_error) <-
           Object.get_cached(ap_id: id),
         #  don't have to do manually since it gets processed after fetch?
         {:ok, object} <- Object.prepare_data(data),
         # fetched from its origin, which is what vouches for it, as for any document we fetch (`Safety.by_arrival/1`)
         # `:fetched` unless the caller says otherwise: a copy from elsewhere, eg. an uploaded archive, is `:unverified`
         {:ok, object} <- Object.do_insert(Map.put(object, :authenticated, authenticated)) do
      {:ok, object}
    else
      {:ok, _cached_data} ->
        debug("Object already exists, update it and Actor based on it")
        update_actor(id, data, false)

      {:error, %Ecto.Changeset{errors: [_data____id: {"has already been taken", _}]}} ->
        info(id, "Entry already exists, update Actor based on it")
        update_actor(id, data, false)

      other ->
        error(other, "Unexpected")
    end
  end

  defp do_create_or_update_ap_object_for_actor(
         %{"id" => id} = _ignore_passed_data_for_safety,
         _false,
         _authenticated
       ) do
    debug("re-fetch Actor from source for safety")
    Fetcher.fetch_fresh_object_from_id(id, [])
  end

  def set_cache({:ok, actor}), do: set_cache(actor)

  # Guarded entry point for explicit write sites (create/update/fetch flows, which run in the
  # originating process where `ProcessTree` can resolve a test's opt-in flag) — honours
  # `cache_enabled?` so cache-off tests don't pollute the global cache.
  def set_cache(%Actor{} = actor) do
    if Utils.cache_enabled?(), do: do_set_cache(actor), else: {:ok, actor}
  end

  def set_cache(%{data: %{"type" => type}} = actor)
      when is_in(type, :supported_actor_types) do
    format_remote_actor(actor)
    |> set_cache()
  end

  def set_cache(e), do: error(e, "Not an actor")

  # Unguarded write — used directly by `maybe_multi_cache` (alias population from inside the
  # `get_with_cache` fallback, which runs in the Cachex Courier process where `ProcessTree` can't see
  # the flag; the enable decision was already made upstream by `cachex_fetch`).
  def do_set_cache(%Actor{} = actor) do
    # Clear JSON cache entries since we're not setting those
    Cachex.del(:ap_actor_cache, Utils.ap_cache_key(:json, actor.id))
    Cachex.del(:ap_actor_cache, Utils.ap_cache_key(:json, actor.ap_id))
    Cachex.del(:ap_actor_cache, Utils.ap_cache_key(:json, actor.username))

    if pointer_id = actor.pointer_id || Map.get(actor.pointer || %{}, :id) do
      Cachex.del(:ap_actor_cache, Utils.ap_cache_key(:json, pointer_id))
    end

    # Set actor cache (these will overwrite any existing entries)
    for {key, value} <-
          ([
             {:id, actor.id},
             {:ap_id, actor.ap_id},
             {:username, actor.username}
           ] ++
             (case actor.pointer_id || Map.get(actor.pointer || %{}, :id) do
                nil -> []
                _ -> [{:pointer, actor.pointer_id}]
              end))
          |> debug("keys") do
      Cachex.put(:ap_actor_cache, Utils.ap_cache_key(key, value), actor)
    end

    {:ok, actor}
  end

  def invalidate_cache(%Actor{} = actor) do
    Cachex.del(:ap_actor_cache, Utils.ap_cache_key(:id, actor.id))
    Cachex.del(:ap_actor_cache, Utils.ap_cache_key(:ap_id, actor.ap_id))

    Cachex.del(
      :ap_actor_cache,
      Utils.ap_cache_key(:pointer, actor.pointer_id || Map.get(actor.pointer || %{}, :id))
    )

    Cachex.del(:ap_actor_cache, Utils.ap_cache_key(:username, actor.username))

    Cachex.del(:ap_actor_cache, Utils.ap_cache_key(:json, actor.id))
    Cachex.del(:ap_actor_cache, Utils.ap_cache_key(:json, actor.ap_id))
    Cachex.del(:ap_actor_cache, Utils.ap_cache_key(:json, actor.username))

    if pointer_id = actor.pointer_id || Map.get(actor.pointer || %{}, :id) do
      Cachex.del(:ap_actor_cache, Utils.ap_cache_key(:json, pointer_id))
    end

    Object.invalidate_cache(actor)
  end

  def get_followings(actor, purpose_or_current_actor \\ nil) do
    actor
    |> Adapter.get_following_local_ids(purpose_or_current_actor)
    |> actors_for_local_ids()
    |> ok()
  end

  def get_followers(actor, purpose_or_current_actor \\ nil) do
    actor
    |> Adapter.get_follower_local_ids(purpose_or_current_actor)
    |> actors_for_local_ids()
  end

  # batch-resolve a list of local pointer ids to `%Actor{}`s (drops nils/unresolved), in one query
  defp actors_for_local_ids(ids) do
    ids
    |> List.wrap()
    |> Enum.reject(&is_nil/1)
    |> list_cached()
  end

  @doc """
  `{ap_ids, total}` for one page of followers, resolving only that page (for the collection view).
  `get_followers/2` remains the full-struct path used by delivery.
  """
  def followers_page(actor, page, page_size, purpose_or_current_actor \\ nil) do
    {follower_ap_ids(actor, page, page_size, purpose_or_current_actor),
     Adapter.count_followers(actor, purpose_or_current_actor)}
  end

  @doc "Following-side sibling of `followers_page/4`."
  def following_page(actor, page, page_size, purpose_or_current_actor \\ nil) do
    {following_ap_ids(actor, page, page_size, purpose_or_current_actor),
     Adapter.count_following(actor, purpose_or_current_actor)}
  end

  @doc """
  One page of follower URIs, without counting.

  The collection renderer asks for the page and the count separately, since the count is cached and the page is not; `followers_page/4` remains for callers that want both at once.
  """
  def follower_ap_ids(actor, page, page_size, purpose_or_current_actor \\ nil) do
    Adapter.get_follower_local_ids(actor, purpose_or_current_actor,
      page: page,
      page_size: page_size
    )
    |> Adapter.get_actor_ap_ids_by_ids()
  end

  @doc "Following-side sibling of `follower_ap_ids/4`."
  def following_ap_ids(actor, page, page_size, purpose_or_current_actor \\ nil) do
    Adapter.get_following_local_ids(actor, purpose_or_current_actor,
      page: page,
      page_size: page_size
    )
    |> Adapter.get_actor_ap_ids_by_ids()
  end

  def get_external_followers(actor, purpose_or_current_actor \\ nil) do
    get_followers(actor, purpose_or_current_actor)
    # Filter locals
    |> Enum.filter(fn x -> !x.local end)
  end

  def delete(actor, is_local?)

  def delete(%Actor{id: _id} = actor, true) do
    # only add a tombstone for local actors

    ret =
      swap_or_create_actor_tombstone(actor)

    # |> debug("tombstoned")

    invalidate_cache(actor)

    ret

    # if Utils.is_uid?(id) do
    #   with {:ok, object} <- Object.get_cached(pointer: id) do
    #     Object.hard_delete(object)
    #   else
    #     other ->
    #       error(other)
    #       {:ok, :not_deleted}
    #   end
    # else
    #   repo().delete(%Object{
    #     id: id
    #   })
    # end
  end

  def delete(%Actor{ap_id: ap_id} = actor, false) do
    with {:ok, object} <- Object.get_cached(ap_id: ap_id) do
      ret = Object.hard_delete(object)
      invalidate_cache(actor)
      ret
    else
      other ->
        error(other)
        {:ok, :not_deleted}
    end
  end

  def swap_or_create_actor_tombstone(%Actor{} = actor) do
    actor =
      actor
      |> debug()
      |> Keys.add_public_key(false)

    tombstone =
      Object.make_tombstone(actor)
      |> Map.merge(Map.take(actor.data, ["publicKey", "preferredUsername"]))
      |> Map.put("preferredUsername", actor.username)
      |> debug()

    save_actor_tombstone(actor, tombstone)
  end

  @doc """
  Turns a local actor's tombstone back into the actor, when what it marked is restored (eg. an archived group unarchived): removes the stored tombstone and clears the caches, so lookups reach the adapter's live actor again. Lookups by pointer read a stored object before the adapter (`get/1`), so a leftover tombstone would keep answering for a restored actor.
  """
  def undo_tombstone(%Actor{ap_id: ap_id} = actor) when is_binary(ap_id) do
    with {:ok, %Object{data: %{"type" => "Tombstone"}} = tombstone} <-
           Object.get_uncached(ap_id: ap_id) do
      Object.hard_delete(tombstone)
    end

    invalidate_cache(actor)
    {:ok, actor}
  end

  def save_actor_tombstone(%Actor{} = actor, tombstone) do
    case update_actor_data(actor, tombstone, false) do
      {:ok, del} ->
        {:ok, del}

      {:no_update, _del} ->
        error("Could not update the actor")

      e ->
        debug(e, "no such actor in AP db, create a tombstone instead")

        insert_actor_tombstone(actor, tombstone)
    end
  end

  defp insert_actor_tombstone(%Actor{} = actor, tombstone) do
    %{
      id: Ecto.UUID.generate(),
      pointer_id: actor.pointer_id,
      data: tombstone,
      public: true,
      local: actor.local,
      is_object: true
    }
    # |> debug()
    |> Object.changeset()
    # |> debug()
    |> repo().insert()
  rescue
    e in Ecto.ConstraintError ->
      error(e, "seems pointer may no longer exist, try without")

      %{
        id: Ecto.UUID.generate(),
        data: tombstone,
        public: true,
        local: actor.local,
        is_object: true
      }
      |> Object.changeset()
      |> repo().insert()
  end

  # `authenticated`: how the data given was vouched for (`update_actor/5`), or `nil` for our own writes (a tombstone, deactivating), which leave it as it was
  defp update_actor_data(actor, data, fetch_remote?, authenticated \\ nil)

  defp update_actor_data(%{ap_id: ap_id}, data, fetch_remote?, authenticated)
       when is_binary(ap_id) do
    update_actor_data(ap_id, data, fetch_remote?, authenticated)
  end

  defp update_actor_data(%{"actor" => ap_id}, data, fetch_remote?, authenticated)
       when is_binary(ap_id) do
    update_actor_data(ap_id, data, fetch_remote?, authenticated)
  end

  defp update_actor_data(%{"id" => ap_id}, data, fetch_remote?, authenticated)
       when is_binary(ap_id) do
    update_actor_data(ap_id, data, fetch_remote?, authenticated)
  end

  defp update_actor_data(ap_id, update_data, fetch_remote?, authenticated)
       when is_binary(ap_id) do
    with {:ok, %{data: existing_data} = object} when existing_data != update_data <-
           Object.get_uncached(ap_id: ap_id),
         {:ok, %{data: updated_data} = object} when updated_data != existing_data <-
           maybe_update_actor_data(ap_id, object, update_data, fetch_remote?, authenticated) do
      debug("updated")
      {:ok, object}
    else
      {:ok, object} ->
        {:no_update, object}

      # we don't hold the actor, or could not refetch it: the reason is kept as it is, as it decides whether the job is cancelled or retried (`ActivityPub.Federator.Worker.run_job/2`)
      e ->
        error(e)
    end
  end

  defp update_actor_data(%Object{} = object, %{} = data, false, authenticated) do
    do_update_actor_data(object, data, authenticated)
  end

  defp update_actor_data(object, _data, _, _) do
    error(object, "Could not find the actor to update")
  end

  defp maybe_update_actor_data(ap_id, object, data, fetch_remote?, authenticated) do
    if fetch_remote? do
      debug("re-fetch remote actor before updating for safety")

      # a suspended actor is silenced here, which refuses the fetches coming in (`ActivityPub.Safety.ORF`), but its origin is the only way to learn the suspension was lifted: asked as the check on what we send out, which a silence does not touch
      Fetcher.fetch_fresh_object_from_id(
        ap_id,
        if(Object.is_suspended?(object), do: [direction: :out], else: [])
      )
    else
      debug("insert")
      do_update_actor_data(object, data, authenticated)
    end
  end

  defp do_update_actor_data(%Object{} = object, data, authenticated) do
    object
    |> Ecto.Changeset.change(
      %{
        data: data,
        # to the microsecond, as `ActivityPub.Object`'s timestamps are
        updated_at: NaiveDateTime.utc_now(Calendar.ISO)
      }
      # how a remote actor's new data was vouched for: fetched from its origin, or by the actor itself (`Transformer.handle_incoming/2` for its `Update`); our own writes leave it as it was
      |> Map.merge(
        if(object.local or is_nil(authenticated),
          do: %{},
          else: %{authenticated: authenticated}
        )
      )
    )
    |> Object.update_and_set_cache()
  end

  defp deactivated?(%Object{} = actor) do
    actor.data["deactivated"] == true
  end

  def deactivate(%Actor{local: false} = actor) do
    new_data =
      actor.data
      |> Map.put("deactivated", true)

    update_actor_data(actor, new_data, false)
    # Return Actor
    set_cache(get(ap_id: actor.ap_id))
  end

  def reactivate(%Actor{local: false} = actor) do
    new_data =
      actor.data
      |> Map.put("deactivated", false)

    update_actor_data(actor, new_data, false)
    # Return Actor
    set_cache(get(ap_id: actor.ap_id))
  end

  def check_actor_is_active(actor) do
    if not is_nil(actor) do
      with {:ok, %{deactivated: true}} <- get_cached(ap_id: actor) do
        warn(actor, "Actor deactivated")
        {:reject, "Actor deactivated"}
      else
        _ ->
          :ok
      end
    else
      :ok
    end
  end

  def actor_url(%{preferred_username: username}), do: actor_url(username)

  def actor_url(username) when is_binary(username),
    do: Utils.ap_base_url() <> "/actors/" <> username

  def actor?(%{data: data}), do: actor?(data)

  def actor?(%{"type" => type})
      when is_in(type, :supported_actor_types),
      do: true

  def actor?(%{"formerType" => type})
      when is_in(type, :supported_actor_types),
      do: true

  def actor?(_), do: false

  def also_known_as?(ap_id, %{"alsoKnownAs" => aliases} = _actor)
      when is_binary(ap_id) and is_list(aliases) and aliases != [] do
    (ap_id in aliases)
    |> debug("alsoKnownAss")
  end

  def also_known_as?(ap_id, %{data: data}), do: also_known_as?(ap_id, data)
  def also_known_as?(%{ap_id: ap_id}, data), do: also_known_as?(ap_id, data)

  def also_known_as?(ap_id, actor) do
    warn(actor, "Could not match #{ap_id} in any alsoKnownAs for this actor")
    false
  end

  @doc "Returns true if the origin actor's `movedTo` points to the given target AP ID."
  def moved_to?(%{data: %{"movedTo" => moved_to}}, target_ap_id)
      when is_binary(moved_to) and is_binary(target_ap_id),
      do: moved_to == target_ap_id

  def moved_to?(%{"movedTo" => moved_to}, target_ap_id)
      when is_binary(moved_to) and is_binary(target_ap_id),
      do: moved_to == target_ap_id

  def moved_to?(_, _), do: false

  @doc """
  Returns true if there is a validated transitive migration chain from `origin_ap_id` to
  `target_ap_id` using only cached actor data.

  Each hop requires two-sided consent: the previous actor's `movedTo` must point forward,
  and the next actor's `alsoKnownAs` must include the previous actor (consent from the
  receiving side). Depth-limited to 5 hops to prevent loops.
  """
  def valid_move_chain?(origin, target, depth \\ 5)
  def valid_move_chain?(_, _, 0), do: false

  def valid_move_chain?(%{ap_id: origin_ap_id}, target, depth),
    do: valid_move_chain?(origin_ap_id, target, depth)

  def valid_move_chain?(origin_ap_id, %{ap_id: target_ap_id}, depth),
    do: valid_move_chain?(origin_ap_id, target_ap_id, depth)

  def valid_move_chain?(origin_ap_id, target_ap_id, depth)
      when is_binary(origin_ap_id) and is_binary(target_ap_id) do
    with {:ok, origin_actor} <- get_cached(ap_id: origin_ap_id),
         moved_to when is_binary(moved_to) <- origin_actor.data["movedTo"] do
      if moved_to == target_ap_id do
        # Direct hop — verify target consents via alsoKnownAs
        case get_cached(ap_id: target_ap_id) do
          {:ok, target_actor} -> also_known_as?(origin_ap_id, target_actor)
          _ -> false
        end
      else
        # Multi-hop — verify intermediate consents, then recurse
        case get_cached(ap_id: moved_to) do
          {:ok, intermediate} ->
            also_known_as?(origin_ap_id, intermediate) and
              valid_move_chain?(moved_to, target_ap_id, depth - 1)

          _ ->
            false
        end
      end
    else
      _ -> false
    end
  end

  def valid_move_chain?(_, _, _), do: false
end

defimpl Jason.Encoder, for: ActivityPub.Actor do
  def encode(%{data: %{} = data}, opts) do
    Jason.Encode.map(data, opts)
  end
end
