defmodule ActivityPub.Federator.Fetcher do
  @moduledoc """
  Handles fetching AS2 objects from remote instances.
  """

  import ActivityPub.Config

  alias ActivityPub.Config
  alias ActivityPub.Utils
  alias ActivityPub.Federator.HTTP
  alias ActivityPub.Actor
  alias ActivityPub.Object
  alias ActivityPub.Federator.Transformer
  alias ActivityPub.Safety.Containment
  alias ActivityPub.Instances
  alias ActivityPub.Federator.Workers
  # alias ActivityPub.Safety.Keys
  alias ActivityPub.Federator.Adapter

  import Untangle

  # transport failures, as the Finch adapter unwraps them to bare atoms
  @no_answer_errors [
    :econnrefused,
    :timeout,
    :nxdomain,
    :closed,
    :econnreset,
    :ehostunreach,
    :enetunreach
  ]

  @doc """
  Returns a cached object or fetches, stores, and returns it.
  Always returns `{:ok, %Object{}}` on success.
  """
  def get_cached_or_fetch_object(id, opts \\ []) do
    case Object.get_cached(ap_id: id) do
      {:ok, %{local: false, pointer_id: nil} = stray} when is_binary(id) ->
        if String.starts_with?(id, ActivityPub.Web.base_url()),
          do: local_over_stray(id, stray),
          else: {:ok, stray}

      {:ok, object} ->
        {:ok, object}

      {:error, {:remote_error, _}} ->
        warn("Fetch was attempted recently and resulted in an error, skip and return :not_found")
        {:error, :not_found}

      _ ->
        with {:ok, data} <- fetch_remote_object_from_id(id, opts) do
          cached_or_handle_incoming(data, Keyword.put(opts, :already_fetched, id))
        end
    end
  end

  @doc """
  Returns cached object data or fetches raw JSON (decoded map).
  Returns `{:ok, map}` on success — the map is the raw ActivityStreams JSON.
  """
  def get_cached_or_fetch_object_json(id, opts \\ []) do
    case Object.get_cached(ap_id: id) do
      {:ok, %{data: data}} ->
        {:ok, data}

      {:error, {:remote_error, _}} ->
        warn("Fetch was attempted recently and resulted in an error, skip and return :not_found")
        {:error, :not_found}

      _ ->
        fetch_remote_object_from_id(id, opts)
    end
  end

  defp get_cached_or_maybe_fetch_json(id, opts) do
    case Object.get_cached(ap_id: id) do
      {:ok, %{data: data}} ->
        {:ok, data}

      {:error, {:remote_error, _}} ->
        warn("Fetch was attempted recently and resulted in an error, skip and return :not_found")
        {:error, :not_found}

      _ ->
        case opts[:mode] do
          false ->
            debug("skip because of mode: false")
            nil

          mode when mode in [:async, nil] ->
            enqueue_fetch(
              id,
              Enum.into(opts[:worker_attrs] || %{}, %{
                "depth" => opts[:depth],
                "fetch_collection" => opts[:fetch_collection],
                "fetch_collection_entries" => opts[:fetch_collection_entries],
                "user_id" => opts[:user_id],
                "context" => opts[:triggered_by] || "get_cached_or_maybe_fetch_json"
              })
            )

          true ->
            fetch_remote_object_from_id(id, opts)

          other ->
            debug(other, "skip because of mode")
            nil
        end
    end
  end

  @doc """
  Checks if an object exists in the AP database and prepares it if not (local objects only).
  """
  def get_cached_object_or_fetch_pointer_id(pointer, opts \\ []) do
    Object.get_cached(pointer: pointer)
    |> maybe_handle_incoming(
      pointer,
      opts |> Keyword.put(:triggered_by, "get_cached_object_or_fetch_pointer_id")
    )
  end

  @doc """
  Checks if an object exists in the AP and Adapter databases and fetches and creates it if not.
  """
  def fetch_object_from_id(id, opts \\ [])

  def fetch_object_from_id(%{"type" => type, "object" => object}, opts)
      when is_in(type, ["Create", "Update"]) do
    # unwrap the activity and handle the inner object
    fetch_object_from_id(object, opts)
  end

  def fetch_object_from_id(id_or_object, opts) do
    # storm attribution: remote-object fetch (StormRecorder). Left the shared
    # fetch_fresh_object_from_id/2 untagged so actor-fetch keeps its own action tag.
    Logger.metadata(action: "fetch_object")
    opts = opts |> Keyword.put(:triggered_by, "fetch_object_from_id")

    # a user passed for the fetch signs it, and their keys are made now if they have none yet: this is where the work starts, whereas what it leads to (mirroring a group, its moderators) runs inside a transaction, where making them fails
    ensure_signing_keys(opts)

    case cached_or_handle_incoming(id_or_object, opts)
         |> debug("fetch_object_from_id -> cached_or_handled_incoming") do
      {:ok, object} ->
        {:ok, object}

      {:error, {:remote_error, _}} ->
        warn("Fetch was attempted recently and resulted in an error, skip and return :not_found")
        {:error, :not_found}

      {:reject, e} ->
        error(:reject, e)
        {:reject, e}

      _ when is_binary(id_or_object) ->
        fetch_fresh_object_from_id(id_or_object, opts)

      other ->
        error(other, "Could not process or fetch object")
    end
  end

  defp ensure_signing_keys(opts) do
    with {:ok, %Actor{} = actor} <- Utils.current_actor_from_opts(opts) do
      ActivityPub.Safety.Keys.ensure_keys_present(actor)

      # The service actor too: it signs what is fetched without a user (eg. a group's moderators, read while it is being mirrored, inside a transaction), and a lookup of it that finds nothing cached asks the database from the cache's own process, which cannot use the transaction's connection and times out. Until a user signed the first fetch, the service actor had been looked up (and so cached) by it.
      Utils.service_actor()
    end
  end

  # The actor that signs, with its keys, resolved here in the calling process: the request is signed in the HTTP layer, in another process, where a lookup of keys the cached actor lacks asks the database from outside the caller's transaction, and closes its connection
  defp signing_actor_with_keys(opts) do
    with {:ok, %Actor{} = actor} <- Utils.current_actor_from_opts(opts),
         {:ok, %Actor{} = with_keys} <- ActivityPub.Safety.Keys.ensure_keys_present(actor) do
      {:ok, with_keys}
    else
      _ -> Utils.current_actor_from_opts(opts)
    end
  end

  def fetch_objects_from_id(ids, opts \\ []) when is_list(ids) do
    Enum.take(ids, max_recursion())
    |> Enum.map(fn entry ->
      with {:ok, object} <- fetch_object_from_id(entry, opts) do
        object
      else
        e ->
          error(e, "Could not fetch or process object")
          nil
      end
    end)
  end

  @doc "Fetch a list of objects within recursion limits. Used for reply_to/context, and replies or similar collections."
  def maybe_fetch(entries, opts \\ [])
  def maybe_fetch([], _opts), do: nil

  def maybe_fetch(entries, opts) when is_list(entries) do
    depth = (opts[:depth] || 0) + 1

    if allowed_recursion?(depth) do
      max_items = Config.get([:instance, :federation_incoming_max_items]) || 5

      case opts[:mode] do
        false ->
          debug("skip because of mode: false")
          nil

        nil ->
          debug(
            "no mode specified: check if we're already inside an Oban worker before enqueuing a separate one"
          )

          if ProcessTree.get(:ap_oban_worker) do
            debug("already in worker: fetch synchronously")
            maybe_fetch(entries, opts |> Keyword.put(:mode, true))
          else
            debug("not in a worker: enqueue async fetch")
            maybe_fetch(entries, opts |> Keyword.put(:mode, :async))
          end

        :async ->
          for {id, index} <- Enum.with_index(entries) do
            entry_depth = depth + index

            if allowed_recursion?(entry_depth, max_items) do
              debug(id, "fetch recursed (async)")

              enqueue_fetch(
                id,
                Enum.into(opts[:worker_attrs] || %{}, %{
                  "depth" => entry_depth,
                  "max_depth" => max_items,
                  "fetch_collection" => opts[:fetch_collection],
                  "fetch_collection_entries" => opts[:fetch_collection_entries],
                  "fetch_context_opener" => opts[:fetch_context_opener],
                  #  just to keep track of who made the request
                  "user_id" => opts[:user_id],
                  # the local actors the delivered activity that led here is addressed to, one of whom signs the fetch
                  "addressed_to" => opts[:addressed_to],
                  "context" => opts[:triggered_by] || "maybe_fetch"
                })
              )
            else
              debug(id, "skip because of recursion limits")
            end
          end

        true ->
          for {id, index} <- Enum.with_index(entries) do
            entry_depth = depth + index

            if allowed_recursion?(entry_depth, max_items) do
              debug(id, "fetch recursed (inline)")

              fetch_object_from_id(id,
                depth: entry_depth,
                user_id: opts[:user_id],
                addressed_to: opts[:addressed_to],
                fetch_context_opener: opts[:fetch_context_opener]
              )
            end
          end

        other ->
          debug(other, "skip because of unsupported :mode")
          nil
      end
    else
      debug(depth, "skip because of recursion limits")
      nil
    end
  end

  def maybe_fetch(entries, opts), do: maybe_fetch(List.wrap(entries), opts)

  def enqueue_fetch(id, worker_attrs \\ %{}) do
    Workers.RemoteFetcherWorker.enqueue(
      "fetch_remote",
      Enum.into(worker_attrs || %{}, %{
        "id" => id
      })
    )
  end

  def fetch_fresh_object_from_id(id, opts \\ [])

  def fetch_fresh_object_from_id(%{data: %{"id" => id}}, opts),
    do: fetch_fresh_object_from_id(id, opts)

  def fetch_fresh_object_from_id(%{"id" => id}, opts), do: fetch_fresh_object_from_id(id, opts)

  def fetch_fresh_object_from_id(id, opts) when is_binary(id) do
    opts = opts |> Keyword.put(:triggered_by, "fetch_fresh_object_from_id")
    base_url = ActivityPub.Web.base_url()

    with true <- String.starts_with?(id, "http"),
         false <- String.starts_with?(id, base_url),
         {:ok, data} <- fetch_remote_object_from_id(id, opts) |> debug("fetched"),
         {:ok, object} <-
           store_fetched(data, Keyword.put(opts, :already_fetched, id))
           |> debug("fetch_fresh_object_from_id -> stored") do
      {:ok, object}
    else
      # not a web address (eg. a `did:` or `urn:`), so there is nothing to fetch
      false ->
        {:error, :not_found}

      true ->
        maybe_get_local(id)

      {:reject, e} ->
        error(:reject, e)
        {:reject, e}

      {:error, e} ->
        {:error, e}

      other ->
        error(other)
    end
  end

  # What a fresh fetch got, stored. An object we already hold is replaced by the same rule as any copy that arrives again (`ActivityPub.Safety.replaces?/3`), the origin's copy being vouched for (`fetched`): so it wins unless provably older, and an identical one only changes the mark. Before this, the held copy was returned and the fetched one dropped. An actor is re-handled anyway (`cached_or_handle_incoming/2`), and an activity we hold is left as it is: it does not change.
  # deleted at its origin: deleted here too, as if its owner's `Delete` had arrived (the fetch from its origin vouches for it), so the adapter removes what it made of it
  defp store_fetched(%{"id" => id, "type" => "Tombstone"} = data, opts) when is_binary(id) do
    case Object.get_cached(ap_id: id) do
      {:ok, %Object{data: %{"type" => type}} = stored}
      when type != "Tombstone" and not is_in(type, :supported_actor_types) and
             not is_in(type, :all_supported_activity_types) ->
        with {:ok, _delete} <- ActivityPub.delete(stored, false, opts) do
          Object.get_cached(ap_id: id)
        end

      _ ->
        cached_or_handle_incoming(data, opts)
    end
  end

  defp store_fetched(%{"id" => id} = data, opts) when is_binary(id) do
    case Object.get_cached(ap_id: id) do
      {:ok, %Object{data: %{"type" => type}} = stored}
      when not is_in(type, :supported_actor_types) and
             not is_in(type, :all_supported_activity_types) ->
        replace_with_fetched(stored, data, opts)

      _ ->
        cached_or_handle_incoming(data, opts)
    end
  end

  defp store_fetched(data, opts), do: cached_or_handle_incoming(data, opts)

  defp replace_with_fetched(%Object{data: stored_data} = stored, data, opts) do
    # vouched for by its own proof or LD signature when that holds, as a first fetch is (`maybe_with_author_signature/2`)
    opts = maybe_with_author_signature(opts, data)
    authenticated = opts[:authenticated] || :fetched

    incoming =
      data
      # nobody signed a `Create` of a fetched copy, so its author goes by the host of its id
      |> Transformer.fix_object(Keyword.delete(opts, :signed_by))
      # what we gave the stored copy when the origin's had none, as `Object.insert` would
      |> Map.put_new("published", stored_data["published"])
      |> keep_stored_edit_history(stored_data)

    # TODO: tell the adapter when the data changed and it holds the object, as an edit (see the TODO at `Transformer.maybe_replace_object/2`)
    if ActivityPub.Safety.replaces?(stored, incoming, authenticated),
      do: Object.replace(stored, incoming, authenticated, opts),
      else: {:ok, stored}
  end

  # the stored edit history, when it is kept and the origin's copy has none (`keep_received_edit_history`)
  defp keep_stored_edit_history(incoming, %{"formerRepresentations" => history}) do
    if Config.get(:keep_received_edit_history, false) == true,
      do: Map.put_new(incoming, "formerRepresentations", history),
      else: incoming
  end

  defp keep_stored_edit_history(incoming, _stored_data), do: incoming

  defp maybe_get_local(id) when is_binary(id) do
    warn(id, "seems we're trying to fetch a local object...")

    case Object.get_cached(ap_id: id) do
      {:error, :not_found} ->
        warn(id, "could not find in cache or AP db, looking it up from the adapter...")
        Adapter.get_actor_by_ap_id(id)

      {:ok, %{local: false, pointer_id: nil} = stray} ->
        local_over_stray(id, stray)

      found ->
        found
    end
  end

  # One of our URLs stored as a remote object with nothing of ours behind it is a stray copy (eg. our own actor listed in full in a document from elsewhere), which must not stand in for what is ours: the local actor is asked for first, and the copy kept only when there is none.
  defp local_over_stray(id, stray) do
    warn(id, "found a remote copy of a local URL, looking it up from the adapter first...")

    case Adapter.get_actor_by_ap_id(id) do
      {:ok, _} = local -> local
      _ -> {:ok, stray}
    end
  end

  def cached_or_handle_incoming(id_or_data, opts \\ [])

  def cached_or_handle_incoming(%{"type" => type} = id_or_data, opts)
      when is_in(type, :supported_actor_types) do
    debug("create/update an Actor")
    |> debug("opts")

    handle_fetched(
      id_or_data,
      opts |> Keyword.put(:triggered_by, "cached_or_handle_incoming")
    )
  end

  def cached_or_handle_incoming(id_or_data, opts)
      when is_binary(id_or_data) or
             (is_map(id_or_data) and
                (is_map_key(id_or_data, :ap_id) or is_map_key(id_or_data, "id"))) do
    Object.get_cached(ap_id: id_or_data)
    |> debug("got from cache")
    |> maybe_handle_incoming(
      id_or_data,
      opts |> Keyword.put(:triggered_by, "cached_or_handle_incoming")
    )
  end

  def cached_or_handle_incoming(%ActivityPub.Object{} = object, opts) do
    # TODO: clean up workaround
    maybe_handle_incoming(
      {:ok, object},
      object,
      opts |> Keyword.put(:triggered_by, "cached_or_handle_incoming")
    )
  end

  def cached_or_handle_incoming(%{status: _, body: _} = data, _opts) do
    # returning the raw HTML
    {:ok, data}
  end

  def cached_or_handle_incoming(id_or_data, _opts) do
    err(id_or_data, "Unexpected AP data")
  end

  defp maybe_handle_incoming(cached, id_or_data, opts) do
    opts = opts |> Keyword.put(:triggered_by, "maybe_handle_incoming")

    case cached do
      # {:ok, %{local: true}} ->
      #   debug("local object so don't treat as incoming")
      #   {:ok, cached}

      {:ok, %{pointer_id: nil, data: data} = _object} ->
        warn(
          "seems the object was already cached in object table, but not processed/saved by the adapter"
        )

        handle_fetched(data, opts)
        |> debug("re-handled")

      {:ok, %Object{data: %{"type" => type}} = object}
      when is_in(type, :supported_actor_types) ->
        debug("Object is an actor, so should be formatted")
        {:ok, Actor.format_remote_actor(object)}

      {:ok, %Object{data: %{"replies" => _replies} = data}} ->
        if opts[:fetch_collection_entries] || opts[:fetch_collection] do
          debug("object is ready as-is, let's maybe fetch replies though...")

          fetch_replies(data, opts)
        else
          debug("object is ready as-is, and not fetching replies")
        end

        cached

      {:ok, _} ->
        debug("object is ready as-is")

        cached

      {:error, :not_found} when is_map(id_or_data) ->
        case id_or_data do
          %{local: true} ->
            debug("local object so don't treat as incoming")
            {:ok, id_or_data}

          _ ->
            debug(id_or_data, "seems like a new-to-us remote object")

            handle_fetched(id_or_data, opts)
            |> debug("handled")
        end

      {:error, :not_found} ->
        warn(id_or_data, "No such object has been cached")
        {:error, :not_found}

      other ->
        error(other)
    end
  end

  # Reaching here means WE chose to take this in: resolved by id, or embedded in something we were
  # already ingesting, unlike an inbox delivery, which calls `handle_incoming` directly. That licenses lenient authorship handling (see `Transformer.resolve_author/2`).
  #
  # Except when the ingestion is itself part of a delivery: resolving an object embedded in a document someone POSTed to us must NOT relabel it as fetched, or an authorless object could be laundered past the rule by embedding it in a delivered activity.
  defp maybe_mark_fetched(opts, data) do
    if opts[:from_inbox],
      do: opts,
      else: Keyword.put_new(opts, :already_fetched, Object.get_ap_id(data) || true)
  end

  # A document we fetched is checked for its own proof or LD signature, as a delivered one is (`Safety.with_author_signature/2`). Not what is part of a delivery, or already vouched for: that was checked with its delivery. One that does not hold leaves it `:fetched`, as its origin served it.
  # Not an actor's: it signs its own document with a key that document lists, so its proof shows only that it was signed by the key it names, and fetching it from its origin is what vouches for it. Checking it would also look up its signer, the very actor being fetched, which is not stored yet, so it would be fetched and checked again, without end.
  defp maybe_with_author_signature(opts, %{"type" => type})
       when is_in(type, :supported_actor_types),
       do: opts

  defp maybe_with_author_signature(opts, %{} = data) do
    if opts[:from_inbox] || opts[:authenticated] do
      opts
    else
      case ActivityPub.Safety.with_author_signature(opts, data) do
        {:ok, opts} -> opts
        _does_not_hold -> opts
      end
    end
  end

  defp maybe_with_author_signature(opts, _data), do: opts

  defp handle_fetched(%{data: data}, opts), do: handle_fetched(data, opts)

  defp handle_fetched(data, opts) do
    # debug(data, "data")

    opts =
      opts
      |> Keyword.put(:triggered_by, "handle_fetched")
      |> maybe_mark_fetched(data)
      |> maybe_with_author_signature(data)
      |> debug("opts")

    id = data["id"]

    with {:ok, object} <- Transformer.handle_incoming(data, opts) |> debug("handled") do
      #  :ok <- check_if_public(object.public) do # huh?
      fetch_collection_mode = opts[:fetch_collection]
      skip_fetch_collection? = !fetch_collection_mode
      fetch_collection_entries = opts[:fetch_collection_entries]
      # skip_fetch_collection_entries? = !fetch_collection_entries

      case object do
        %Actor{data: %{"outbox" => outbox}}
        when is_binary(outbox) and skip_fetch_collection? == false ->
          debug(
            outbox,
            "An actor was fetched, fetch outbox collection (and maybe queue a fetch of entries as well)"
          )

          maybe_fetch_collection(outbox,
            mode: fetch_collection_mode,
            triggered_by: opts[:triggered_by]
          )

          {:ok, object}

        # %{data: %{"type" => type} = collection}
        # when is_in(type, :collection_types)
        # and skip_fetch_collection_entries? == false ->
        #   debug(
        #     fetch_collection_entries,
        #     "A collection was fetched, queue a fetch of entries as well"
        #   )

        #   handle_collection(collection,
        #     mode: fetch_collection_entries,
        #     triggered_by: opts[:triggered_by]
        #   )

        #   {:ok, object}

        %{"type" => type} = collection
        when is_in(type, :collection_types) and
               fetch_collection_entries != false ->
          debug(
            fetch_collection_entries,
            "A collection was fetched, queue a fetch of entries as well"
          )

          handle_collection(
            collection,
            opts
            |> Keyword.put(:mode, fetch_collection_entries)
          )
          |> maybe_fetch_context_opener(opts)

          {:ok, object}

        %{data: %{"type" => "Create"}, object: %{id: _}} = created ->
          {:ok, created_object(created)}

        # a `Create` of the very document we asked for, naming it by id: the caller wants the document. A fetched `Create` is returned as it is
        %{data: %{"type" => "Create", "object" => ref}} = created ->
          if Object.get_ap_id(ref) == id,
            do: {:ok, created_object(created)},
            else: {:ok, created}

        _ ->
          {:ok, object}
      end
    else
      e ->
        error(e)
    end
  end

  @doc """
  The object a stored `Create` is about, with the `Create`'s pointer (what the adapter made of it): what storing an object returns, as a standalone object is stored inside a virtual `Create` (`Transformer.handle_incoming/2`). A `Create` that only names its object by id (one we already held, eg. ingested while its own thread `context` was being fetched) is followed to the stored object. Anything else is returned as it is, as is a `Create` whose object we don't hold.
  """
  # TODO: a fetch of an ACTIVITY's id (a `Create` URL) also gets the object inside it rather than the activity asked for, as this cannot tell a virtual `Create` from a real one
  def created_object(
        %{
          data: %{"type" => "Create"},
          object: %{id: _} = object,
          pointer_id: created_pointer_id,
          pointer: created_pointer
        } = _activity
      ) do
    object
    |> Utils.maybe_put(:pointer_id, created_pointer_id || Utils.uid(created_pointer))
    |> Utils.maybe_put(:pointer, created_pointer)
  end

  def created_object(%{data: %{"type" => "Create", "object" => ref}} = activity) do
    with ap_id when is_binary(ap_id) <- Object.get_ap_id(ref),
         {:ok, %Object{} = object} <- Object.get_cached(ap_id: ap_id) do
      # its pointer is the one on its own row, which is where the adapter links it
      object
    else
      _ -> activity
    end
  end

  def created_object(other), do: other

  def fetch_outbox(actor, opts \\ [])

  def fetch_outbox(%{data: %{"outbox" => outbox}}, opts) do
    fetch_outbox(%{"outbox" => outbox}, opts)
  end

  def fetch_outbox(%{"outbox" => outbox}, opts) when is_binary(outbox) do
    debug(
      outbox,
      "fetch outbox collection (and maybe queue a fetch of entries as well)"
    )

    fetch_collection(
      outbox,
      opts
      |> Keyword.put(:mode, opts[:fetch_collection] || opts[:mode] || :async)
      |> Keyword.put(:triggered_by, opts[:triggered_by] || "fetch_outbox")
    )
  end

  def fetch_outbox(other, opts) do
    with {:ok, %{data: %{"outbox" => outbox}}} when is_binary(outbox) <-
           Actor.get_cached(other) do
      fetch_outbox(%{"outbox" => outbox}, opts)
    end
  end

  def fetch_thread(actor, opts \\ [fetch_collection: :async])

  def fetch_thread(%{data: data}, opts) do
    fetch_thread(data, opts)
  end

  def fetch_thread(%{"id" => _} = data, opts) do
    data
    |> Transformer.fix_replies(opts)
    |> Transformer.fix_in_reply_to(opts)
    |> Transformer.fix_context(opts)

    # |> debug()
  end

  def fetch_thread(other, opts) do
    with {:ok, %{data: data}} <- Object.get_cached(other) |> debug("got_object") do
      fetch_thread(data, opts)
    else
      {:error, :not_found} ->
        error(other, "Could not find replies in ActivityPub data")

      e ->
        error(e, "Could not find replies in ActivityPub data")
    end
  end

  def fetch_replies(actor, opts \\ [fetch_collection: :async])

  def fetch_replies(%{data: %{"replies" => replies}}, opts) do
    fetch_replies(%{"replies" => replies}, opts)
  end

  def fetch_replies(%{"replies" => replies}, opts) do
    Transformer.fix_replies(%{"replies" => replies |> debug("fetching replies")}, opts)
    # |> debug()
  end

  def fetch_replies(%{"id" => _} = data, _opts) do
    error(data, "Could not find replies in ActivityPub data")
  end

  def fetch_replies(other, opts) do
    with {:ok, %{data: %{"replies" => replies} = _data}} <-
           Object.get_cached(other) |> debug("got_object") do
      fetch_replies(%{"replies" => replies}, opts)
    else
      {:error, :not_found} ->
        error(other, "Could not find replies in ActivityPub data")

      e ->
        error(e, "Could not find replies in ActivityPub data")
    end
  end

  @doc """
  Fetches an AS2 object from remote AP ID.

  The part of an id after `#` is not sent to a server, so an id with one (eg. a Mastodon like, `https://host/users/alice#likes/1`) gets whatever is at the address before it (there, the liker). That is taken only when its id is exactly the one asked for, else this gives `{:error, :not_found}`. Nothing is requested when we already hold what is at that address, under its own id.
  """
  def fetch_remote_object_from_id(id, options \\ []) do
    case id |> to_string() |> String.split("#", parts: 2) do
      [address, _fragment] -> fetch_id_with_fragment(id, address, options)
      _ -> do_fetch_remote_object_from_id(id, options)
    end
  end

  defp fetch_id_with_fragment(id, address, options) do
    with false <- held_under_own_id?(address),
         {:ok, %{"id" => other_id}} when is_binary(other_id) and other_id != id <-
           do_fetch_remote_object_from_id(id, options) do
      debug(other_id, "got another object than the one asked for, so not using it for #{id}")
      cache_fetch_error(id, :not_found)
      {:error, :not_found}
    else
      true ->
        debug(id, "what is at this address is already held as another object, so not fetching it")
        {:error, :not_found}

      fetched_or_error ->
        fetched_or_error
    end
  end

  defp held_under_own_id?(address),
    do: match?({:ok, %{data: %{"id" => ^address}}}, Object.get_cached(ap_id: address))

  defp do_fetch_remote_object_from_id(id, options) do
    debug(id, "Attempting to fetch ActivityPub object")
    # debug(self())

    with true <- Config.federating?() != false || error("Federation is disabled"),
         true <-
           allowed_recursion?(options[:depth], options[:max_depth]) ||
             error("Stopping to avoid too much recursion"),
         true <-
           String.starts_with?(id, "http") || error("Unsupported URL (should start with http)"),
         uri <- URI.parse(id),
         true <-
           options[:force_instance_reachable] || Instances.reachable?(uri) ||
             error(Instances.written_off_reason(uri)),
         true <-
           not String.starts_with?(id, ActivityPub.Web.base_url()) || {:error, :is_local},
         format <-
           options[:signature_format] ||
             Instances.get_or_discover_signature_format(
               uri,
               Keyword.take(options, ActivityPub.Safety.ORF.federation_opts_keys())
             ),
         # headers <-
         #   [{"Accept", "application/activity+json"}]
         #   |> Keys.maybe_add_fetch_signature_headers(
         #     uri,
         #     Keyword.put(options, :signature_format, format)
         #   )
         #   |> debug("ready to fetch #{inspect(id)} with signature headers"),
         headers <- [{"Accept", "application/activity+json"}],
         {:ok, %{body: body, status: code, headers: resp_headers} = response}
         when code in 200..299 <-
           get_signed(
             id,
             headers,
             # `ActivityPub.Safety.ORF` checks the instance's (and this user's) block/allow lists, on every hop
             Keyword.take(options, ActivityPub.Safety.ORF.federation_opts_keys()),
             # was `Keyword.take(options, [:current_actor, :date])`, which signed a fetch made for a user as the service actor
             Keyword.take(options, [:date]) ++
               [current_actor: signing_actor_with_keys(options), signature_format: format]
           )
           |> debug("fetch_done"),
         _ <- Instances.handle_successful_contact(uri),
         _ <- ActivityPub.Safety.HTTP.Signatures.maybe_cache_accept_signature(uri, resp_headers) do
      with {:ok, data} <- Jason.decode(body),
           # before containment, so documents we go on to REJECT are observed too
           _ <-
             ActivityPub.Observer.maybe_observe(data, %{
               source: :fetch,
               url: id,
               status: code,
               headers: resp_headers
             }),
           # whatever else is skipped, a document must come from the host it names in its `id`
           {:ok, data} <- contain_fetched_id_host(data, final_fetch_url(response, id), options),
           {true, _} <-
             {options[:skip_contain_origin_check] ||
                Containment.contain_origin(Utils.ap_id(data) || id, data) ||
                {:error, :not_contained}, data} do
        if !options[:return_tombstones] and
             (Object.is_deleted?(data) or Object.is_suspended?(data)) do
          debug(options, "object was marked as deleted/suspended, return as not found")
          cache_fetch_error(id, :not_found)
          {:error, :not_found}
        else
          # Opportunistically extract generator info from fetched data
          maybe_extract_generator_from_fetched(id, data)
          {:ok, data}
        end
      else
        returned -> handle_fetch_error(returned, id, options, code, resp_headers)
      end
    else
      returned -> handle_fetch_error(returned, id, options)
    end
  end

  # A signed GET: `ActivityPub.Federator.HTTP.SignFetch` signs the request, again for each redirect hop.
  # A draft-cavage signature names the request target, which we sign with the query; some servers check it against the path alone (Mobilizon, Mitra, Bonfire before it took both). So a URL with a query that is refused (401 or 403) is asked once more, signed the other way, and the way its host took is remembered with what else we learn about a host (`Instances.put_host_cache/3`, `:sign_query`), to ask that way first the next time. Cost: one more request for a refusal of such a URL, whatever its reason.
  defp get_signed(id, headers, http_opts, sign_opts) do
    if sign_opts[:signature_format] != :rfc9421 and has_query?(id) do
      # with the query, unless this host was found to take the path alone
      sign_query? = Instances.get_host_cache(id, :sign_query) != false

      case get_signed(id, headers, http_opts, sign_opts, sign_query?) do
        {:ok, %{status: code}} = refused when code in [401, 403] ->
          debug(id, "refused, asking again with the request target signed the other way")

          case get_signed(id, headers, http_opts, sign_opts, not sign_query?) do
            {:ok, %{status: code}} = taken when code in 200..299 ->
              Instances.put_host_cache(id, :sign_query, not sign_query?)
              taken

            _ ->
              refused
          end

        other ->
          other
      end
    else
      HTTP.get(id, headers, Keyword.put(http_opts, :sign_fetch, sign_opts))
    end
  end

  defp get_signed(id, headers, http_opts, sign_opts, sign_query?) do
    HTTP.get(
      id,
      headers,
      Keyword.put(http_opts, :sign_fetch, Keyword.put(sign_opts, :sign_query, sign_query?))
    )
  end

  defp has_query?(id) when is_binary(id), do: URI.parse(id).query not in [nil, ""]
  defp has_query?(_), do: false

  # The URL the document was served from, after redirects (`Tesla.Middleware.FollowRedirects` returns the env of the last hop). An adapter that sets no `url` leaves the requested one.
  defp final_fetch_url(%{url: url}, _id) when is_binary(url) and url != "", do: url
  defp final_fetch_url(_response, id), do: id

  # A fetched document is only taken if the host of its `id` is the host it was fetched from, so a server cannot define an object (an actor and its key above all) of another host. And no remote host defines an id of this instance.
  # One served from another host (an alias or a mirror) is taken in two cases, and neither makes that host a source of truth: it carries a proof or signature that holds (`vouched_cross_host?/1`), or its id's own host serves the same document (fetched once from there, and a fetch from there is not followed further).
  defp contain_fetched_id_host(%{"id" => doc_id} = data, fetched_from, options)
       when is_binary(doc_id) do
    doc_authority = Utils.authority(doc_id)

    cond do
      doc_authority == Utils.authority(ActivityPub.Web.base_url()) ->
        error(doc_id, "A fetched document claims an id on this instance")
        {:error, :local_id_claimed}

      doc_authority == Utils.authority(fetched_from) ->
        {:ok, data}

      options[:refetched_from_id] ->
        mismatched_id_host(doc_id, fetched_from)

      vouched_cross_host?(data) ->
        {:ok, data}

      true ->
        case fetch_remote_object_from_id(doc_id, Keyword.put(options, :refetched_from_id, true)) do
          {:ok, %{"id" => ^doc_id} = refetched} -> {:ok, refetched}
          _ -> mismatched_id_host(doc_id, fetched_from)
        end
    end
  end

  defp contain_fetched_id_host(data, _fetched_from, _options), do: {:ok, data}

  defp mismatched_id_host(doc_id, fetched_from) do
    error(
      doc_id,
      "A fetched document's id is not on the host it was fetched from (#{fetched_from})"
    )

    {:error, :wrong_id_host}
  end

  # Whether the document's own proof (FEP-8b32) or LD signature holds, made by its owner with a key that owner's origin serves (`ActivityPub.Safety.author_signature/1`). An actor's document counts only for an actor we already hold, so the key is the one we have (or its rotation, as its origin serves it): a self-signed document of an actor we do not know vouches for nothing.
  defp vouched_cross_host?(%{"id" => doc_id} = data) do
    (not actor_document?(data) or match?({:ok, _}, Object.get_cached(ap_id: doc_id))) and
      match?({:ok, _}, ActivityPub.Safety.author_signature(data))
  end

  defp actor_document?(%{"type" => type}),
    do: type |> List.wrap() |> Enum.any?(&(&1 in Config.supported_actor_types()))

  defp actor_document?(_), do: false

  defp maybe_extract_generator_from_fetched(id, %{"generator" => _} = data) do
    do_extract_generator(id, data)
  end

  # Application/service actors have `implements` directly (they are the generator)
  defp maybe_extract_generator_from_fetched(id, %{"implements" => _} = data) do
    do_extract_generator(id, data)
  end

  defp maybe_extract_generator_from_fetched(_, _), do: :ok

  defp do_extract_generator(id, data) do
    host = Utils.authority(id)

    if host && is_nil(ActivityPub.Safety.HTTP.Signatures.get_signature_format(host)) do
      ActivityPub.Safety.HTTP.Signatures.maybe_extract_generator_info(host, data)
    end
  end

  defp handle_fetch_error(returned, id, options, status \\ nil, headers \\ nil) do
    # a host that answered is up, whatever it answered, so it clears the flag as a 2xx does (a 2xx already did, before decoding). Only "I could not take this request" says otherwise, as for deliveries
    with {:ok, %{status: code}} when is_integer(code) <- returned,
         false <- ActivityPub.Federator.APPublisher.unreachable_status?(code) do
      Instances.handle_successful_contact(id)
    end

    case returned do
      {:ok, %{status: 401} = ret} ->
        debug(id, "Received a 401 - authentication required response")
        {:error, maybe_error_body(ret) || :needs_login}

      {:ok, %{status: 403} = ret} ->
        reason = maybe_error_body(ret) || :forbidden
        cache_fetch_error(id, reason)
        debug(id, "Received a 403 - forbidden response")
        {:error, reason}

      {:ok, %{status: 304}} ->
        debug(
          "HTTP I am a teapot - we use this for unavailable mocks in tests - return cached object if any or the original ID or object"
        )

        case Object.get_cached(ap_id: id) do
          {:ok, object} -> {:ok, object}
          _ -> {:ok, id}
        end

      {:ok, %{status: code, body: body}}
      when code in [404, 410] and is_binary(body) and body != "" ->
        with true <- options[:return_tombstones],
             {:ok, data} <- Jason.decode(body) do
          warn(
            data,
            "Not found - ActivityPub remote replied with #{code} and an object (maybe a Tombstone)"
          )

          case data do
            %{"suspended" => true} ->
              {:ok, data}

            %{"type" => "Tombstone"} ->
              {:ok, data}

            %{"type" => "Delete"} ->
              {:ok, data}

            %{"object" => %{"type" => "Tombstone"} = actor} ->
              {:ok, actor}

            _ ->
              cache_fetch_error(id, :not_found)
              {:error, :not_found}
          end
        else
          e ->
            warn(
              e,
              "Not found - ActivityPub remote replied with #{code}, and did not request `return_tombstones` or could not process body"
            )

            cache_fetch_error(id, :not_found)
            {:error, :not_found}
        end

      {:ok, %{status: code}} when code in [404, 410] ->
        warn(id, "Not found - ActivityPub remote replied with #{code}")
        cache_fetch_error(id, :not_found)
        {:error, :not_found}

      {:error, %Jason.DecodeError{data: data} = json_error} ->
        with true <- is_list(headers),
             linked_object_id when is_binary(linked_object_id) <-
               Enum.find_value(headers, fn
                 {"link", link} -> maybe_parse_header_url(link, "application/activity+json")
                 _ -> false
               end) do
          info(headers, "fetch activity+json link found in headers")
          fetch_remote_object_from_id(linked_object_id, options)
        else
          e ->
            error(e, "Could not fallback to finding the object in headers")

            with {:ok, doc} <- Floki.parse_document(data),
                 link <- Floki.find(doc, "link[type='application/activity+json']"),
                 [linked_object_id] when linked_object_id != id <- Floki.attribute(link, "href") do
              info(link, "fetch activity+json link found in html")
              fetch_remote_object_from_id(linked_object_id, options)
            else
              e ->
                cache_fetch_error(id, :invalid_json)
                error(e, "Could not fallback to finding the object in (headers nor) HTML")

                if options[:return_html_as_fallback] do
                  {:ok, %{status: status || 200, body: data, headers: headers}}
                else
                  error(json_error, "Invalid ActivityPub JSON")
                end
            end
        end

      # the host did not answer at all. Recorded for each of these, not only a refused connection, since `updated_at` is the last attempt: a probe of a host we gave up on that times out has to close the gate again, or every fetch to it waits out its own timeout
      # {:error, :econnrefused} ->
      {:error, reason} when reason in @no_answer_errors ->
        # remembered for the same short while as a 404, so the many objects naming one dead host (eg. an imported outbox of a closed instance) don't each wait out a connection attempt
        cache_fetch_error(id, :network_error)
        Instances.set_unreachable(id)
        error("Could not connect to ActivityPub remote")
        {:error, :network_error}

      {:error, :is_local} ->
        with {:ok, actor} <- maybe_get_local(id) do
          {:ok, actor}
        else
          {:error, :not_found} ->
            {:error, :is_local}

          e ->
            error(
              e,
              "the caller attempted to fetch a local object (which doesn't seem to be a local actor)"
            )
        end

      {{:error, e}, data} ->
        # cache_fetch_error(id)
        error(data, "A fetched document was refused: #{inspect(e)}")
        {:error, e}

      {:error, e} ->
        # cache_fetch_error(id)
        error(e)

      {:ok, %{status: _code} = ret} ->
        reason = maybe_error_body(ret) || :network_error
        cache_fetch_error(id, reason)
        error(ret, "ActivityPub remote replied with unexpected HTTP code")
        {:error, reason}

      {:reject, e} ->
        {:reject, e}

      e ->
        # cache_fetch_error(id)
        error(e, "Error trying to connect with ActivityPub remote")
    end
  end

  # Was stored where nothing reads it, so a URL that just failed was fetched again every time
  # def cache_fetch_error(id) do
  #   Cachex.put(:ap_actor_cache, id, {:error, :remote_error})
  # end

  @doc "Remembers that fetching `id` just failed, and why (`reason`, as the fetch gave it: `:not_found` for a 404 or 410, the refusal for a 403, `:network_error` for no answer, `:invalid_json`), as `{:error, {:remote_error, reason}}`, where the checks before a fetch read it (`Object.get_cached(ap_id: id)`), so that the threads and collections naming it don't each fetch it again. Kept for `[:activity_pub, :fetch_error_cache_ttl]` (default a minute), short so that a later request, eg. joining a group whose collection could not be read when it was found, tries again; `false` or `0` caches no errors."
  def cache_fetch_error(id, reason \\ :remote_error) do
    case Config.get(:fetch_error_cache_ttl, to_timeout(minute: 1)) do
      ttl when is_integer(ttl) and ttl > 0 ->
        if Utils.cache_enabled?(),
          do:
            Cachex.put(
              :ap_object_cache,
              Utils.ap_cache_key(:ap_id, id),
              {:error, {:remote_error, reason}},
              expire: ttl
            )

      _ ->
        nil
    end
  end

  def maybe_parse_header_url(str, type) do
    case String.split(str, ">", parts: 2) do
      [url_part, rest] ->
        if String.contains?(rest, type), do: String.trim_leading(url_part, "<")

      _ ->
        nil
    end
  end

  @error_body_prefix "Remote response with HTTP "

  @doc """
  Whether a fetch error is the remote refusing us (HTTP 401 or 403), as opposed to failing.

  Recognises the errors this module returns for those codes: `:needs_login`, `:forbidden`, or the message read from the response body. An error that was reshaped after leaving the fetcher (eg. wrapped in another tuple, or a body message rewritten) gives `false`.

      iex> ActivityPub.Federator.Fetcher.refused?({:error, :needs_login})
      true
      iex> ActivityPub.Federator.Fetcher.refused?({:error, "Remote response with HTTP 403: blocked"})
      true
      iex> ActivityPub.Federator.Fetcher.refused?({:error, :network_error})
      false
  """
  def refused?({:error, reason}), do: refused?(reason)
  def refused?(reason) when reason in [:needs_login, :forbidden], do: true
  def refused?(@error_body_prefix <> "401:" <> _), do: true
  def refused?(@error_body_prefix <> "403:" <> _), do: true
  def refused?(_), do: false

  @doc """
  Whether a fetch error is a 401 whose message says the remote could not verify our signature (it names a signature, authentication, verification or key). That can mean the remote holds a stale copy of our key, or that our signing is broken, so a caller may want to report it where an ordinary refusal is expected.

  Reads the message from the response body, so a 401 with no body (`:needs_login`) gives `false`, as does a 403. The words are a guess at what servers send, not a standard: a server that words its message otherwise gives `false`.

      iex> ActivityPub.Federator.Fetcher.signature_refused?({:error, "Remote response with HTTP 401: authentication NOT PASSED for public key"})
      true
      iex> ActivityPub.Federator.Fetcher.signature_refused?({:error, :needs_login})
      false
  """
  def signature_refused?({:error, reason}), do: signature_refused?(reason)

  def signature_refused?(@error_body_prefix <> "401:" <> message),
    do: message =~ ~r/signature|authenticat|verif|key/i

  def signature_refused?(_), do: false

  defp maybe_error_body(%{body: body, status: code}) when is_binary(body) and body != "" do
    prefix = "#{@error_body_prefix}#{code}:"

    case Jason.decode(body) do
      {:ok, %{"error" => %{"message" => e}}} ->
        "#{prefix} #{e}"

      {:ok, %{"error" => e}} ->
        "#{prefix} #{e}"

      {:ok, %{"message" => e}} ->
        "#{prefix} #{e}"

      _ ->
        nil
    end
  end

  defp maybe_error_body(_), do: nil

  # defp check_if_public(public) when public == true, do: :ok
  # discard for now, to avoid privacy leaks
  # defp check_if_public(_public), do: {:error, "Not public"}

  def maybe_fetch_collection(ap_id, opts) do
    fetch_collection(
      ap_id,
      opts
      |> Keyword.put_new(:mode, false)
    )
  end

  @spec fetch_collection(String.t() | map()) :: {:ok, [Object.t()]} | {:error, any()}
  def fetch_collection(ap_id, opts \\ [])

  def fetch_collection(ap_id, opts) when is_binary(ap_id) do
    opts =
      opts
      |> Keyword.put(:triggered_by, "fetch_collection")
      |> debug("opts")

    case opts[:mode] do
      false ->
        debug("skip")
        {:ok, []}

      :async ->
        debug("queue collection to be fetched async")

        {:ok,
         maybe_fetch(
           ap_id,
           opts
           |> Keyword.put_new(:fetch_collection_entries, :async)
           # |> Keyword.put_new(:skip_cache, true)
         )}

      entries_async_mode ->
        warn(
          entries_async_mode,
          "fetching collection synchronously (blocking operation) and then queuing entries to be fetched async"
        )

        with {:ok, page} <-
               fetch_collection_root(ap_id, opts)
               |> debug("collection fetched"),
             :ok <- check_max_total(page, opts[:max_total]) do
          {:ok, handle_collection(page, opts)}
        else
          {:error, {:over_max_total, _}} = too_many ->
            warn(
              too_many,
              "skipping collection #{ap_id}, it has more items than the maximum asked"
            )

            too_many

          e ->
            err(e, "Could not fetch collection #{ap_id}")
        end
    end
  end

  def fetch_collection(%{"type" => type} = page, opts)
      when is_in(type, [
             "Collection",
             "OrderedCollection",
             "CollectionPage",
             "OrderedCollectionPage"
           ]) do
    {:ok, handle_collection(page, opts |> Keyword.put(:triggered_by, "fetch_collection"))}
  end

  def fetch_collection(%{data: %{"type" => type} = page}, opts)
      when is_in(type, [
             "Collection",
             "OrderedCollection",
             "CollectionPage",
             "OrderedCollectionPage"
           ]) do
    {:ok, handle_collection(page, opts |> Keyword.put(:triggered_by, "fetch_collection"))}
  end

  def fetch_collection(other, opts) do
    with {:ok, %{data: %{"id" => collection_ap_id}}} when is_binary(collection_ap_id) <-
           Object.get_cached(other) do
      fetch_collection(
        collection_ap_id,
        opts |> Keyword.put(:triggered_by, "fetch_collection")
      )
    end
  end

  # The actor a fetch is signed as: the `current_actor` the caller gave, else the user or actor it passed for the checks (`:current_user`, `:by_actor`, `:user_id`, `:user_ids`) if that is local, else none (the service actor signs). The remote server learns which of our users looked something up.
  # Moved to `ActivityPub.Utils.current_actor_from_opts/1` and `local_actor_for/1`, which the fetch here calls:
  # defp signing_actor(options) do
  #   options[:current_actor] ||
  #     Enum.find_value(
  #       [options[:current_user], options[:by_actor], options[:user_id]] ++
  #         List.wrap(options[:user_ids]),
  #       &local_actor_for/1
  #     )
  # end
  #
  # defp local_actor_for(nil), do: nil
  # defp local_actor_for(%Actor{local: true} = actor), do: {:ok, actor}
  # defp local_actor_for(%Actor{}), do: nil
  #
  # defp local_actor_for("http" <> _ = ap_id), do: local_only(Actor.get_cached(ap_id: ap_id))
  #
  # defp local_actor_for(passed) do
  #   case Utils.uid(passed) do
  #     id when is_binary(id) -> local_only(Actor.get_cached(pointer: id))
  #     _ -> nil
  #   end
  # end
  #
  # defp local_only({:ok, %Actor{local: true}} = found), do: found
  # defp local_only(_), do: nil

  # A collection read as a given actor (`current_actor`) is read from its origin, signed as that actor: what we hold of it is what an unsigned or other reader gets, and a collection only some actors may read (a group's members) lists nothing to those. Without an actor, the copy we hold serves.
  # The same actor as signs any fetch (`Utils.current_actor_from_opts/1`): the `current_actor` given, else a local user the caller passed.
  defp fetch_collection_root(ap_id, opts) do
    case Utils.current_actor_from_opts(opts) do
      nil ->
        get_cached_or_fetch_object_json(ap_id, skip_contain_origin_check: true)

      current_actor ->
        fetch_remote_object_from_id(ap_id,
          skip_contain_origin_check: true,
          current_actor: current_actor
        )
    end
  end

  # `max_total:` skips a collection whose root states more items than that, before any page of it is read
  defp check_max_total(%{"totalItems" => total}, max)
       when is_integer(total) and is_integer(max) and total > max,
       do: {:error, {:over_max_total, total}}

  defp check_max_total(_root, _max), do: :ok

  defp handle_collection(page, opts) do
    opts = opts |> Keyword.put(:triggered_by, "handle_collection")

    with entries when is_list(entries) <- objects_from_collection(page, opts) do
      entries
      |> debug("objects_from_collection")
      |> Enum.reject(fn
        # TODO: configurable
        %{"type" => type} when is_in(type, ["Announce", "Like"]) -> true
        _ -> false
      end)
      |> debug("filtered objects_from_collection")

      case opts[:fetch_collection_entries] || opts[:mode] do
        mode when mode in [:entries_async, :async] and entries != [] ->
          debug("process/fetch collection entries")

          # extract object URLs/IDs from entries (unwrapping Create/Update activities)
          objects =
            Enum.map(entries, fn
              %{"type" => type, "object" => object} when is_in(type, ["Create", "Update"]) ->
                object

              other ->
                other
            end)

          # process inline objects directly, enqueue URL strings for async fetch
          {objects, urls} = Enum.split_with(objects, &is_map/1)

          # this will usually use inline objects directly (but process and save them in DB and cache)
          fetch_objects_from_id(objects, opts)

          # fetch objects from URLs asynchronously
          maybe_fetch(urls, Keyword.put(opts, :mode, :async))

          entries

        true when entries != [] ->
          debug("fetch objects as well")

          fetch_objects_from_id(entries, opts)

        _ when entries == [] ->
          debug("no entries to fetch")
          []

        other ->
          debug(other, "do not fetch collection entries")
          entries
      end
      |> Enum.reject(&is_nil/1)
    else
      other ->
        error(other, "no valid collection")
        []
    end
  end

  # A thread's `context` was fetched (`Transformer.fix_context/2`), and it is a collection of the thread's posts, which per FEP-f228 is chronological and holds the top-level post: so its first item is the opener. Fetched, unless we hold it, so that a reply too deep for the `inReplyTo` climb to reach it still comes with its opener. Only the opener: what is in between joins the thread when it arrives
  defp maybe_fetch_context_opener([first | _], opts) do
    if context = opts[:fetch_context_opener] do
      with opener_id when is_binary(opener_id) <- Object.get_ap_id(first),
           _ <- remember_context_opener(context, opener_id),
           {:error, _} <- Object.get_cached(ap_id: opener_id) do
        debug(opener_id, "fetch the opener of the thread")

        maybe_fetch(
          opener_id,
          Keyword.drop(opts, [
            :fetch_context_opener,
            :mode,
            :fetch_collection,
            :fetch_collection_entries
          ])
          |> Keyword.put(:triggered_by, "fetch_context_opener")
        )
      end
    end
  end

  defp maybe_fetch_context_opener(_entries, _opts), do: nil

  # the context is fetched for every object that carries it (`Transformer.fix_context/2`), so whoever handles that object next in the same process, eg. the adapter placing a reply in its thread, can ask which post opens it
  defp remember_context_opener(context, opener_id) when is_binary(context),
    do: Process.put({:context_opener, context}, opener_id)

  defp remember_context_opener(_, _), do: nil

  @doc "The AP id of the post that opens the thread `context` names, as its collection gave it when it was fetched in this process (see `maybe_fetch_context_opener/2`)."
  def context_opener(context) when is_binary(context), do: Process.get({:context_opener, context})
  def context_opener(_), do: nil

  defp fetch_page(page_id, items, opts) do
    # `max_items` is for a caller that needs the whole collection (a group's members), which the configured cap is too low for
    max = opts[:max_items] || Config.get([:activity_pub, :max_collection_objects], 10)

    if Enum.count(items) >= max do
      info(
        max,
        "stop fetching pages, because we have more than the :max_items option or :max_collection_objects setting"
      )

      items
    else
      with {:ok, page} <-
             get_cached_or_maybe_fetch_json(
               page_id,
               opts
               |> page_fetch_mode()
               |> Keyword.put_new(:skip_contain_origin_check, true)
               |> Keyword.put_new(:triggered_by, "fetch_page")
             ) do
        objects = items_in_page(page)

        if Enum.count(objects) > 0 do
          maybe_next_page(
            page,
            items ++ objects,
            opts
            |> Keyword.put(:triggered_by, "fetch_page")
          )
        else
          items
        end
      else
        {:error, :not_found} ->
          items

        nil ->
          items

        {:error, error} ->
          error(error, "Could not fetch page #{page_id}")
      end
    end
  end

  # a collection read here, whose entries are then queued (`mode: :entries_async`), has its pages read here too: `get_cached_or_maybe_fetch_json/2` skips a page for that mode, so a collection that lists its entries on a page it links (as `first`, or as `next`) gave none
  defp page_fetch_mode(opts) do
    case opts[:mode] do
      :entries_async -> Keyword.put(opts, :mode, true)
      _ -> opts
    end
  end

  defp items_in_page(%{"orderedItems" => items})
       when is_list(items),
       do: items

  defp items_in_page(%{"items" => items})
       when is_list(items),
       do: items

  defp items_in_page(other) do
    warn(other, "unrecognised, maybe fetching async")
    []
  end

  # defp objects_from_collection(page, opts)

  # a page that couldn't be fetched/resolved (e.g. a Question's `replies.first` that a peer doesn't
  # serve) yields nil — treat as an empty collection rather than crashing downstream
  defp objects_from_collection(nil, _opts), do: []
  defp objects_from_collection([], _opts), do: []

  defp objects_from_collection(%{"type" => type, "orderedItems" => items} = page, opts)
       when is_list(items) and items != [] and
              is_in(type, ["OrderedCollection", "OrderedCollectionPage"]),
       do:
         maybe_next_page(
           page,
           items,
           opts
           |> Keyword.put_new(:triggered_by, "objects_from_collection")
         )

  defp objects_from_collection(%{"type" => type, "items" => items} = page, opts)
       when is_list(items) and items != [] and is_in(type, ["Collection", "CollectionPage"]),
       do:
         maybe_next_page(
           page,
           items,
           opts
           |> Keyword.put_new(:triggered_by, "objects_from_collection")
         )

  defp objects_from_collection(%{"type" => type, "first" => first}, opts)
       when is_binary(first) and is_in(type, ["Collection", "OrderedCollection"]) do
    fetch_page(
      first,
      [],
      opts
      |> Keyword.put_new(:triggered_by, "objects_from_collection")
    )
  end

  defp objects_from_collection(%{"type" => type, "first" => %{"id" => id}}, opts)
       when is_binary(id) and is_in(type, ["Collection", "OrderedCollection"]) do
    fetch_page(
      id,
      [],
      opts
      |> Keyword.put_new(:triggered_by, "objects_from_collection")
    )
  end

  # the first page inline, with no `id` of its own to fetch it by: Mastodon's thread `context` (`first: {type: "CollectionPage", items: [...]}`)
  defp objects_from_collection(%{"type" => type, "first" => %{} = first}, opts)
       when is_in(type, ["Collection", "OrderedCollection"]) and not is_map_key(first, "id"),
       do:
         objects_from_collection(
           Map.put_new(
             first,
             "type",
             if(type == "Collection", do: "CollectionPage", else: "OrderedCollectionPage")
           ),
           opts
         )

  defp objects_from_collection(%{"type" => type, "next" => next}, opts)
       when is_binary(next) and is_in(type, ["CollectionPage"]) do
    # needed for GtS
    fetch_page(
      next,
      [],
      opts
      |> Keyword.put_new(:triggered_by, "objects_from_collection")
    )
  end

  defp objects_from_collection(page, _opts) do
    warn(page, "could not find objects in collection")
    []
  end

  # defp maybe_next_page(page, items, opts)

  defp maybe_next_page(%{"next" => page_id}, items, opts) when is_binary(page_id) do
    depth = opts[:page_depth] || 0
    #  max pages to fetch
    if allowed_recursion?(depth, opts[:max_pages] || 2) do
      info(depth, "fetch an extra page from collection")

      fetch_page(
        page_id,
        items,
        opts
        |> Keyword.put(:page_depth, depth + 1)
        |> Keyword.put_new(:triggered_by, "maybe_next_page")
      )
    else
      items
    end
  end

  defp maybe_next_page(_, items, _), do: items

  @doc """
  Returns `true` if the distance to target object does not exceed max configured value.
  Serves to prevent fetching of very long threads, especially useful on smaller instances.
  Addresses memory leaks on recursive replies fetching.
  Applies to fetching of both ancestor (reply-to) and child (reply) objects.
  """
  def allowed_recursion?(distance, max_recursion \\ nil) do
    max_distance = max_recursion || max_recursion()

    debug(distance, "distance")
    debug(max_distance, "max_distance")

    if is_number(distance) and is_number(max_distance) and max_distance >= 0 do
      # Default depth is 0 (an object has zero distance from itself in its thread)
      distance <= max_distance
    else
      true
    end
  end

  defp max_recursion, do: Config.get([:instance, :federation_incoming_max_recursion]) || 10
end
