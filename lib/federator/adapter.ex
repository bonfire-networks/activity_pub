defmodule ActivityPub.Federator.Adapter do
  @moduledoc """
  Contract for ActivityPub module adapters
  """
  import Untangle
  import ActivityPub.Config
  alias ActivityPub.Actor
  alias ActivityPub.Object

  # When enabled (e.g. in `:test`), `federation_allowed?`/`federate_actor?` *also* apply the lib's
  # own config-based `SimplePolicy` (`:mrf_simple`) reject on top of the host adapter's decision.
  @also_apply_simple_policy Application.compile_env(
                              :activity_pub,
                              :also_apply_simple_policy,
                              false
                            )

  def adapter,
    do:
      Application.get_env(:activity_pub, :adapter) ||
        ActivityPub.Utils.adapter_fallback()

  @doc """
  Run function from adapter if defined, otherwise return fallback value
  """
  def call_or(fun, args \\ [], fallback \\ nil) do
    if Kernel.function_exported?(adapter(), fun, length(args)) do
      apply(adapter(), fun, args)
    else
      fallback
    end
  end

  defp validate_actor({:ok, %Actor{local: false} = actor}) do
    {:ok, actor_object} = Object.get_cached(actor.id)
    {:ok, Actor.format_remote_actor(actor_object)}
  end

  defp validate_actor({:ok, %Actor{} = actor}), do: {:ok, actor}
  defp validate_actor(%Actor{} = actor), do: {:ok, actor}

  defp validate_actor({:ok, _}),
    do: {:error, "Improperly formatted actor struct"}

  defp validate_actor(_), do: {:error, :not_found}

  @doc """
  Fetch an `Actor` given its preferred username
  """
  @callback get_actor_by_username(Actor.username()) ::
              {:ok, Actor.t()} | {:error, any()}
  def get_actor_by_username(username) do
    # debug(self())
    validate_actor(adapter().get_actor_by_username(username))
  end

  @doc """
  Fetch an `Actor` by its full ActivityPub ID.
  """
  @callback get_actor_by_ap_id(Actor.ap_id()) :: {:ok, Actor.t()} | {:error, any()}
  def get_actor_by_ap_id(id) do
    validate_actor(adapter().get_actor_by_ap_id(id))
  end

  @doc """
  Fetch an `Actor` by its ID in the host application database.
  """
  @callback get_actor_by_id(String.t()) :: {:ok, Actor.t()} | {:error, any()}
  def get_actor_by_id(id) do
    validate_actor(adapter().get_actor_by_id(id))
  end

  @doc """
  Batch-fetch `Actor`s by their host-app ids (for `Actor.list_cached/2`, avoiding n+1). Optional
  adapter callback — **polyfilled** here to per-id `get_actor_by_id/1` when the host adapter doesn't
  implement a batch version (so it always works; adapters override for a true single-query batch).
  Returns a list of `%Actor{}` (order/coverage not guaranteed — callers map back by id).
  """
  @callback get_actors_by_ids([String.t()]) :: [Actor.t()]
  def get_actors_by_ids(ids) when is_list(ids) do
    if function_exported?(adapter(), :get_actors_by_ids, 1) do
      adapter().get_actors_by_ids(ids)
    else
      Enum.flat_map(ids, fn id ->
        case get_actor_by_id(id) do
          {:ok, actor} -> [actor]
          _ -> []
        end
      end)
    end
  end

  @callback maybe_create_remote_actor(Actor.t()) :: :ok
  def maybe_create_remote_actor(actor) do
    adapter().maybe_create_remote_actor(actor)
  end

  @doc """
  Commit new fields to the host application database for the given `Actor`.

  `%{keys: pem, keep_stored_keys: true}` is a new key for an actor that had none: save it only if the actor still has no key, in one statement, and return the actor with the key then stored, so that requests making a key at once all keep the first one saved. An adapter that doesn't do so saves it as any other update.

  `%{keys: pem, expect_stored_keys: old_pem}` is more keys for an actor that has some (an ML-DSA key added after its RSA key): save it only if the keys stored are still `old_pem`, in one statement, and return the actor with the keys then stored, so that requests adding a key at once don't replace each other's. An adapter that doesn't do so saves it as any other update.
  """
  @callback update_local_actor(Actor.t(), Map.t()) ::
              {:ok, Actor.t()} | {:error, any()}
  def update_local_actor(actor, params) do
    adapter().update_local_actor(actor, params)
  end

  @callback update_remote_actor(Object.t()) :: :ok | {:error, any()}
  def update_remote_actor(actor) do
    adapter().update_remote_actor(actor)
  end

  def update_remote_actor(actor, data) do
    adapter().update_remote_actor(actor, data)
  end

  @doc """
  Passes data to be handled by the host application
  """
  @callback handle_activity(Object.t()) :: :ok | {:ok, any()} | {:error, any()}

  @doc "As `handle_activity/1`, with the options of the delivery (eg. `data_received:`, the activity as it reached our inbox). Optional: an adapter without it gets `handle_activity/1`."
  @callback handle_activity(Object.t(), keyword()) :: :ok | {:ok, any()} | {:error, any()}
  @optional_callbacks handle_activity: 2

  def handle_activity(activity, opts \\ []) do
    adapter = adapter()

    if Code.ensure_loaded?(adapter) and function_exported?(adapter, :handle_activity, 2),
      do: adapter.handle_activity(activity, opts),
      else: adapter.handle_activity(activity)
  end

  @doc """
  Whose followers get `received`, a reply to `post` (or an edit or deletion of one), forwarded to them (ActivityPub 7.1.2, see `ActivityPub.Federator.Forwarder`): the local actors (the forward is signed as the first of them, any of whom will do, since a receiver trusts the author's own signature on it), or `:relayed_by_group` when a group of ours relays it already, or `[]` for nothing to forward. Optional: without it, the lib walks `inReplyTo` as far as it holds the posts, and takes their local authors.
  """
  @callback forward_to_followers_of_actors(Object.t(), map()) :: [Actor.t()] | :relayed_by_group
  @optional_callbacks forward_to_followers_of_actors: 2

  def forward_to_followers_of_actors(post, received) do
    adapter = adapter()

    if Code.ensure_loaded?(adapter) and
         function_exported?(adapter, :forward_to_followers_of_actors, 2) do
      adapter.forward_to_followers_of_actors(post, received)
    else
      # the local authors of the post and of every post up its chain we hold
      [post | Object.held_ancestors(post)]
      |> Enum.flat_map(fn %Object{data: data} ->
        case Actor.get_cached(ap_id: Object.actor_from_data(data)) do
          {:ok, %Actor{local: true} = author} -> [author]
          _ -> []
        end
      end)
      |> Enum.uniq_by(& &1.data["id"])
    end
  end

  def maybe_handle_activity(activity, opts \\ [])

  def maybe_handle_activity(%Object{local: false} = activity, opts) do
    if opts[:skip_adapter] == true do
      debug("skipping adapter for remote activity as requested")
      {:ok, :skipped}
    else
      # remote activities should always go to adapter, carrying who relayed them (see `Object`'s `relayed_by`) and how they were authenticated (`authenticated`, `signed_by`), and the options of the delivery for an adapter that takes them (`data_received`). The activity is handed over as stored: its own original is the one stored with it, and one put on the struct here would be one the row does not hold, which a later write of that struct would take for its original
      handle_activity(
        %{
          mark_embedded_object(activity, opts)
          | relayed_by: opts[:relayed_by],
            delivered_to: opts[:addressed_to]
            # data_received: opts[:data_received]
        }
        |> Object.put_authentication_meta(opts),
        opts
      )
    end
  end

  def maybe_handle_activity(%{data: %{"type" => verb}} = activity, opts)
      when is_in(verb, ["Move"]) do
    if opts[:skip_adapter] == true do
      debug("skipping adapter for remote activity as requested")
      {:ok, :skipped}
    else
      debug(verb, "looks like a local activity which we handle as incoming anyway")
      handle_activity(activity)
    end
  end

  def maybe_handle_activity(%Object{local: true} = activity, opts) do
    from_c2s = opts[:from_c2s]
    relayed_by = opts[:relayed_by]

    cond do
      opts[:skip_adapter] == true and (from_c2s || relayed_by) ->
        debug("skipping adapter for remote activity as requested")
        {:ok, :skipped}

      from_c2s ->
        # C2S activities should go to adapter
        handle_activity(activity)

      relayed_by ->
        # one of ours, relayed back by a group (FEP-1b12): the relay says the group accepted it, which the adapter may still have to act on (a moderator's action on a group hosted elsewhere is applied once the group relays it)
        handle_activity(
          %{activity | relayed_by: relayed_by}
          |> Object.put_authentication_meta(opts)
        )

      true ->
        # Regular local activities skip adapter (they originated from there)
        {:ok, :local}
    end
  end

  def maybe_handle_activity(activity, _opts) do
    error(activity, "unrecognized activity structure")
  end

  # the object a `Create` carries has its own authentication, which can differ from the activity's (FEP-fe34), so it is set on the object itself. `opts[:object_authenticated]` is only present when the transformer judged the object.
  defp mark_embedded_object(%Object{object: %Object{} = object} = activity, opts) do
    if Keyword.has_key?(opts, :object_authenticated) do
      %{activity | object: Object.put_object_authentication_meta(object, opts)}
    else
      activity
    end
  end

  defp mark_embedded_object(activity, _opts), do: activity

  @doc """
  Get the host application IDs for all `Actor`s following the given `Actor`.
  """
  @callback get_follower_local_ids(Actor.t(), boolean()) :: [Actor.id()]
  def get_follower_local_ids(actor, purpose_or_current_actor \\ nil) do
    adapter().get_follower_local_ids(actor, purpose_or_current_actor)
  end

  @doc """
  Paged variant of `get_follower_local_ids/2` (`opts`: `page:`, `page_size:`), so serving one page
  never materialises the whole list. Optional callback — polyfilled by slicing (adapters SHOULD
  page in SQL).
  """
  @callback get_follower_local_ids(Actor.t(), any(), Keyword.t()) :: [Actor.id()]
  def get_follower_local_ids(actor, purpose_or_current_actor, opts) when is_list(opts) do
    if function_exported?(adapter(), :get_follower_local_ids, 3) do
      adapter().get_follower_local_ids(actor, purpose_or_current_actor, opts)
    else
      get_follower_local_ids(actor, purpose_or_current_actor) |> maybe_slice_page(opts)
    end
  end

  @doc """
  Get the host application IDs for all `Actor`s that the given `Actor` is following.
  """
  @callback get_following_local_ids(Actor.t(), boolean()) :: [Actor.id()]
  def get_following_local_ids(actor, purpose_or_current_actor \\ nil) do
    adapter().get_following_local_ids(actor, purpose_or_current_actor)
  end

  @doc "Paged variant of `get_following_local_ids/2` — see `get_follower_local_ids/3`."
  @callback get_following_local_ids(Actor.t(), any(), Keyword.t()) :: [Actor.id()]
  def get_following_local_ids(actor, purpose_or_current_actor, opts) when is_list(opts) do
    if function_exported?(adapter(), :get_following_local_ids, 3) do
      adapter().get_following_local_ids(actor, purpose_or_current_actor, opts)
    else
      get_following_local_ids(actor, purpose_or_current_actor) |> maybe_slice_page(opts)
    end
  end

  defp maybe_slice_page(ids, opts) when is_list(ids) do
    case {opts[:page], opts[:page_size]} do
      {page, page_size} when is_integer(page) and page > 0 and is_integer(page_size) ->
        Enum.slice(ids, (page - 1) * page_size, page_size)

      _ ->
        ids
    end
  end

  defp maybe_slice_page(other, _opts), do: other

  @doc """
  Follower count (for collection `totalItems`). Optional callback — polyfilled as
  `length(get_follower_local_ids/2)` (adapters SHOULD `COUNT` in SQL).
  """
  @callback count_followers(Actor.t(), any()) :: non_neg_integer()
  def count_followers(actor, purpose_or_current_actor \\ nil) do
    cached_count("followers", actor, purpose_or_current_actor, fn ->
      if function_exported?(adapter(), :count_followers, 2) do
        adapter().count_followers(actor, purpose_or_current_actor)
      else
        length(get_follower_local_ids(actor, purpose_or_current_actor) |> List.wrap())
      end
    end)
  end

  @doc """
  Whether the host app already records `actor_ap_id` as having performed a `type` activity on `object_ap_id`, still in effect (eg. `"Announce"`, `"Like"`).

  Optional callback, polyfilled as `false`, which simply means no early skip. A host answers only for the types it tracks as a lasting relationship; for anything else, a `Create` say, `false` is the right answer, and the caller decides which types are worth asking about.

  "Still in effect" is the part that matters: an activity that was later undone must NOT suppress a genuine repeat, so hosts should answer from current state rather than from the activities they have stored.

  Exists so a duplicate can be discarded before it costs anything. Lemmy and its family dual-emit, sending both `Announce{Create{…}}` and a compat `Announce{<object>}` for the same content, with different activity ids and nothing else in common, so the pair is only recognisable by actor plus type plus announced object. Without this the second copy survives until `Boosts.maybe_boost/3`, by which point we have ingested the inner activity, written a second `Announce` row and run two boundary checks.

  Answer from LIVE state rather than from stored activities: one that was later undone must NOT suppress a genuine repeat, and `ActivityPub.Object.get_existing_announce/2` cannot tell those apart (it also scans, since `coalesce(data->'object'->>'id', data->>'object')` is unindexed).
  """
  @callback activity_exists?(String.t(), String.t(), Object.t()) :: boolean()
  def activity_exists?(type, actor_ap_id, object_ap_id)
      when is_binary(type) and is_binary(actor_ap_id) and is_binary(object_ap_id) do
    # resolved HERE rather than in the caller or in each host adapter: it is a cached, indexed lookup
    # and never a fetch, so a duplicate is answered without touching the network. Not holding the
    # object locally means there is nothing to have interacted with, and nothing to skip.
    with true <- function_exported?(adapter(), :activity_exists?, 3),
         {:ok, object} <- Object.get_cached(ap_id: object_ap_id) do
      adapter().activity_exists?(type, actor_ap_id, object) == true
    else
      _ -> false
    end
  end

  def activity_exists?(_, _, _), do: false

  @doc "Number of actors the given `Actor` follows — see `count_followers/2`."
  @callback count_following(Actor.t(), any()) :: non_neg_integer()
  def count_following(actor, purpose_or_current_actor \\ nil) do
    cached_count("following", actor, purpose_or_current_actor, fn ->
      if function_exported?(adapter(), :count_following, 2) do
        adapter().count_following(actor, purpose_or_current_actor)
      else
        length(get_following_local_ids(actor, purpose_or_current_actor) |> List.wrap())
      end
    end)
  end

  # Cached like every other collection count. The polyfill is the expensive case, since it counts by
  # materialising the whole list. `purpose_or_current_actor` is part of the key because it decides
  # WHICH followers are visible, and a count cached under one viewer must not be served to another.
  defp cached_count(which, actor, purpose_or_current_actor, fun) do
    key = "#{which}_count:#{ap_id(actor)}:#{:erlang.phash2(purpose_or_current_actor)}"

    ActivityPub.Utils.cached_page_count(key, fn ->
      case fun.() do
        n when is_integer(n) and n >= 0 -> n
        _ -> 0
      end
    end)
  end

  defp ap_id(%{ap_id: ap_id}) when is_binary(ap_id), do: ap_id
  defp ap_id(%{data: %{"id" => ap_id}}) when is_binary(ap_id), do: ap_id
  defp ap_id(other), do: :erlang.phash2(other)

  @doc """
  Resolve host-app ids to bare actor ap_ids (URIs), in input order (unknown dropped). Collection
  pages need only URIs, so adapters SHOULD implement this without building full actors or warming
  the actor cache. Optional — polyfilled via `Actor.list_cached/1`, which does both.
  """
  @callback get_actor_ap_ids_by_ids([String.t()]) :: [String.t()]
  def get_actor_ap_ids_by_ids([]), do: []

  def get_actor_ap_ids_by_ids(ids) when is_list(ids) do
    if function_exported?(adapter(), :get_actor_ap_ids_by_ids, 1) do
      adapter().get_actor_ap_ids_by_ids(ids)
    else
      Actor.list_cached(ids) |> Enum.map(& &1.ap_id)
    end
  end

  @doc """
  Read API for a collection's membership, returning a list of member **ap_ids (URIs)** (wire format).

  `collection` is a Collection `%Object{}`. When the host adapter implements `collection_items/2`
  it is used (so an extension that owns the data — e.g. a future Pins — supplies items without
  duplication); otherwise it falls back to the lib's `ActivityPub.GenericCollectionStore`.

  Note this is distinct from `get_follower_local_ids/2` / `get_following_local_ids/2`, which return
  local host *pointer ids* for delivery targeting — a different shape and purpose.

  The host adapter's `collection_items/2` only returns a list of items for collections **it** owns (e.g. a Pins extension serving `featured`); for any collection it doesn't own it returns nil, so this **defers per-collection** to the lib's `ActivityPub.GenericCollectionStore` fallback (eg. used by keyPackages). So an adapter implementing this never has to reimplement the store path.

  TODO: FEP-6606 — pass query-param filters (type=, maxItems=, after/before) through `opts`.
  """
  @callback collection_items(Object.t(), keyword()) :: [binary()] | nil
  def collection_items(collection, opts \\ []) do
    case function_exported?(adapter(), :collection_items, 2) &&
           adapter().collection_items(collection, opts) do
      items when is_list(items) -> items
      # adapter doesn't own this collection (nil/:default) → lib store fallback
      _ -> default_collection_items(collection, opts)
    end
  end

  # only a *persisted* Collection object (with an id) is store-backed; a synthesized envelope (no id)
  # that no adapter claimed means nobody owns it → `nil` (so serving can 404)
  defp default_collection_items(%Object{id: id} = collection, opts) when is_binary(id) do
    case opts[:return] do
      :ap_objects -> ActivityPub.GenericCollectionStore.member_objects(collection, opts)
      _ -> ActivityPub.GenericCollectionStore.member_ap_ids(collection, opts)
    end
  end

  defp default_collection_items(_collection, _opts), do: nil

  @doc """
  `totalItems` companion to `collection_items/2`: the host adapter returns an integer for a
  collection it owns, or `nil` to defer to the lib's `GenericCollectionStore.member_count/1`.
  """
  @callback collection_total(Object.t(), keyword()) :: non_neg_integer() | nil
  def collection_total(collection, opts \\ []) do
    case function_exported?(adapter(), :collection_total, 2) &&
           adapter().collection_total(collection, opts) do
      n when is_integer(n) -> n
      _ -> default_collection_total(collection)
    end
  end

  defp default_collection_total(%Object{} = collection),
    do: ActivityPub.GenericCollectionStore.member_count(collection)

  defp default_collection_total(_collection), do: 0

  @doc """
  A collection of another instance that we fetched for the host to apply, eg. a group's members (see `ActivityPub.Federator.Workers.RemoteFetcherWorker`, op `fetch_collection`). `collection` is a map of its `:id`, `:type` (as the caller named it), `:owner` (the AP id of whoever the collection belongs to) and `:user_id` (the local user it was read as), and `items` is what it lists, as it lists it. The host routes it by type to whoever claims that type. Optional callback, polyfilled as `{:ok, :ignored}`.
  """
  @callback handle_remote_collection(map(), list()) :: any()
  def handle_remote_collection(collection, items) do
    if function_exported?(adapter(), :handle_remote_collection, 2),
      do: adapter().handle_remote_collection(collection, items),
      else: {:ok, :ignored}
  end

  @doc """
  Whether to serve the items of a collection, or only how many there are (`totalItems`).

  `subject` is a Collection `%Object{}`, or the `%Actor{}` whose `followers` are asked for, `kind` is the collection type (`"members"`, `"followers"`, ...), and `requester` is the `%Actor{}` that signed the request, or `nil` for an unsigned one: a host may list to some requesters only (a group's members to its members). Optional callback, polyfilled as `true`: a host answers `false` for a collection whose list it does not want to publish to that requester, such as the roster of a group. See `ActivityPub.Web.Collections.collection/2` (`:listed?`).
  """
  @callback items_listed?(Object.t() | Actor.t(), binary(), Actor.t() | nil) :: boolean()
  def items_listed?(subject, kind, requester \\ nil) do
    # was `not function_exported?(adapter(), :items_listed?, 2) or adapter().items_listed?(subject, kind) != false`, before the requester was passed; an adapter that still defines the two-argument one is asked that way
    cond do
      function_exported?(adapter(), :items_listed?, 3) ->
        adapter().items_listed?(subject, kind, requester) != false

      function_exported?(adapter(), :items_listed?, 2) ->
        adapter().items_listed?(subject, kind) != false

      true ->
        true
    end
  end

  @doc """
  Whether the host adapter has a handler registered for the given `query` — a cheap registry lookup
  (no fetching). `query` can be a verb/object type string, a `{verb, object_type}` tuple, a
  `{:collection, type}` tuple, etc. Lets the lib infer routing without querying members — e.g.
  store-backed collections are those *no* adapter handles (`not adapter_handles?({:collection, type})`).
  """
  @callback adapter_handles?(term()) :: boolean()
  def adapter_handles?(query), do: call_or(:adapter_handles?, [query], false) == true

  @doc """
  Whether the host requires every fetch of our objects to be signed, whatever `:reject_unsigned` says. Optional callback, polyfilled as `false`: Bonfire answers `true` in archipelago (allowlist-only) mode, where the signature is the only way to tell whether the asker is on the allowlist. See `ActivityPub.Config.reject_unsigned?/0`.
  """
  @callback require_signed_fetch?() :: boolean()
  def require_signed_fetch?(), do: call_or(:require_signed_fetch?, [], false) == true

  @doc """
  The base URL of the application serving `ActivityPub.Web.Endpoint`.
  """
  @callback base_url() :: String.t()
  def base_url() do
    adapter().base_url()
  end

  @callback maybe_publish_object(String.t(), Keyword.t()) :: {:ok, any()} | {:error, any()}
  def maybe_publish_object(object, opts \\ []) do
    adapter().maybe_publish_object(object, opts)
  end

  @doc """
  Gets local url of an AP object to redirect in browser. Can take pointer id or an actor username.
  """
  @callback get_redirect_url(Actor.username() | Map.t()) :: String.t()
  def get_redirect_url(id_or_username_or_object) do
    adapter().get_redirect_url(id_or_username_or_object)
  end

  @doc """
  Creates an internal service actor by username, if missing.

  Done, was: TODO: make the application actor discoverable with https://codeberg.org/fediverse/fep/src/branch/main/fep/d556/fep-d556.md and https://codeberg.org/fediverse/fep/src/branch/main/fep/2677/fep-2677.md

  Discovery is now through FEP-d556 WebFinger (`ActivityPub.Federator.WebFinger`, `webfinger.ex:81` and `:176`) and the FEP-2677 application actor link in nodeinfo (`ActivityPub.Instances`, `instances.ex:265`).
  """
  @callback get_or_create_service_actor() :: Actor.t() | nil
  def get_or_create_service_actor() do
    adapter().get_or_create_service_actor()
  end

  @doc """
  Compute and return a subset of followers that should receive a specific activity (optional).
  Accepts an optional `addressed_pointer_ids` list to exclude already-addressed recipients from lookups.
  """
  @callback external_followers_for_activity(List.t(), Map.t()) :: List.t()
  @callback external_followers_for_activity(List.t(), Map.t(), list()) :: List.t()
  def external_followers_for_activity(actor, activity, addressed_pointer_ids \\ []) do
    adapter = adapter()

    cond do
      function_exported?(adapter, :external_followers_for_activity, 3) ->
        adapter.external_followers_for_activity(actor, activity, addressed_pointer_ids)

      function_exported?(adapter, :external_followers_for_activity, 2) ->
        adapter.external_followers_for_activity(actor, activity)

      true ->
        {:ok, []}
    end
  end

  @doc """
  Get the default locale of the host application.
  """
  @callback get_locale() :: String.t()
  def get_locale() do
    to_string(
      adapter().get_locale() || Application.get_env(:activity_pub, :default_language, "und")
    )
  end

  @doc """
  Whether this (local or remote) actor has federation enabled and/or is blocked on this instance

  actor: the actor to check (eg. Alice)
  direction: :in or :out - whether we're dealing with incoming federation or outgoing (optional)
  by_actor: optionally another actor (eg. if Alice is sending something to Bob, this would be Bob) 
  """
  def federate_actor?(
        actor,
        direction \\ nil,
        by_actor \\ nil
      ) do
    if function_exported?(adapter(), :federate_actor?, 3) do
      adapter_allows? = adapter().federate_actor?(actor, direction, by_actor)

      # when enabled (e.g. in `:test`), *also* apply the lib's own config-based `SimplePolicy` reject
      if @also_apply_simple_policy,
        do: adapter_allows? and simple_policy_allows?(ActivityPub.Utils.ap_id(actor)),
        else: adapter_allows?
    else
      # adapter doesn't implement `federate_actor?/3`: derive from `federation_allowed?/2`
      # (which already applies `SimplePolicy` itself, so no double-check here)
      actor
      |> ActivityPub.Utils.ap_id()
      |> federation_allowed?(direction: direction, by_actor: by_actor)
    end
  end

  def transform_outgoing(data, target_host \\ nil, target_actor_ids \\ nil) do
    if function_exported?(adapter(), :transform_outgoing, 3) do
      adapter().transform_outgoing(data, target_host, target_actor_ids)
    else
      data
    end
  end

  @doc """
  Captures multi-tenancy context from the current process for propagation into other processes (e.g. Cachex workers, Oban jobs).
  Returns an opaque map that can be passed to `set_multi_tenant_context/1`.
  """
  @callback get_multi_tenant_context() :: map()
  def get_multi_tenant_context() do
    if function_exported?(adapter(), :get_multi_tenant_context, 0) do
      adapter().get_multi_tenant_context()
    else
      %{
        tesla_mock: ProcessTree.get(Tesla.Mock)
      }
    end
  end

  @doc """
  Restores multi-tenancy context (captured by `get_multi_tenant_context/0`) into the current process.
  """
  @callback set_multi_tenant_context(term()) :: any()
  def set_multi_tenant_context(context) do
    if function_exported?(adapter(), :set_multi_tenant_context, 1) do
      adapter().set_multi_tenant_context(context)
    else
      if is_map(context) and is_function(context[:tesla_mock]) do
        Process.put(Tesla.Mock, context[:tesla_mock])
      end
    end
  end

  @doc """
  Checks whether federation with a given URI is allowed.
  Called before fetching remote objects/actors to prevent HTTP requests to disallowed hosts.
  Subsumes the config-based `SimplePolicy.check_reject/1` check.
  Return `true` to allow, `false` to deny.
  """
  @callback federation_allowed?(URI.t() | term(), opts :: keyword()) :: boolean()
  def federation_allowed?(uri, opts \\ []) do
    if function_exported?(adapter(), :federation_allowed?, 2) do
      adapter_allows? = adapter().federation_allowed?(uri, opts)

      # when enabled (e.g. in `:test`), *also* apply the lib's own config-based `SimplePolicy`
      # reject on top of the adapter's decision (whose gating doesn't include SimplePolicy)
      if @also_apply_simple_policy,
        do: adapter_allows? and simple_policy_allows?(uri),
        else: adapter_allows?
    else
      # adapter has no gating of its own: the lib's `SimplePolicy` is the only gate
      simple_policy_allows?(uri)
    end
  end

  @doc """
  Keeps those of `subjects` that `federation_allowed?/2` allows with the same `opts`, eg. the followers a post fans out to.

  An adapter can answer for the whole list at once (with one block lookup for all of them rather than one per subject), which matters when a post fans out to hundreds of followers. Without one, each subject is checked with `federation_allowed?/2`.
  """
  @callback filter_federation_allowed([term()], opts :: keyword()) :: [term()]
  def filter_federation_allowed(subjects, opts \\ []) when is_list(subjects) do
    if function_exported?(adapter(), :filter_federation_allowed, 2) do
      allowed = adapter().filter_federation_allowed(subjects, opts)

      # the same as `federation_allowed?/2` does for one subject: the lib's own config-based `SimplePolicy` reject on top of the adapter's decision, when enabled
      if @also_apply_simple_policy,
        do: Enum.filter(allowed, &simple_policy_allows?/1),
        else: allowed
    else
      Enum.filter(subjects, &federation_allowed?(&1, opts))
    end
  end

  defp simple_policy_allows?(subject) do
    # `SimplePolicy.check_reject/2` matches on a `%URI{}` (`%{host: ...}`), so normalise the subject
    # (URI, ap_id string, or actor/object struct) first; allow when no host can be determined
    case ActivityPub.Utils.ap_uri(subject) do
      %URI{host: host} = uri when is_binary(host) ->
        match?({:ok, _}, ActivityPub.MRF.SimplePolicy.check_reject(uri))

      _ ->
        true
    end
  end

  @optional_callbacks external_followers_for_activity: 2,
                      get_follower_local_ids: 3,
                      get_following_local_ids: 3,
                      count_followers: 2,
                      count_following: 2,
                      get_actor_ap_ids_by_ids: 1,
                      external_followers_for_activity: 3,
                      get_multi_tenant_context: 0,
                      set_multi_tenant_context: 1,
                      federation_allowed?: 2,
                      filter_federation_allowed: 2,
                      collection_items: 2,
                      collection_total: 2,
                      handle_remote_collection: 2,
                      items_listed?: 3,
                      adapter_handles?: 1,
                      require_signed_fetch?: 0
end
