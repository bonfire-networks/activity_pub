defmodule ActivityPub do
  @moduledoc """
  #{"./README.md" |> File.stream!() |> Enum.drop(1) |> Enum.join()}

  This module is the entrypoint to the ActivityPub API for processing incoming and outgoing federated objects (normalising, saving the the Object storage, passing them to the adapter, and queueing outgoing activities to be pushed out).

  In general, the functions in this module take object-like map.
  That includes a struct as the input for actor parameters.  Use the functions in the `ActivityPub.Actor` module (`ActivityPub.Actor.get_cached/1` for example) to retrieve those.
  """
  use Arrows
  import Untangle
  import ActivityPub.Config

  alias ActivityPub.Utils
  alias ActivityPub.Config
  alias ActivityPub.Actor
  alias ActivityPub.Federator.Adapter
  alias ActivityPub.Federator.Transformer
  # alias ActivityPub.Utils
  alias ActivityPub.Object
  alias ActivityPub.GenericCollectionStore
  # alias ActivityPub.MRF

  @doc """
  Generates and federates a Create activity via the data passed through `params`.
  """
  @spec create(%{
          :to => [any()],
          :actor => Actor.t(),
          :context => binary(),
          :object => map(),
          optional(atom()) => any()
        }) ::
          {:ok, Object.t()} | {:error, any()}
  def create(%{to: _, actor: _actor, object: _} = params, opts \\ []) do
    with nil <- Object.normalize(params[:additional]["id"], false),
         create_data <-
           (incoming_create_data(params, opts) || make_create_data(params))
           |> debug("create_data"),
         {:ok, activity} <- do_create(params, create_data, opts) do
      {:ok, activity}
    end
  end

  @doc "Create an Object that is also an Activity (i.e. do not wrap in a Create activity) "
  def create_intransitive(%{to: _, actor: _actor, object: _} = params, opts \\ []) do
    with nil <- Object.normalize(params[:additional]["id"], false),
         create_data <- make_intransitive_data(params) |> debug("made_intransitive_data"),
         {:ok, activity} <- do_create(params, create_data, opts) do
      {:ok, activity}
    end
  end

  defp do_create(%{to: _, actor: actor, object: _} = params, create_data, opts) do
    with {:ok, activity} <-
           Object.insert(
             create_data,
             Map.get(params, :local, true),
             Map.get(params, :pointer),
             opts
           ),
         # Skip federation for C2S activities - the adapter's outgoing path will handle it. `skip_delivery` stores the activity and its object without sending it to anyone, eg. to hold the object of something that is to be sent inside another activity
         :ok <-
           if(opts[:from_c2s] || opts[:skip_delivery],
             do: :ok,
             else: maybe_federate(actor, activity)
           ),
         {:ok, adapter_object} <- Adapter.maybe_handle_activity(activity, opts),
         activity <- Map.put(activity, :pointer, adapter_object) do
      # Clear cache for the object we're replying to so its replies collection gets regenerated
      Transformer.maybe_invalidate_reply_to_cache(create_data["object"])

      {:ok, activity}
    else
      # TODO: can never match: `Object.insert/4` turns a bare object into `{:ok, object}` itself, the other steps above only return `:ok`, `{:ok, _}` or an error tuple, so nothing reaches here as an object
      # {:ok, %Object{} = object} ->
      #   {:ok, object}
      #
      # %Object{} = object ->
      #   {:ok, object}

      # the tag stays as it is (`error/1` would turn it into text), so the worker can cancel the job
      {:error, :already_exists} = already_exists ->
        already_exists

      # the adapter refused it for good (eg. a reply its boundaries don't allow): the worker cancels the job with the reason
      {:cancel, _} = cancel ->
        cancel

      {:error, error} when is_binary(error) ->
        error(error)

      :ignore ->
        :ignore

      # a filter (eg. an MRF policy or the host's blocks) refused it, and it will say the same on a retry: the worker cancels the job, and Federation Status writes the code out with the reason (the code stays a tag, as above)
      {:reject, reason} ->
        {:cancel, {:rejected, reason}}

      other ->
        error(other, "Error with the Create Activity")
    end
  end

  @doc """
  Generates and federates a Follow activity.

  Note: the follow should be reflected as a Follow on the host database side only after receiving an `Accept` activity in response (though you could register it as a Request if your app has that concept)
  """
  # @spec follow(
  #       follower :: Actor.t(),
  #       follower :: Actor.t(),
  #       activity_id :: binary() | nil,
  #       local :: boolean()
  #     ) :: {:ok, Object.t()} | {:error, any()}
  def follow(%{actor: follower, object: followed} = params, opts \\ []) do
    # somebody else's with the state we track, and the id of who it follows rather than an actor they embedded
    with data <-
           incoming_activity(opts, %{
             "object" => Object.get_ap_id(followed),
             "state" => "pending"
           }) ||
             make_follow_data(follower, followed, Map.get(params, :activity_id)),
         {:ok, activity} <-
           Object.insert(data, Map.get(params, :local, true), Map.get(params, :pointer), opts),
         # `resend_pending_follow: false` for a Follow that is itself a re-send (see `ActivityPub.Federator.PendingFollows`)
         :ok <- maybe_federate(follower, activity, Keyword.take(opts, [:resend_pending_follow])),
         {:ok, adapter_object} <- Adapter.maybe_handle_activity(activity, opts),
         {:ok, activity} <- Object.get_cached(ap_id: activity),
         activity <- Map.put(activity, :pointer, adapter_object) do
      {:ok, activity}
    end
  end

  @doc """
  Generates and federates an Unfollow activity.

  Limitations: the `Follow` is looked up by the `actor` and `object` given, so an `Undo` only ever takes back a follow of that actor (callers pass the verified actor of the `Undo`, never the one named inside it). When the `Follow` row is not held, an incoming `Undo` (given as `incoming_activity` in `opts`) is still stored and handed to the adapter, since `ActivityPub.Pruner` deletes remote `Follow` rows while the host keeps the follow itself; a local unfollow of a follow with no row is not done (our own rows are never pruned) and returns the basic `Follow` data, as before.
  """
  # @spec unfollow(
  #       follower :: Actor.t(),
  #       follower :: Actor.t(),
  #       activity_id :: binary() | nil,
  #       local :: boolean()
  #     ) :: {:ok, Object.t()} | {:error, any()}
  def unfollow(%{actor: actor, object: object} = params, opts \\ []) do
    incoming? = incoming_activity(opts) != nil

    with follow_activity when is_struct(follow_activity, Object) or incoming? <-
           Object.fetch_latest_activity(actor, object, "Follow") |> debug("latest") ||
             basic_follow_data(actor, object),
         unfollow_data <-
           incoming_activity(opts) ||
             make_unfollow_data(
               actor,
               object,
               follow_activity,
               Map.get(params, :activity_id)
             ),
         {:ok, activity} <-
           Object.insert(
             unfollow_data,
             Map.get(params, :local, true),
             Map.get(params, :pointer),
             opts
           )
           |> debug("insert"),
         # so a check waiting to re-send the Follow stops (see `ActivityPub.Federator.PendingFollows`)
         _ <- maybe_mark_undone(follow_activity),
         :ok <- maybe_federate(actor, activity) |> debug("adapt"),
         {:ok, adapter_object} <-
           Adapter.maybe_handle_activity(activity, opts) |> debug("incoming"),
         activity <- Map.put(activity, :pointer, adapter_object) do
      {:ok, activity}
    end
  end

  @doc """
  Generates and federates a `Join` of a group.

  Like `follow/2`, the membership should be reflected on the host side only once the group answers with an `Accept`, unless the group declares that it admits anyone.
  """
  def join(%{actor: actor, object: group} = params, opts \\ []) do
    publish_membership("Join", actor, group, params, opts)
  end

  @doc """
  Generates and federates a `Leave` of a group.
  """
  def leave(%{actor: actor, object: group} = params, opts \\ []) do
    publish_membership("Leave", actor, group, params, opts)
  end

  defp publish_membership(
         type,
         %{data: %{"id" => actor_id}} = actor,
         %{data: %{"id" => group_id}},
         params,
         opts
       ) do
    # addressed to the group alone unless the caller says otherwise: a group hosted here tells its other members too (`to` its members collection, `cc` and `bcc` as it sees fit)
    data =
      %{
        "type" => type,
        "actor" => actor_id,
        "to" => params[:to] || [group_id],
        "object" => group_id
      }
      |> Utils.maybe_put("cc", params[:cc])
      |> Utils.maybe_put("bcc", params[:bcc])
      |> Utils.maybe_put("id", Map.get(params, :activity_id))

    with {:ok, activity} <-
           Object.insert(data, Map.get(params, :local, true), Map.get(params, :pointer), opts),
         :ok <- maybe_federate(actor, activity),
         {:ok, adapter_object} <- Adapter.maybe_handle_activity(activity, opts) do
      {:ok, Map.put(activity, :pointer, adapter_object)}
    end
  end

  # The id of an activity built here when none was given: ours is minted on our host as always; one standing for an actor elsewhere (`local: false`, eg. their answer replayed without the activity they sent) is derived from that actor, as `Transformer.handle_incoming/2` does for one that arrives with no id, so it is never on our host.
  defp built_activity_id(params, actor_id, document) do
    if Map.get(params, :local, true) != false or not is_binary(actor_id),
      do: Object.object_url(Map.get(params, :pointer)),
      else: Utils.derived_id(actor_id, document)
  end

  @doc """
  Generates and federates an Accept activity via the data passed through `params`.
  """
  @spec accept(%{
          :to => [any()],
          :actor => Actor.t(),
          :object => map() | binary(),
          optional(atom()) => any()
        }) ::
          {:ok, Object.t()} | {:error, any()}
  def accept(params, opts \\ []) do
    with {:ok, accept_activity, adapter_object, _accepted_activity} <-
           accept_activity(params, opts) do
      {:ok, Map.put(accept_activity, :pointer, adapter_object)}
    end
  end

  defp accepted_object(%{"actor" => _, "object" => _} = activity_data), do: activity_data
  defp accepted_object(%{"id" => id}), do: id

  # defp accept_activity(params, opts)

  defp accept_activity(
         %{
           to: to,
           actor: actor,
           object: %Object{data: %{"type" => type} = activity_data} = activity_to_accept
         } = params,
         opts
       ) do
    with actor_id <- actor.data["id"],
         {:ok, accepted_activity} <- Object.update_state(activity_to_accept, type, "accept"),
         # somebody else's as they sent it, its `object` our accepted activity: Bonfire reads that activity's `actor` to know whose blocks and allowlists apply (`object_implied_actor_ids/1`), which an `object` sent as an id would not give. What is no activity (an `Event` answered for) is sent as its id
         accepted <- accepted_object(accepted_activity.data),
         data <-
           incoming_activity(opts, %{"object" => accepted}, %{"to" => to}) ||
             %{
               "to" => to,
               "type" => "Accept",
               "actor" => actor_id,
               "object" => accepted
             }
             |> Utils.maybe_put("bcc", params[:bcc])
             |> then(
               &Map.put(
                 &1,
                 "id",
                 params[:activity_id] || built_activity_id(params, actor_id, &1)
               )
             ),
         # Check if this is a QuoteRequest and create QuoteAuthorization
         data <-
           if(type == "QuoteRequest",
             do:
               case params[:result] ||
                      (params[:local] && quote_authorization(actor, activity_data)) do
                 id when is_binary(id) ->
                   Map.put(data, "result", id)
                   |> debug("added provided quote auth from params or local")

                 {:ok, %{data: %{"id" => id}}} ->
                   Map.put(data, "result", id)
                   |> debug("added found or created quote auth from params or local")

                 e ->
                   err(e, "Error finding or creating QuoteAuthorization")
                   nil
               end
           ) || data,
         {:ok, accept_activity} <-
           Object.insert(data, Map.get(params, :local, true), Map.get(params, :pointer), opts),
         :ok <- maybe_federate(actor, accept_activity),
         {:ok, adapter_object} <- Adapter.maybe_handle_activity(accept_activity, opts) do
      {:ok, accept_activity, adapter_object, accepted_activity}
    end
  end

  defp accept_activity(%{object: activity_to_accept} = params, opts) do
    with %Object{} = activity_to_accept <-
           Object.get_cached!(ap_id: activity_to_accept) do
      accept_activity(Map.put(params, :object, activity_to_accept), opts)
    end
  end

  @doc """
  Generates and federates a Reject activity via the data passed through `params`.
  """
  @spec reject(%{to: [any()], actor: Actor.t(), object: binary()}) ::
          {:ok, Object.t()} | {:error, any()}
  def reject(%{to: to, actor: actor, object: object} = params, opts \\ []) do
    with data <-
           incoming_activity(opts, %{"object" => object}, %{"to" => to}) ||
             %{
               "to" => to,
               "type" => "Reject",
               "actor" => actor.data["id"],
               "object" => object
             }
             |> then(
               &Map.put(
                 &1,
                 "id",
                 params[:activity_id] || built_activity_id(params, actor.data["id"], &1)
               )
             ),
         %Object{data: %{"type" => type}} = activity_to_reject <-
           Object.get_cached!(ap_id: object) |> debug("activity_to_reject"),
         {:ok, activity} <-
           Object.insert(data, Map.get(params, :local, true), Map.get(params, :pointer), opts)
           |> debug("inserted rejection on repo #{Utils.repo()}"),
         :ok <- maybe_federate(actor, activity) |> debug("federated"),
         {:ok, adapter_object} <-
           Adapter.maybe_handle_activity(activity, opts) |> debug("handled"),
         {:ok, _rejected_activity} <-
           Object.update_state(activity_to_reject, type, "reject") |> debug("rejected_activity"),
         #  {:ok, activity} <- Object.get_cached(ap_id: activity),
         activity <- Map.put(activity, :pointer, adapter_object) do
      {:ok, activity}
    end
  end

  @doc """
  Generates and federates a `TentativeAccept`, a provisional "yes" ("interested", "maybe") to what `object` is: an `Event` to answer for, or the id of the `Invite` being answered (as Hubzilla and Friendica have it).

  Unlike `accept/2`, it records no state on the object answered: that may be a remote one we hold no activity for. `object` may be an `ActivityPub.Object`, a map with an `"id"`, or an id; only its id is sent. `to` is who it is addressed to (eg. the organiser alone), with `cc` and `bcc` optional.
  """
  @spec tentative_accept(%{
          :to => [any()],
          :actor => Actor.t(),
          :object => Object.t() | map() | binary(),
          optional(atom()) => any()
        }) ::
          {:ok, Object.t()} | {:error, any()}
  def tentative_accept(%{to: to, actor: actor, object: object} = params, opts \\ []) do
    with data <-
           incoming_activity(opts, %{"object" => extract_object_id(object)}, %{"to" => to}) ||
             %{
               "to" => to,
               "type" => "TentativeAccept",
               "actor" => actor.data["id"],
               "object" => extract_object_id(object)
             }
             |> Utils.maybe_put("cc", params[:cc])
             |> Utils.maybe_put("bcc", params[:bcc])
             |> then(
               &Map.put(
                 &1,
                 "id",
                 params[:activity_id] || built_activity_id(params, actor.data["id"], &1)
               )
             ),
         {:ok, activity} <-
           Object.insert(data, Map.get(params, :local, true), Map.get(params, :pointer), opts),
         :ok <- maybe_federate(actor, activity),
         {:ok, adapter_object} <- Adapter.maybe_handle_activity(activity, opts) do
      {:ok, Map.put(activity, :pointer, adapter_object)}
    end
  end

  @doc """
  Generates and federates an `Invite` from `actor` to the actors in `to`, for `object` (eg. an `Event`).

  `object` may be an `ActivityPub.Object`, a map with an `"id"`, or an id. It is stored by its id, and goes out as the object we hold (so an `Event` is inside the `Invite`, for an invitee whose server has not seen it yet). `cc`, `bcc` and `target` are optional: Mobilizon reads who is invited to a group from `target`.
  """
  @spec invite(%{
          :to => [any()],
          :actor => Actor.t(),
          :object => Object.t() | map() | binary(),
          optional(atom()) => any()
        }) ::
          {:ok, Object.t()} | {:error, any()}
  def invite(%{to: to, actor: actor, object: object} = params, opts \\ []) do
    invited = extract_object_id(object)

    with data <-
           incoming_activity(opts, %{"object" => invited}, %{"to" => to}) ||
             %{
               "to" => to,
               "type" => "Invite",
               "actor" => actor.data["id"],
               "object" => invited
             }
             |> Utils.maybe_put("target", params[:target])
             |> Utils.maybe_put("cc", params[:cc])
             |> Utils.maybe_put("bcc", params[:bcc])
             |> then(
               &Map.put(
                 &1,
                 "id",
                 params[:activity_id] || built_activity_id(params, actor.data["id"], &1)
               )
             ),
         {:ok, activity} <-
           Object.insert(data, Map.get(params, :local, true), Map.get(params, :pointer), opts),
         :ok <- maybe_federate(actor, activity),
         {:ok, adapter_object} <- Adapter.maybe_handle_activity(activity, opts) do
      {:ok, Map.put(activity, :pointer, adapter_object)}
    end
  end

  @doc """
  Generates and federates an `Undo` of an activity its `actor` sent earlier (a `Join`, `TentativeAccept`, `Accept`, `Reject`...), via the data passed through `params`.

  `object` is the activity undone, as an `ActivityPub.Object`, a map of its data, or its id (embedded when we hold it, else sent as the id). Unless `to` is given, the `Undo` goes to whoever the undone activity went to, with `cc` and `bcc` optional.
  """
  @spec undo(%{
          :actor => Actor.t(),
          :object => Object.t() | map() | binary(),
          optional(atom()) => any()
        }) ::
          {:ok, Object.t()} | {:error, any()}
  def undo(%{actor: actor, object: object} = params, opts \\ []) do
    undone = undone_activity(object)
    undone_data = if is_map(undone), do: undone, else: %{}

    with data <-
           incoming_activity(opts, %{"object" => undone}, %{
             "to" => params[:to] || undone_data["to"] || []
           }) ||
             %{
               "to" => params[:to] || undone_data["to"] || [],
               "type" => "Undo",
               "actor" => actor.data["id"],
               "object" => undone
             }
             |> Utils.maybe_put("cc", params[:cc])
             |> Utils.maybe_put("bcc", params[:bcc])
             |> then(
               &Map.put(
                 &1,
                 "id",
                 params[:activity_id] || built_activity_id(params, actor.data["id"], &1)
               )
             ),
         {:ok, activity} <-
           Object.insert(data, Map.get(params, :local, true), Map.get(params, :pointer), opts),
         :ok <- maybe_federate(actor, activity),
         {:ok, adapter_object} <- Adapter.maybe_handle_activity(activity, opts) do
      {:ok, Map.put(activity, :pointer, adapter_object)}
    end
  end

  defp undone_activity(%Object{data: data}), do: data
  defp undone_activity(%{"id" => _} = data), do: data

  defp undone_activity(id) when is_binary(id) do
    case Object.get_cached(ap_id: id) do
      {:ok, %Object{data: data}} -> data
      _ -> id
    end
  end

  @doc """
  Record a Like
  """
  # @spec like(
  #       Actor.t(),
  #       Object.t(),
  #       activity_id :: binary() | nil,
  #       local :: boolean()
  #     ) ::
  #       {:ok, activity :: Object.t(), object :: Object.t()} | {:error, any()}
  def like(
        %{
          actor: %{data: %{"id" => ap_id}} = actor,
          object: %Object{data: %{"id" => object_id}} = object
        } = params,
        opts \\ []
      ) do
    with nil <- existing_like(ap_id, object_id, opts),
         :ok <- not_undone(opts, ap_id),
         # the id of what it is about, not an object the liker embedded
         like_data <-
           incoming_activity(opts, %{"object" => object_id}) ||
             make_like_data(actor, object, Map.get(params, :activity_id)),
         {:ok, activity} <-
           Object.insert(
             like_data,
             Map.get(params, :local, true),
             Map.get(params, :pointer),
             opts
           ),
         :ok <- maybe_federate(actor, activity),
         {:ok, adapter_object} <- Adapter.maybe_handle_activity(activity, opts),
         activity <- Map.put(activity, :pointer, adapter_object) do
      {:ok, activity}
    else
      {:ok, %Object{} = object} -> {:ok, object}
      %Object{} = object -> {:ok, object}
      # the tag stays as it is (`error/1` would turn it into text), so the worker can cancel the job
      {:error, :already_exists} = already_exists -> already_exists
      error -> error(error)
    end
  end

  # one that an earlier attempt at this delivery stored, but the adapter failed to handle, goes to the adapter again
  defp existing_like(actor_id, object_id, opts) do
    existing = Object.get_existing_like(actor_id, object_id)
    if Object.retry_of?(existing, opts[:incoming_activity], opts), do: nil, else: existing
  end

  @doc """
  Generates and federates an Undo of a Like.

  Limitations: the `Like` is looked up by the `actor` given, so an `Undo` only ever takes back a like of that actor (callers pass the verified actor of the `Undo`, never the one named inside it). When no `Like` row is held, an incoming `Undo` (given as `incoming_activity` in `opts`) is still stored and handed to the adapter, since `ActivityPub.Pruner` deletes remote `Like` rows while the host keeps the like itself; a local unlike with no `Like` row is refused, as our own rows are never pruned.
  """
  # @spec unlike(
  #         Actor.t(),
  #         Object.t(),
  #         activity_id :: binary() | nil,
  #         local :: boolean()
  #       ) ::
  #         {:ok, unlike_activity :: Object.t(), like_activity :: Object.t(), object :: Object.t()}
  #         | {:error, any()}
  def unlike(
        %{
          actor: %{data: %{"id" => ap_id}} = actor,
          object: %Object{data: %{"id" => object_id}} = _object
        } = params,
        opts \\ []
      ) do
    incoming? = incoming_activity(opts) != nil

    with like_activity when is_struct(like_activity, Object) or incoming? <-
           Object.get_existing_like(ap_id, object_id) |> info(),
         unlike_data <-
           incoming_activity(opts) ||
             make_unlike_data(actor, like_activity, Map.get(params, :activity_id)),
         {:ok, activity} <-
           Object.insert(
             unlike_data,
             Map.get(params, :local, true),
             Map.get(params, :pointer),
             opts
           ),
         # every Like of the pair, not only the latest: a race of incoming workers can store more than one, and one left behind would keep the like. One at a time, so each one's cache entry is cleared too
         #  {:ok, _activity} <- Object.hard_delete(like_activity),
         :ok <- hard_delete_all(Object.get_existing_likes(ap_id, object_id)),
         :ok <- maybe_federate(actor, activity),
         {:ok, adapter_object} <- Adapter.maybe_handle_activity(activity, opts),
         activity <- Map.put(activity, :pointer, adapter_object) do
      {:ok, activity}
    else
      {:error, :already_exists} = already_exists -> already_exists
      # only for a local one: an incoming Undo is stored whatever it undoes
      nil -> {:error, :nothing_to_undo}
      error -> error(error)
    end
  end

  defp hard_delete_all(objects) do
    Enum.reduce_while(objects, :ok, fn object, :ok ->
      case Object.hard_delete(object) do
        {:ok, _} -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  # @spec announce(
  #         Actor.t(),
  #         Object.t(),
  #         activity_id :: binary() | nil,
  #         local :: boolean(),
  #         public :: boolean(),
  #         summary :: binary() | nil
  #       ) ::
  #         {:ok, activity :: Object.t(), object :: Object.t()} | {:error, any()}
  def announce(
        %{
          actor: %{data: %{"id" => ap_id}} = actor,
          object: %Object{data: %{"id" => _}} = object
        } = params,
        opts \\ []
      ) do
    # `skip_public_check` is for a caller that judged publicness itself: a group relaying a like (an upvote), which is addressed to the author and the group rather than Public, about a post that is public
    with :ok <-
           if(opts[:skip_public_check] == true or Utils.public?(object.data),
             do: :ok,
             # a refusal that retrying would not change
             else: {:error, :not_public}
           ),
         :ok <- not_undone(opts, ap_id),
         # the id of what is boosted, not an object the booster embedded
         announce_data <-
           incoming_activity(opts, %{"object" => object.data["id"]}) ||
             build_announce_data(params, actor, object),
         {:ok, activity} <-
           Object.insert(
             announce_data,
             Map.get(params, :local, true),
             Map.get(params, :pointer),
             opts
           ),
         # `skip_delivery` stores the announce, so it's listed in the actor's outbox, without sending it to anyone, eg. for posts brought in by an account import, which their followers already saw
         :ok <-
           if(opts[:skip_delivery],
             do: :ok,
             else:
               maybe_federate(actor, activity,
                 data_received:
                   relayable_received_document(
                     object,
                     # given, or on the activity as the adapter was handed it
                     opts[:data_received] || Object.received_document(object)
                   )
               )
           ),
         {:ok, adapter_object} <- Adapter.maybe_handle_activity(activity, opts),
         activity <- Map.put(activity, :pointer, adapter_object) do
      {:ok, activity}
    else
      {:ok, %Object{} = object} -> {:ok, object}
      %Object{} = object -> {:ok, object}
      {:error, :already_exists} = already_exists -> already_exists
      {:error, :not_public} = not_public -> not_public
      error -> error(error)
    end
  end

  # Somebody else's activity as it reached us (`data_received:`), to send as the object of our Announce of it so their proof or signature still verifies for our followers: only when it is that activity, and its proof or signature holds. Passed on as it is, `bto`/`bcc` included if the author's server left them in: taking them out is the emitting instance's job (ActivityPub 6.11), and doing it here would break the proof, which a follower refuses where an absent one is not.
  defp relayable_received_document(
         %Object{data: %{"id" => id}} = announced,
         %{"id" => id} = received
       ) do
    # a broken proof is refused by followers where an absent one is not, so one that does not hold is not passed on
    if match?({:ok, _}, ActivityPub.Safety.vouched_by_signature(announced, received)),
      do: received
  end

  defp relayable_received_document(_announced, _received), do: nil

  # @spec unannounce(
  #         Actor.t(),
  #         Object.t(),
  #         activity_id :: binary() | nil,
  #         local :: boolean
  #       ) ::
  #         {:ok, unannounce_activity :: Object.t(), object :: Object.t()}
  #         | {:error, any()}
  @doc """
  Generates and federates an Undo of an Announce.

  Limitations: the `Announce` is looked up by the `actor` given, so an `Undo` only ever takes back a boost of that actor (callers pass the verified actor of the `Undo`, never the one named inside it); only the latest of a repeated boost is deleted. When no `Announce` row is held, an incoming `Undo` (given as `incoming_activity` in `opts`) is still stored and handed to the adapter, since `ActivityPub.Pruner` deletes remote `Announce` rows while the host keeps the boost itself; a local unannounce with no `Announce` row is refused, as our own rows are never pruned.
  """
  def unannounce(
        %{
          actor: %{data: %{"id" => ap_id}} = actor,
          object: %Object{data: %{"id" => _}} = object
        } = params,
        opts \\ []
      ) do
    incoming? = incoming_activity(opts) != nil

    with announce_activity when is_struct(announce_activity, Object) or incoming? <-
           Object.get_existing_announce(ap_id, object),
         unannounce_data <-
           incoming_activity(opts) ||
             make_unannounce_data(actor, announce_activity, Map.get(params, :activity_id)),
         {:ok, activity} <-
           Object.insert(
             unannounce_data,
             Map.get(params, :local, true),
             Map.get(params, :pointer),
             opts
           ),
         :ok <- maybe_federate(actor, activity),
         :ok <- hard_delete_all(List.wrap(announce_activity)),
         {:ok, adapter_object} <- Adapter.maybe_handle_activity(activity, opts),
         activity <- Map.put(activity, :pointer, adapter_object) do
      {:ok, activity}
    else
      nil -> {:error, :nothing_to_undo}
      other -> other
    end
  end

  # @spec update(%{
  #         :to => [any()],
  #         :cc => [any()],
  #         :actor => Actor.t(),
  #         :object => map(),
  #         optional(atom()) => any()
  #       }) ::
  #         {:ok, Object.t()} | {:error, any()}
  def update(%{to: to, actor: actor, object: object} = params, opts \\ []) do
    case received_already(opts, "Update") do
      %Object{} = existing ->
        debug(existing.data["id"], "this Update was already received")
        {:ok, existing}

      nil ->
        do_update(params, to, actor, object, opts)
    end
  end

  defp do_update(params, to, actor, object, opts) do
    object =
      object
      |> Map.put_new_lazy("id", fn ->
        Map.get(params, :pointer) |> Object.object_url()
      end)
      # dated now only when it is our own edit: one we received keeps only the dates its sender gave
      |> then(fn object ->
        if opts[:incoming_activity],
          do: object,
          else: Map.put_new_lazy(object, "updated", &Utils.make_date/0)
      end)
      # keep the original creation date instead of letting Object.insert stamp "now"
      |> Map.put_new_lazy("published", fn ->
        params[:published] || Utils.make_date()
      end)

    with activity_data <-
           incoming_activity(opts, %{"object" => object}) ||
             Map.merge(
               %{
                 "to" => to,
                 "type" => "Update",
                 "actor" => Map.get(actor, :data, actor)["id"],
                 "object" => object
               },
               params[:additional] || %{}
             )
             |> then(
               &Map.put_new(
                 &1,
                 "id",
                 params[:id] || params[:activity_id] ||
                   if(Map.get(params, :local, true) != false,
                     do: Utils.generate_object_id(),
                     else: built_activity_id(params, &1["actor"], &1)
                   )
               )
             ),
         {:ok, activity} <-
           Object.insert(
             activity_data,
             Map.get(params, :local, true),
             Map.get(params, :pointer),
             opts
             |> Keyword.put(:upsert, :update)
           ),
         :ok <- maybe_federate(actor, activity),
         {:ok, adapter_object} <- Adapter.maybe_handle_activity(activity, opts),
         activity <- Map.put(activity, :pointer, adapter_object) do
      {:ok, activity}
    end
  end

  # @spec block(
  #         blocker :: Actor.t(),
  #         blocked :: Actor.t(),
  #         activity_id :: binary() | nil,
  #         local :: boolean
  #       ) :: {:ok, Object.t()} | {:error, any()}
  # Makes and federates the Block, and severs no follows: which follow a block ends, if any, is the adapter's policy and it differs by direction. Bonfire ghosts by severing THEIR follow of me and silences by severing MINE of them, and offers both as an opt-in, none of which this can know. `handle_remote_block/4` does it explicitly for the one case where the decision is ours to make.
  def block(%{actor: blocker, object: blocked} = params, opts \\ []) do
    # somebody else's with the id of who it blocks, rather than an actor they embedded
    with block_data <-
           incoming_activity(opts, %{"object" => blocked.data["id"]}, %{
             "to" => params[:to] || [blocked.data["id"]]
           }) ||
             make_block_data(blocker, blocked, params),
         {:ok, activity} <-
           Object.insert(
             block_data,
             Map.get(params, :local, true),
             Map.get(params, :pointer),
             opts
           ),
         :ok <- maybe_federate(blocker, activity),
         {:ok, adapter_object} <- Adapter.maybe_handle_activity(activity, opts),
         activity <- Map.put(activity, :pointer, adapter_object) do
      {:ok, activity}
    else
      # TODO: can never match: `Object.insert/4` turns a bare object into `{:ok, object}` itself, the other steps above only return `:ok`, `{:ok, _}` or an error tuple, so nothing reaches here as an object
      # {:ok, %Object{} = object} -> {:ok, object}
      # %Object{} = object -> {:ok, object}
      {:error, :already_exists} = already_exists -> already_exists
      error -> error(error)
    end
  end

  # @spec unblock(
  #         blocker :: Actor.t(),
  #         blocked :: Actor.t(),
  #         activity_id :: binary() | nil,
  #         local :: boolean
  #       ) :: {:ok, Object.t()} | {:error, any()}
  def unblock(%{actor: blocker, object: blocked} = params, opts \\ []) do
    # only a block we hold can be undone: an `Undo` of nothing is not stored. With a `target` given, it is the `Block` made on its behalf, which may be another actor's; without, the blocker's own
    with %Object{} = block_activity <- held_block(blocker, blocked, Map.get(params, :target)),
         unblock_data <-
           incoming_activity(opts) ||
             make_unblock_data(
               blocker,
               blocked,
               block_activity,
               Map.get(params, :activity_id)
             ),
         {:ok, activity} <-
           Object.insert(
             unblock_data,
             Map.get(params, :local, true),
             Map.get(params, :pointer),
             opts
           ),
         :ok <- maybe_federate(blocker, activity),
         {:ok, adapter_object} <- Adapter.maybe_handle_activity(activity, opts),
         activity <- Map.put(activity, :pointer, adapter_object) do
      {:ok, activity}
    else
      nil -> {:error, :nothing_to_undo}
      other -> other
    end
  end

  defp held_block(blocker, blocked, nil), do: Object.fetch_latest_block(blocker, blocked)

  defp held_block(_blocker, blocked, target),
    do: Object.fetch_latest_block_on_behalf_of(blocked, target)

  @doc """
  Generates and federates an `Add` activity adding `object` to the collection `target`.

  When `target` resolves to a collection this lib owns (per the minted
  `{owner}/collections/{type}` convention, see `ActivityPub.GenericCollectionStore`), the membership is recorded in the fallback store. Otherwise the side-effect is left to the host via `Adapter.maybe_handle_activity/2` (e.g. a future Pins extension).
  """
  def add(%{actor: actor, object: object, target: _target} = params, opts \\ []) do
    apply_collection_activity("Add", :add, params, actor, object, opts)
  end

  @doc """
  Generates and federates a `Remove` activity removing `object` from the collection `target`.
  See `add/2`.
  """
  def remove(params, opts \\ [])

  # A `Remove` naming where it removes from as its `origin`, with no collection (`target`): Mobilizon's removal of a member, whose `object` is the Member URL (the id of the `Join` that made them) and `origin` the group. Addressed as the caller says (`to`, `cc`, `bcc`).
  def remove(%{actor: actor, object: object, origin: origin} = params, opts)
      when not is_map_key(params, :target) do
    data =
      %{
        "type" => "Remove",
        "actor" => Utils.ap_id(actor),
        "object" => Utils.ap_id(object),
        "origin" => Utils.ap_id(origin),
        "to" => params[:to] || []
      }
      |> Utils.maybe_put("cc", params[:cc])
      |> Utils.maybe_put("bcc", params[:bcc])
      |> Utils.maybe_put("id", Map.get(params, :activity_id))

    with {:ok, activity} <-
           Object.insert(data, Map.get(params, :local, true), Map.get(params, :pointer), opts),
         :ok <- maybe_federate(actor, activity),
         {:ok, adapter_object} <- Adapter.maybe_handle_activity(activity, opts) do
      {:ok, Map.put(activity, :pointer, adapter_object)}
    end
  end

  def remove(%{actor: actor, object: object, target: _target} = params, opts) do
    apply_collection_activity("Remove", :remove, params, actor, object, opts)
  end

  defp apply_collection_activity(type, op, %{target: target} = params, actor, object, opts) do
    owner = other_collection_owner(actor, target)

    # as its author sent it (a client of ours, C2S: only an owner may change a collection the lib holds, see `Transformer.validate_collection_authority/2`), with `object` and `target` as ids
    with data <-
           incoming_activity(
             opts,
             %{"object" => Utils.ap_id(object), "target" => Utils.ap_id(target)},
             addressing_unless_sent(opts, actor, object, owner)
           ) ||
             make_add_remove_data(
               type,
               actor,
               object,
               target,
               owner,
               Map.get(params, :activity_id)
             ),
         {:ok, activity} <-
           Object.insert(data, Map.get(params, :local, true), Map.get(params, :pointer), opts),
         # C2S activities are federated by the adapter's outgoing path (as in `do_create/3`)
         :ok <- if(opts[:from_c2s], do: :ok, else: maybe_federate(actor, activity, opts)),
         {:ok, adapter_object} <- Adapter.maybe_handle_activity(activity, opts),
         activity <- Map.put(activity, :pointer, adapter_object),
         _ <- apply_to_collection_store(op, target, object, opts),
         _ <- maybe_owner_announces(owner, activity, params, opts) do
      {:ok, activity}
    end
  end

  # The owner of `target` when it is someone other than the actor, e.g. a group whose moderators collection a moderator changes. Nil for an actor's own collection, such as their `featured`.
  defp other_collection_owner(actor, target) do
    with owner_ap_id when is_binary(owner_ap_id) <- collection_owner_ap_id(target),
         false <- owner_ap_id == Utils.ap_id(actor),
         {:ok, owner} <- Actor.get_cached(ap_id: owner_ap_id) do
      owner
    else
      _ -> nil
    end
  end

  defp make_add_remove_data(type, actor, object, target, owner, activity_id) do
    %{
      "type" => type,
      "actor" => Utils.ap_id(actor),
      "object" => Utils.ap_id(object),
      "target" => Utils.ap_id(target)
    }
    |> Map.merge(add_remove_addressing(actor, object, owner))
    |> then(&if activity_id, do: Map.put(&1, "id", activity_id), else: &1)
  end

  # the addressing to fill in for a received `Add`/`Remove` that names none; worked out only then, as it looks actors up
  defp addressing_unless_sent(opts, actor, object, owner) do
    case opts[:incoming_activity] do
      %{"to" => _} -> %{}
      %{} -> add_remove_addressing(actor, object, owner)
      _ -> %{}
    end
  end

  defp add_remove_addressing(actor, _object, nil),
    do: %{"to" => [Config.public_uri()] ++ List.wrap(followers_ap_id(actor))}

  # About someone else's collection, so addressed as Lemmy addresses a community's mod actions: to the owner (whose inbox then relays it if it is remote) and to the person added or removed, not to the actor's own followers
  defp add_remove_addressing(_actor, object, owner) do
    %{
      "to" => [Config.public_uri()],
      "cc" => [owner.ap_id] ++ List.wrap(actor_ap_id(object)),
      "audience" => owner.ap_id
    }
  end

  defp actor_ap_id(object) do
    case Actor.get_cached(ap_id: Utils.ap_id(object)) do
      {:ok, %{ap_id: ap_id}} -> ap_id
      _ -> nil
    end
  end

  # A LOCAL owner relays the change to its followers, as a Lemmy community announces its mod actions (the fan-out FEP-400e describes). A remote owner does that on its side, once the activity reaches its inbox.
  defp maybe_owner_announces(%{local: true} = owner, activity, params, opts) do
    if Map.get(params, :local, true) do
      with {:error, e} <- announce(%{actor: owner, object: activity}, opts) do
        warn(e, "the collection's owner could not relay the change to its followers")
      end
    end
  end

  defp maybe_owner_announces(_owner, _activity, _params, _opts), do: nil

  defp followers_ap_id(%{data: %{"followers" => followers}}) when is_binary(followers),
    do: followers

  defp followers_ap_id(_), do: []

  defp apply_to_collection_store(op, target, object, opts) do
    case resolve_collection(target) do
      {:store, collection} ->
        case op do
          :add -> GenericCollectionStore.add_member(collection, object, opts)
          :remove -> GenericCollectionStore.remove_member(collection, object)
        end

      _ ->
        # the adapter side-effect already ran via `maybe_handle_activity`, or target is unknown
        {:ok, :delegated}
    end
  end

  @doc """
  Resolves a collection `target` (an `%Object{}`, ap_id, or map) to how its membership is handled: `{:store, collection}` for a lib-owned collection, `{:adapter, ap_id}` when an extension owns it, or `:unknown`.
  """
  def resolve_collection(target) do
    ap_id = Utils.ap_id(target)

    # Store-backed if it's a singleton-per-actor collection owned by a local actor that *no adapter handles* (a cheap registry check, with no member queries). Adapter-owned ones (e.g. Pins/featured) → `{:adapter}` so the host handles membership.
    with true <- is_binary(ap_id),
         {:ok, type, uuid} <- Utils.parse_collection_ap_id(ap_id),
         true <- is_in(type, :singleton_collection_types),
         false <- Adapter.adapter_handles?({:collection, type}),
         {:ok, owner_ap_id} <- local_actor_ap_id(uuid),
         {:ok, collection} <-
           GenericCollectionStore.get_or_create_collection(type, uuid, owner_ap_id) do
      {:store, collection}
    else
      _ -> if is_binary(ap_id), do: {:adapter, ap_id}, else: :unknown
    end
  end

  @doc """
  The ap_id of the actor who owns a collection `target`: from its `attributedTo` when embedded, from the stored collection object, or from our minted `{base}/collections/{type}/{uuid}` id, whose uuid is the owner's (for a singleton collection not yet materialised, e.g. keyPackages). Nil when none can be found.
  """
  def collection_owner_ap_id(target) do
    target_ap = Utils.ap_id(target)

    embedded_owner = if is_map(target), do: attributed_owner(target)

    cond do
      embedded_owner ->
        embedded_owner

      is_binary(target_ap) ->
        stored_owner =
          case Object.get_cached(ap_id: target_ap) do
            {:ok, %{data: data}} -> attributed_owner(data)
            _ -> nil
          end

        stored_owner || minted_collection_owner_ap_id(target_ap)

      true ->
        nil
    end
  end

  # the one owner of a document with an `attributedTo`, which may be a list
  defp attributed_owner(%{"attributedTo" => attributed_to} = data) when not is_nil(attributed_to),
    do: Object.actor_id_from_data(data)

  defp attributed_owner(_), do: nil

  defp minted_collection_owner_ap_id(target_ap) do
    with {:ok, type, uuid} <- Utils.parse_collection_ap_id(target_ap),
         true <- is_in(type, :singleton_collection_types),
         {:ok, %{ap_id: ap_id}} <- Actor.get_cached(pointer: uuid) do
      ap_id
    else
      _ -> nil
    end
  end

  defp local_actor_ap_id(uuid) do
    case Utils.local_actor_for(uuid) do
      {:ok, actor} -> {:ok, actor.ap_id}
      _ -> :error
    end
  end

  # Moved to `Utils.local_actor_for/1`, which does the same for an id:
  # defp local_actor_ap_id(uuid) do
  #   case Actor.get_cached(pointer: uuid) do
  #     {:ok, %{local: true} = actor} -> {:ok, actor.ap_id}
  #     _ -> :error
  #   end
  # end

  def delete(object, is_local? \\ nil, opts \\ [])

  def delete(%{local: is_local?} = object, nil, []) do
    delete(object, is_local?, [])
  end

  def delete(%{local: is_local?} = object, opts, []) when is_list(opts) do
    delete(object, is_local?, opts)
  end

  def delete(
        %{data: %{"id" => id, "type" => type}} = delete_actor,
        is_local?,
        opts
      )
      when is_in(type, :supported_actor_types) do
    subject = opts[:subject]

    to = [
      delete_actor.data["followers"],
      if(is_map(subject), do: Map.get(subject, :data, %{})["followers"], else: nil),
      ActivityPub.Config.public_uri()
    ]

    with {:ok, _} <-
           delete_actor
           |> debug("actor")
           |> Actor.delete(is_local?)
           |> debug("deleeeted"),
         params <-
           (incoming_activity(opts, %{"object" => id}) ||
              %{
                "type" => "Delete",
                "actor" => subject || id,
                "object" => id,
                "to" => to,
                "bcc" => opts[:bcc]
              })
           |> debug("delete params"),
         {:ok, activity} <- Object.insert(params, is_local?, nil, opts),
         :ok <- maybe_federate(delete_actor, activity, opts),
         {:ok, adapter_object} <- Adapter.maybe_handle_activity(activity, opts),
         activity <- Map.put(activity, :pointer, adapter_object) do
      {:ok, activity}
    end
  end

  def delete(
        %{data: %{"id" => _id, "formerType" => type}} = delete_actor,
        is_local?,
        opts
      )
      when is_in(type, :supported_actor_types) do
    delete(
      Map.update(delete_actor, :data, %{}, fn data -> Map.merge(data, %{"type" => type}) end),
      is_local?,
      opts
    )
  end

  # Deleted already (an actor's tombstone is dealt with above, which gives it back its type so it can be deleted again): there is no Delete to publish. The same deletion reaches an instance more than once, as the author's own `Delete` and as the group's announcement of it, so this is a result to tell the caller about, not a crash.
  def delete(%{data: %{"type" => "Tombstone"}}, _is_local?, _opts),
    do: {:error, :already_deleted}

  def delete(
        %{data: %{"id" => id, "attributedTo" => _}} = object,
        is_local?,
        opts
      ) do
    # the one author (`actor` when set), as `attributedTo` may list several, or name the group it was posted for
    actor = Object.actor_id_from_data(object.data)

    # A public object may have reached anyone, so its `Delete` is public, which sends it to all the actor's followers. One that was not public only reached who it was addressed to, so its `Delete` goes to them alone, plus who the caller adds in `bcc` (eg. the followers allowed to see it)
    public? = Utils.public?(object.data)

    to =
      if public?,
        do:
          (object.data["to"] || []) ++
            (object.data["cc"] || []) ++ [ActivityPub.Config.public_uri()],
        else: List.wrap(object.data["to"])

    cc = if public?, do: nil, else: List.wrap(object.data["cc"])

    bcc =
      if public?,
        do: opts[:bcc],
        else:
          Enum.uniq(
            List.wrap(object.data["bto"]) ++
              List.wrap(object.data["bcc"]) ++ List.wrap(opts[:bcc])
          )

    # `keep_object: true` publishes the `Delete` without deleting the object here, for a moderator REMOVING it from where it was posted (the threadiverse's mod "remove", marked by `summary`): it leaves the object where else it lives, so tombstoning our own copy would delete what was only removed
    with {:ok, _object} <-
           if(opts[:keep_object], do: {:ok, object}, else: Object.delete(object))
           |> debug("dellll"),
         # prune lib-owned collection memberships (tombstone keeps the row, so cascade won't fire)
         _ <- if(!opts[:keep_object], do: GenericCollectionStore.remove_object_everywhere(id)),
         data <-
           incoming_activity(opts, %{"object" => id}) ||
             %{
               "type" => "Delete",
               "actor" => opts[:subject] || actor,
               "object" => id,
               "to" => to,
               "bcc" => bcc
             }
             |> Utils.maybe_put("cc", cc)
             |> Utils.maybe_put("summary", opts[:summary])
             |> Utils.maybe_put("audience", opts[:audience]),
         # the local record it stands for, when the caller gives one (eg. a moderator's removal and its moderation record)
         {:ok, activity} <- Object.insert(data, is_local?, opts[:pointer], opts),
         :ok <- maybe_federate(actor, activity, opts) |> debug("maybe_federated"),
         {:ok, adapter_object} <- Adapter.maybe_handle_activity(activity, opts),
         activity <- Map.put(activity, :pointer, adapter_object) do
      {:ok, activity}
    end
  end

  def delete(
        %{data: %{"id" => _id, "actor" => actor} = data} = object,
        is_local?,
        opts
      ) do
    delete(
      %{object | data: data |> Map.put("attributedTo", actor)},
      is_local?,
      opts
    )
  end

  # Somebody else's activity as the transformer normalised it (`incoming_activity:`; not the document exactly as it arrived, which is `data_received`), to store instead of building one: it keeps their id and what they wrote, rather than an id on our host and only what a builder copies. `ours` are fields we set whatever they sent (eg. the `object` the caller checked, a `state` we track), `defaults` fill what they left out. `nil` when there is none, and the caller builds its own, so a builder runs only for our activities. What is done around it (deleting, federating, the adapter) is the same either way.
  defp incoming_activity(opts, ours \\ %{}, defaults \\ %{}) do
    case opts[:incoming_activity] do
      %{"id" => id} = received when is_binary(id) ->
        defaults
        |> Map.merge(received)
        |> Map.merge(ours)
        # their proof covers what they sent, not what we set
        |> ActivityPub.Federator.Transformer.drop_stale_signatures(received)

      _ ->
        nil
    end
  end

  # the stored copy of an incoming activity of this type received before, if it was
  # An activity its actor undid stays undone: the same one received again, a replay or a copy relayed late, is not stored again, as the Undo deleted the first copy and so it would count as new. Only for a received activity: one of ours gets a new id each time.
  defp not_undone(opts, actor_id) do
    with %{"id" => id} when is_binary(id) <- opts[:incoming_activity],
         true <- Object.undone?(id, actor_id) do
      {:error, :already_exists}
    else
      _ -> :ok
    end
  end

  defp received_already(opts, type) do
    with %{"id" => id} = received when is_binary(id) <- opts[:incoming_activity],
         {:ok, %Object{data: %{"type" => ^type}} = existing} <- Object.get_cached(ap_id: id),
         false <- Object.retry_of?(existing, received, opts) do
      existing
    else
      _ -> nil
    end
  end

  # Not sure about the types here
  @spec flag(%{
          :actor => Actor.t(),
          :context => binary(),
          :account => Actor.t(),
          :statuses => [any()],
          :content => binary(),
          optional(atom()) => any()
        }) :: {:ok, Object.t()} | {:error, any()}
  def flag(%{} = params, opts \\ []) do
    objects = [params[:account]] ++ (params[:statuses] || [])

    # as its author sent it, with what we own in a report: its state, its reason gathered from `summary` and `content`, the list of what it reports, and its addressing: an empty `to`, which keeps one from elsewhere private, or ours for one of our users (C2S), which may forward it
    with data <-
           incoming_activity(
             opts,
             Map.merge(
               %{
                 "state" => "open",
                 "content" => params[:content],
                 "object" => flag_object_ids(objects)
               },
               if(Map.get(params, :local, true),
                 do: flag_addressing(params),
                 else: %{"to" => []}
               )
             )
           ) || make_flag_data(params, objects, flag_addressing(params)),
         {:ok, activity} <-
           Object.insert(data, Map.get(params, :local, true), Map.get(params, :pointer), opts),
         :ok <- maybe_federate(params[:actor], activity),
         {:ok, adapter_object} <- Adapter.maybe_handle_activity(activity, opts),
         activity <- Map.put(activity, :pointer, adapter_object) do
      {:ok, activity}
    end
  end

  @doc "Withdraws a report: an `Undo` of the stored `Flag`, from the actor who sent it and to whoever it went to, since only its sender may undo it."
  def unflag(%{flag: %Object{data: %{"type" => "Flag"} = flag_data}} = params, opts \\ []) do
    actor =
      case Actor.get_cached(ap_id: flag_data["actor"]) do
        {:ok, actor} -> actor
        _ -> nil
      end

    with {:ok, activity} <-
           %{
             "type" => "Undo",
             "actor" => flag_data["actor"],
             "object" => flag_data,
             "to" => flag_data["to"] || [],
             "cc" => flag_data["cc"] || []
           }
           |> Utils.maybe_put("bcc", flag_data["bcc"])
           |> Utils.maybe_put("id", params[:activity_id])
           |> Object.insert(Map.get(params, :local, true), Map.get(params, :pointer), opts),
         :ok <- maybe_federate(actor, activity),
         {:ok, adapter_object} <- Adapter.maybe_handle_activity(activity, opts),
         activity <- Map.put(activity, :pointer, adapter_object) do
      {:ok, activity}
    else
      {:error, :already_exists} = already_exists -> already_exists
      error -> error(error, "Could not withdraw the report")
    end
  end

  @spec move(Actor.t(), Actor.t(), boolean()) :: {:ok, Object.t()} | {:error, any()}
  def move(
        %{ap_id: origin_ap_id, data: origin_data} = _origin,
        %{ap_id: _} = target,
        local \\ true,
        recursing \\ false,
        opts \\ []
      ) do
    params =
      incoming_activity(opts, %{}, %{"to" => Map.get(origin_data, "followers", [])}) ||
        %{
          "type" => "Move",
          "actor" => origin_ap_id,
          "object" => origin_ap_id,
          "target" => target.ap_id,
          "to" => Map.get(origin_data, "followers", [])
        }

    with true <-
           Actor.also_known_as?(origin_ap_id, target.data) or
             Actor.valid_move_chain?(origin_ap_id, target.ap_id),
         {:ok, activity} <- Object.insert(params, local, nil, opts),
         # TODO: which one to use as actor
         :ok <- maybe_federate(nil, activity),
         {:ok, adapter_object} <- Adapter.maybe_handle_activity(activity, opts),
         activity <- Map.put(activity, :pointer, adapter_object) do
      {:ok, activity}
    else
      false ->
        if recursing != true do
          debug("fetch a fresh actor in case they just added alsoKnownAs")

          with {:ok, refetched} <-
                 ActivityPub.Federator.Fetcher.fetch_fresh_object_from_id(target.ap_id) do
            move(%{ap_id: origin_ap_id, data: origin_data}, refetched, local, true, opts)
          end
        else
          error("Target account must have the origin in `alsoKnownAs`")
          {:error, :not_in_also_known_as}
        end

      err ->
        err
    end
  end

  defp make_like_data(
         %{data: %{"id" => actor_ap_id}},
         %{data: %{"id" => id}} = object,
         activity_id
       ) do
    object_actor_id = ActivityPub.Object.actor_from_data(object.data)

    object_actor_followers =
      with {:ok, object_actor} <- Actor.get_cached(ap_id: object_actor_id) do
        object_actor.data["followers"]
      else
        e ->
          warn(e)
          nil
      end

    # TODO: reconsider if likes should be public (would allow remote instances to calculate like counts)
    # For now, only send to the object author to avoid expensive fan-out to all followers
    to = [Object.actor_id_from_data(object.data)]

    cc =
      ((object.data["to"] || []) ++ (object.data["cc"] || []))
      |> Enum.reject(
        &(&1 == actor_ap_id or &1 == object_actor_followers or
            &1 == ActivityPub.Config.public_uri())
      )

    data = %{
      "type" => "Like",
      "actor" => actor_ap_id,
      "object" => id,
      "to" => to,
      "cc" => cc,
      "context" => object.data["context"]
    }

    if activity_id, do: Map.put(data, "id", activity_id), else: data
  end

  # a `Like` stored as received has a `context` only if its author sent one
  defp make_unlike_data(
         %{data: %{"id" => ap_id}},
         %{data: %{} = like_data} = activity,
         activity_id
       ) do
    data = %{
      "type" => "Undo",
      "actor" => ap_id,
      "object" => activity.data,
      "to" => activity.data["to"] || [],
      "cc" => activity.data["cc"] || [],
      "context" => like_data["context"]
    }

    if activity_id, do: Map.put(data, "id", activity_id), else: data
  end

  # Picks between the two Announce shapes. They are NOT interchangeable, see `make_announce_activity_data/4`. Asking to wrap and finding no activity falls back to the boost shape rather than failing, so a group still relays something.
  defp build_announce_data(params, actor, object) do
    case announced_activity_data(params, object) do
      {:ok, activity_data} ->
        make_announce_activity_data(
          actor,
          activity_data,
          Map.get(params, :activity_id),
          Map.get(params, :published, nil)
        )

      _ ->
        make_announce_data(
          actor,
          object,
          Map.get(params, :activity_id),
          Map.get(params, :public, true),
          Map.get(params, :summary, nil),
          Map.get(params, :published, nil)
        )
    end
  end

  # An ACTIVITY handed in as the thing to announce can only sensibly be embedded, so this decides the shape on its own and callers need not pass `:embed_object_in_create_activity`. A bare-id Announce works only because receivers resolve that id to an OBJECT: the ones that re-fetch (Akkoma, GoToSocial, the Misskey family) then type-check against their post types and drop an activity, so `Announce{<activity id>}` is a shape nobody consumes.
  # `Announce` itself is excluded: a boost of a boost stays a boost, and nesting announces is not a shape anyone asked for either.
  defp announceable_activity?(%Object{data: %{"type" => type}})
       when is_binary(type) and type != "Announce",
       do: ActivityPub.Config.type_in?(type, :supported_activity_types)

  defp announceable_activity?(_), do: false

  # Chooses the shape and finds what to embed in one pass: an activity announces itself, an object announces the activity that created it, and anything else means the boost shape.
  defp announced_activity_data(params, object) do
    cond do
      # PREFERRED: the caller passes the `Create` (or other activity) as the thing to announce, so the shape follows from what it hands in and no lookup is needed.
      announceable_activity?(object) ->
        {:ok, object.data}

      # The lesser path, for a caller that has only the object: costs a query, and can find nothing (an object whose activity we never stored), in which case it degrades to a boost below.
      Map.get(params, :embed_object_in_create_activity) ->
        case Object.get_activity_for_object_ap_id(object.data) do
          %Object{data: %{"id" => _} = data} ->
            {:ok, data}

          %{"id" => _} = data ->
            {:ok, data}

          _ ->
            # Warn rather than refuse: the caller falls back to the boost shape, which still reaches every receiver except Lemmy. Relaying nothing would reach nobody, so partial delivery wins as long as the gap is visible here.
            warn(
              object.data["id"],
              "No activity found to wrap, so announcing the object itself (Lemmy refuses that shape)"
            )
        end

      true ->
        nil
    end
  end

  # Skeleton shared by every Announce shape. What differs between them is only what goes in `object` and how it is addressed, so those are the arguments: keeping the rest here means a new shape cannot drift on `published` or on the optional `id`.
  defp base_announce_data(%{data: %{"id" => ap_id}}, object_field, activity_id, published, fields) do
    data =
      %{
        "type" => "Announce",
        "actor" => ap_id,
        "object" => object_field,
        "published" => published || Utils.make_date()
      }
      |> Map.merge(fields)

    if activity_id, do: Map.put(data, "id", activity_id), else: data
  end

  # Make announce activity data for the given actor and object: the boost shape, announcing the object's id.
  # for relayed messages, we only want to send to subscribers
  # defp make_announce_data(
  #        actor,
  #        object,
  #        activity_id,
  #        public?,
  #        summary,
  #        published
  #      )

  defp make_announce_data(
         %{data: %{"id" => _}} = actor,
         %Object{data: %{"id" => id}} = object,
         activity_id,
         public?,
         summary,
         published
       ) do
    base_announce_data(actor, id, activity_id, published, %{
      "to" =>
        if(public?,
          do: [ActivityPub.Config.public_uri(), actor.data["followers"]],
          else: [actor.data["followers"]]
        ),
      "cc" => boost_cc(actor, object),
      "context" => object.data["context"],
      "summary" => summary
    })
  end

  # A top-level group's boost goes to its followers only, as its other Announces do and as Lemmy's community Announce does: addressing the author costs one more delivery and maybe a fetch back from their server, and their server still learns of it when someone there follows the group. A person's boost is addressed to the author so their server can tell them.
  # A group that has a parent (a topic or subgroup, which names it with `broader`) does address the author: a member on another server who follows the group but not the topic would otherwise never get the post back, and their server could not file it under its copy of the topic. Other members there still don't get it.
  defp boost_cc(%{data: %{"type" => "Group", "broader" => broader}}, object)
       when is_binary(broader) and broader != "",
       do: [Object.actor_id_from_data(object.data)]

  defp boost_cc(%{data: %{"type" => "Group"}}, _object), do: []

  defp boost_cc(_actor, object), do: [Object.actor_id_from_data(object.data)]

  # The 171b/context of the announced activity, which may carry it itself or only on its inner object.
  defp announced_context(%{"context" => context}) when is_binary(context), do: context

  defp announced_context(%{"object" => %{"context" => context}}) when is_binary(context),
    do: context

  defp announced_context(_), do: nil

  # Make a FEP-1b12 group-relay Announce: `Announce{Create{…}}`, with the announced activity EMBEDDED.
  #
  # This is a different thing from `make_announce_data/6`, not a variant of it. That one announces the object's id: a boost, meaning this actor is repeating an EXISTING object to their own followers. This one announces the ACTIVITY, which says a NEW post belongs to this group, and is what the threadiverse files as group content. Lemmy, PieFed and NodeBB all emit this shape, and Lemmy REFUSES an announced bare object inbound (`CannotReceivePage`).
  #
  # Addressing follows the captured wrappers (Lemmy, PieFed, NodeBB, checked 2026-09-03): `to` is Public alone and `cc` is the announcer's followers collection. Note there is deliberately **no `audience` here**: 1b12 marks belonging on the inner activity and on the object, and not one captured wrapper carries it, so adding it would be our invention rather than the convention.
  #
  # The activity stays embedded through `Object.insert/4`, which keeps nested activities whole. Receivers that distrust embedded copies and re-fetch by id (Mastodon, Misskey) can, since local activities are served at their own ids.
  defp make_announce_activity_data(
         %{data: %{"id" => _}} = actor,
         %{"id" => _} = activity_data,
         activity_id,
         published
       ) do
    base_announce_data(actor, activity_data, activity_id, published, %{
      "to" => [ActivityPub.Config.public_uri()],
      "cc" => List.wrap(actor.data["followers"]),
      "context" => announced_context(activity_data)
    })
  end

  # Make unannounce activity data for the given actor and object
  #
  # an `Announce` stored as received has a `context` only if its author sent one
  defp make_unannounce_data(
         %{data: %{"id" => ap_id}} = actor,
         %Object{data: %{} = announce_data} = activity,
         activity_id
       ) do
    # the Undo reaches who the Announce reached: Public goes in `to` (as Mastodon addresses its own) only when the Announce named it, so undoing a followers-only boost is not sent to Public
    public? =
      Utils.has_as_public?(List.wrap(announce_data["to"]) ++ List.wrap(announce_data["cc"]))

    data = %{
      "type" => "Undo",
      "actor" => ap_id,
      "object" => activity.data,
      # "to" => [actor.data["followers"], activity.data["actor"]],
      # "cc" => [ActivityPub.Config.public_uri()],
      "to" =>
        [actor.data["followers"], activity.data["actor"]] ++
          if(public?, do: [ActivityPub.Config.public_uri()], else: []),
      "context" => announce_data["context"]
    }

    if activity_id, do: Map.put(data, "id", activity_id), else: data
  end

  #### Follow-related helpers

  # marks the Follows from that actor to that actor as undone, as an Accept marks them accepted
  defp maybe_mark_undone(%Object{data: %{"actor" => _, "object" => _}} = follow_activity),
    do: Object.update_state(follow_activity, "Follow", "undo")

  defp maybe_mark_undone(_), do: nil

  defp make_follow_data(
         %{data: %{"id" => follower_id}},
         %{data: %{"id" => followed_id}} = _followed,
         activity_id
       ) do
    data =
      basic_follow_data(follower_id, followed_id)
      |> Map.put("state", "pending")

    if activity_id, do: Map.put(data, "id", activity_id), else: data
  end

  defp make_unfollow_data(
         %{data: %{"id" => follower_id}},
         %{data: %{"id" => followed_id}},
         follow_activity,
         activity_id
       ) do
    data = %{
      "type" => "Undo",
      "actor" => follower_id,
      "to" => [followed_id],
      "object" => follow_activity.data
    }

    if activity_id, do: Map.put(data, "id", activity_id), else: data
  end

  defp basic_follow_data(%{data: %{"id" => follower_id}}, %{data: %{"id" => followed_id}}) do
    basic_follow_data(follower_id, followed_id)
  end

  defp basic_follow_data(follower_id, followed_id) do
    %{
      "type" => "Follow",
      "actor" => follower_id,
      # addressed to who is being followed and nobody else, like Mastodon and GoToSocial do: as:Public here made `APPublisher` deliver every Follow to all the follower's followers too
      "to" => [followed_id],
      "object" => followed_id
    }
  end

  @doc """
  Closes a thread to further replies, as `Lock`.

  Lemmy's shape, which Mbin, PieFed and NodeBB read: the locked POST as `object`, the moderator's reason in `summary`, and the community in `audience` when a moderator acts for one. An author closing their own thread needs no `audience` — the actor IS the object's `attributedTo`, which any receiver can verify.

  Addressed like the object it closes, since the people who need to know a thread is shut are the ones who could see it.
  """
  def lock(%{actor: actor, object: object} = params, opts \\ []) do
    with lock_data <-
           %{
             "type" => "Lock",
             "actor" => actor.data["id"],
             "object" => object.data["id"],
             "to" => object.data["to"] || [ActivityPub.Config.public_uri()],
             "cc" => object.data["cc"] || []
           }
           |> Utils.maybe_put("summary", params[:summary])
           |> Utils.maybe_put("audience", params[:audience])
           |> Utils.maybe_put("id", params[:activity_id]),
         {:ok, activity} <-
           Object.insert(
             lock_data,
             Map.get(params, :local, true),
             Map.get(params, :pointer),
             opts
           ),
         :ok <- maybe_federate(actor, activity),
         {:ok, adapter_object} <- Adapter.maybe_handle_activity(activity, opts),
         activity <- Map.put(activity, :pointer, adapter_object) do
      {:ok, activity}
    else
      # TODO: can never match: `Object.insert/4` turns a bare object into `{:ok, object}` itself, the other steps above only return `:ok`, `{:ok, _}` or an error tuple, so nothing reaches here as an object
      # {:ok, %Object{} = object} -> {:ok, object}
      # %Object{} = object -> {:ok, object}
      {:error, :already_exists} = already_exists -> already_exists
      error -> error(error)
    end
  end

  @doc "Reopens a thread closed by `lock/2`, as `Undo{Lock}` — the same shape Lemmy uses to reverse one."
  def unlock(%{actor: _, object: _} = params, opts \\ []), do: undo_latest("Lock", params, opts)

  @doc "Takes back the latest `Delete` of `object`, as `Undo{Delete}`: how Lemmy restores a deleted (archived) community, whose `deleted` flag nothing else clears."
  def undelete(%{actor: _, object: _} = params, opts \\ []),
    do: undo_latest("Delete", params, opts)

  # an `Undo` of the latest activity of `type` on `object`, addressed as that activity was, so it reaches whoever the original did
  defp undo_latest(type, %{actor: actor, object: object} = params, opts) do
    with activity <-
           Object.get_activity_for_object_ap_id(object.data["id"], type),
         true <- not is_nil(activity) || error(object, "found no #{type} to undo"),
         undo_data <-
           %{
             "type" => "Undo",
             "actor" => actor.data["id"],
             "object" => activity.data,
             "to" => activity.data["to"] || [ActivityPub.Config.public_uri()],
             "cc" => activity.data["cc"] || []
           }
           |> Utils.maybe_put("id", params[:activity_id]),
         {:ok, activity} <-
           Object.insert(
             undo_data,
             Map.get(params, :local, true),
             Map.get(params, :pointer),
             opts
           ),
         :ok <- maybe_federate(actor, activity),
         {:ok, adapter_object} <- Adapter.maybe_handle_activity(activity, opts),
         activity <- Map.put(activity, :pointer, adapter_object) do
      {:ok, activity}
    else
      # TODO: can never match: `Object.insert/4` turns a bare object into `{:ok, object}` itself, the other steps above only return `:ok`, `{:ok, _}` or an error tuple, so nothing reaches here as an object
      # {:ok, %Object{} = object} -> {:ok, object}
      # %Object{} = object -> {:ok, object}
      {:error, :already_exists} = already_exists -> already_exists
      error -> error(error)
    end
  end

  # A personal block goes to the blocked person alone. A group's ban (Lemmy's `block_user.json`) also names the group as `target` and `audience`, carries the reason in `summary`, and is addressed to Public and the group, so the caller may set those
  defp make_block_data(blocker, blocked, params) do
    %{
      "type" => "Block",
      "actor" => blocker.data["id"],
      "to" => params[:to] || [blocked.data["id"]],
      "object" => blocked.data["id"]
    }
    |> Utils.maybe_put("cc", params[:cc])
    |> Utils.maybe_put("target", params[:target])
    |> Utils.maybe_put("audience", params[:audience])
    |> Utils.maybe_put("summary", params[:summary])
    |> Utils.maybe_put("id", params[:activity_id])
  end

  # addressed as the block was, so undoing a group's ban reaches whoever the ban did
  defp make_unblock_data(blocker, blocked, block_activity, activity_id) do
    %{
      "type" => "Undo",
      "actor" => blocker.data["id"],
      "to" => block_activity.data["to"] || [blocked.data["id"]],
      "object" => block_activity.data
    }
    |> Utils.maybe_put("cc", block_activity.data["cc"])
    |> Utils.maybe_put("audience", block_activity.data["audience"])
    |> Utils.maybe_put("id", activity_id)
  end

  #### Create-related helpers

  defp make_intransitive_data(params) do
    published = params[:published] || Utils.make_date()

    # Ensure the object also has the published date
    object =
      case params.object do
        %{} = obj -> Map.put_new(obj, "published", published)
        other -> other
      end

    Enum.into(params[:additional] || %{}, object)
    |> Map.put_new("type", "Create")
    |> Map.put_new("published", published)
    |> Map.put_new_lazy("actor", fn -> actor_id_from_params(params) end)
    |> Map.put_new_lazy("context", fn -> params[:context] end)
  end

  # somebody else's `Create` as they sent it (`incoming_activity/2`), with what `make_create_data/1` adds that an author may leave out: the author we resolved, which is theirs unless we had to fall back to the signer, and the dates
  defp incoming_create_data(params, opts) do
    with %{"id" => _} = received <- opts[:incoming_activity] do
      published = received["published"] || params[:published] || Utils.make_date()

      object =
        case params.object do
          %{} = object -> Map.put_new(object, "published", published)
          other -> other
        end

      incoming_activity(
        opts,
        %{"actor" => actor_id_from_params(params), "object" => object},
        %{"published" => published}
      )
    end
  end

  defp make_create_data(params) do
    published = params[:published] || Utils.make_date()

    # Ensure the object also has the published date
    object =
      case params.object do
        %{} = obj -> Map.put_new(obj, "published", published)
        other -> other
      end

    Enum.into(params[:additional] || %{}, %{
      "type" => "Create",
      "to" => params.to,
      "actor" => actor_id_from_params(params),
      "object" => object,
      "published" => published,
      "context" => params[:context]
    })
  end

  #### Flag-related helpers
  # the caller's addressing wins over these defaults: a report to a group names the group in `to`
  defp flag_addressing(params) do
    additional = params[:additional] || %{}

    if is_map(params[:account]) and params[:forward] == true do
      Map.merge(%{"to" => [], "bcc" => [params[:account].data["id"]]}, additional)
    else
      Map.merge(%{"to" => [], "cc" => []}, additional)
    end
  end

  defp flag_object_ids(objects) do
    Enum.map(objects || [], fn
      %Actor{data: data} ->
        data["id"]

      %Object{data: data} ->
        data["id"]

      %{"id" => id} ->
        id

      act when is_binary(act) ->
        act

      nil ->
        nil

      other ->
        err(other, "dunno how to flag this")
        nil
    end)
    |> Enum.reject(&is_nil/1)
  end

  defp make_flag_data(params, objects, additional) do
    data =
      %{
        "type" => "Flag",
        "actor" => actor_id_from_params(params) || Utils.service_actor!(),
        "content" => params[:content],
        "object" => flag_object_ids(objects),
        "context" => params[:context],
        "state" => "open"
      }
      |> Map.merge(additional)

    if params[:activity_id], do: Map.put(data, "id", params[:activity_id]), else: data

    # |> debug()
  end

  defp actor_id_from_params(%{actor: %{"id" => id}}) do
    id
  end

  defp actor_id_from_params(%{actor: %Actor{data: %{"id" => id}}}) do
    id
  end

  defp actor_id_from_params(%{actor: actor}) do
    actor
  end

  defp actor_id_from_params(_), do: nil

  @doc """
  Generates and federates a QuoteRequest activity.
  """
  @spec quote_request(%{
          :actor => Actor.t(),
          :object => Actor.t() | Object.t(),
          :instrument => map(),
          optional(atom()) => any()
        }) ::
          {:ok, Object.t()} | {:error, any()}
  def quote_request(%{actor: actor, object: object, instrument: instrument} = params, opts \\ []) do
    with quote_request_data <-
           make_quote_request_data(actor, object, instrument, Map.get(params, :activity_id)),
         {:ok, activity} <-
           Object.insert(
             quote_request_data,
             Map.get(params, :local, true),
             Map.get(params, :pointer),
             opts
             |> Keyword.put(:upsert, true)
           )
           |> debug("inserted quote request"),
         :ok <- maybe_federate(actor, activity) |> debug("federated quote request"),
         {:ok, adapter_object} <- Adapter.maybe_handle_activity(activity, opts),
         activity <- Map.put(activity, :pointer, adapter_object) do
      {:ok, activity}
    end
  end

  defp make_quote_request_data(
         %{data: %{"id" => actor_id}} = _actor,
         object,
         instrument,
         activity_id
       ) do
    object_id = extract_object_id(object)

    object_actor = if is_map(object), do: Object.actor_id_from_data(object)

    instrument_data =
      case instrument do
        %{data: data} -> data
        # data when is_map(data) -> data
        other -> other
      end

    data = %{
      "type" => "QuoteRequest",
      "actor" => actor_id,
      "to" => [object_actor],
      "object" => object_id,
      "instrument" => instrument_data
    }

    if activity_id, do: Map.put(data, "id", activity_id), else: data
  end

  def quote_authorization(
        actor,
        %{"type" => "QuoteRequest", "object" => quoted_object, "instrument" => instrument} =
          _quote_request_activity_data
      ) do
    quote_authorization(actor, quoted_object, instrument)
  end

  def quote_authorization(_actor, _activity_data) do
    error("Invalid activity data for quote authorization")
  end

  def quote_authorization(actor, quoted_object, quote_object) do
    quote_post_ap_id = extract_object_id(quote_object)
    quoted_object_id = extract_object_id(quoted_object)

    if quote_post_ap_id && quoted_object_id do
      get_or_authorize_quote(
        actor,
        quoted_object_id,
        quote_post_ap_id,
        "#{quoted_object_id}_authorization_#{Utils.hash(quote_post_ap_id)}"
      )
    else
      err("Invalid object IDs for quote authorization")
    end
  end

  # `nth` counts the authorizations given for the same quote: one that was revoked stays deleted under its id, so approving the quote again needs another id
  defp get_or_authorize_quote(actor, quoted_object_id, quote_post_ap_id, base_id, nth \\ 1) do
    activity_id =
      if(nth == 1, do: base_id, else: "#{base_id}_#{nth}")
      |> debug("quote authorization activity_id")

    # Check if authorization already exists
    case Object.get_cached(ap_id: activity_id) do
      {:ok, existing_auth} ->
        if Object.is_deleted?(existing_auth) do
          get_or_authorize_quote(actor, quoted_object_id, quote_post_ap_id, base_id, nth + 1)
        else
          debug(existing_auth, "Existing quote authorization found")
          {:ok, existing_auth}
        end

      {:error, :not_found} ->
        debug("Create new authorization")

        authorize_quote(%{
          actor: actor,
          quote_post_ap_id: quote_post_ap_id,
          quoted_object_ap_id: quoted_object_id,
          activity_id: activity_id
        })
    end
  end

  @doc """
  Generates a QuoteAuthorization stamp for an approved quote post.
  """
  @spec authorize_quote(%{
          :actor => Actor.t(),
          :quote_post_ap_id => binary(),
          :quoted_object_ap_id => binary(),
          optional(atom()) => any()
        }) ::
          {:ok, Object.t()} | {:error, any()}
  def authorize_quote(
        %{
          actor: actor,
          quote_post_ap_id: quote_post_ap_id,
          quoted_object_ap_id: quoted_object_ap_id
        } = params
      ) do
    with authorization_data <-
           make_quote_authorization_data(
             actor,
             quote_post_ap_id,
             quoted_object_ap_id,
             Map.get(params, :activity_id)
           )
           |> debug("authorization_data"),
         {:ok, authorization} <-
           Object.insert(
             authorization_data,
             Map.get(params, :local, true),
             Map.get(params, :pointer)
           )
           |> debug("inserted quote authorization") do
      {:ok, authorization}
    end
  end

  defp make_quote_authorization_data(
         %{data: %{"id" => actor_id}} = _actor,
         quote_post_ap_id,
         quoted_object_ap_id,
         activity_id
       ) do
    data = %{
      "type" => "QuoteAuthorization",
      "attributedTo" => actor_id,
      "interactingObject" => quote_post_ap_id,
      "interactionTarget" => quoted_object_ap_id,
      #  make public
      "to" => [ActivityPub.Config.public_uri()]
    }

    if activity_id, do: Map.put(data, "id", activity_id), else: data
  end

  # Enqueues an activity for federation if it's local
  defp maybe_federate(actor, object, opts \\ [])

  defp maybe_federate(actor, %Object{local: true} = activity, opts) do
    # debug(opts, "maybe_federate oopts")

    # TODO? do we need to check if actor has federation enabled here or do we rely on the adapter having already checked?
    if Config.federating?() do
      with {:ok, job} <-
             ActivityPub.Federator.publish(activity, opts |> Keyword.put(:actor, actor)) do
        if job.state == "completed" do
          info(
            job,
            "ActivityPub outgoing federation has been completed"
          )
        else
          info(
            job,
            "ActivityPub outgoing federation has been queued"
          )
        end

        :ok
      end
    else
      warn(
        "ActivityPub outgoing federation is disabled, skipping (change `:activity_pub, :instance, :federating` to `true` in config to enable)"
      )

      :ok
    end
  end

  defp maybe_federate(_actor, object, _) do
    debug(
      object,
      "Skip outgoing federation of non-local object"
    )

    :ok
  end

  #  TODO: put somewhere better
  defp extract_object_id(object) do
    case object do
      %{data: %{"id" => id}} -> id
      %{"id" => id} -> id
      %{ap_id: id} -> id
      other when is_binary(other) -> other
    end
  end
end
