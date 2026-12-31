defmodule ActivityPub.Web.IncomingActivityPubController do
  @moduledoc """
  Endpoints for the ActivityPub inbox.

  Incoming activities are routed based on HTTP signature validity:
  - Valid HTTP signature: processed immediately
  - Missing or invalid HTTP signature: queued for verification cascade
    (key re-fetch, LD signature check, source re-fetch — see `ReceiverHelpers`)
  """

  use ActivityPub.Web, :controller

  import Untangle
  use Arrows

  alias ActivityPub.Config
  alias ActivityPub.Actor
  # alias ActivityPub.Federator.Fetcher
  # alias ActivityPub.Object
  alias ActivityPub.Utils
  alias ActivityPub.Federator.Adapter
  alias ActivityPub.Instances
  # alias ActivityPub.Safety.Containment
  # alias ActivityPub.Federator
  alias ActivityPub.Federator.Worker.ReceiverRouter

  plug :rate_limit,
    key_prefix: :incoming,
    scale_ms: 120_000,
    limit: 5000

  def shared_inbox(conn, params) do
    inbox(conn, params)
  end

  # NOTE: the AP document is read from `conn.body_params`, NOT the merged `params` as Phoenix
  # merges router path params (and query params) in, which can clobber/inject document fields
  # (a path `:id` param once overwrote every incoming activity's "id" with the actor's id)

  def inbox(%{assigns: %{valid_signature: true}} = conn, _params) do
    apply_process(conn, maybe_capture_inbox(conn.body_params, conn), &process_incoming/3)
  end

  # HTTP signature missing or invalid — queue for the full verification cascade
  # (key re-fetch, LD signature check, source re-fetch) in ReceiverHelpers.
  def inbox(%{assigns: %{valid_signature: false}} = conn, _params) do
    apply_process(conn, maybe_capture_inbox(conn.body_params, conn), &maybe_process_unsigned/3)
  end

  # accept (but verify) unsigned Creates only?
  # def inbox(conn, %{"type" => "Create"} = params) do
  #       apply_process(conn, params, &maybe_process_unsigned/3)
  # end
  # def inbox(conn, params) do
  #   Utils.error_json(conn, "please send signed activities - activity was rejected", 401)
  # end

  # accept (but verify) unsigned any activities
  def inbox(conn, _params) do
    apply_process(conn, maybe_capture_inbox(conn.body_params, conn), &maybe_process_unsigned/3)
  end

  def only_get_error!(conn, _params) do
    if Config.federating?() do
      "this API path only accepts GET requests"
    else
      "this instance is not currently federating"
    end
    # |> debug()
    |> Utils.error_json(conn, ..., 403)
  end

  # Hands each incoming activity to the configured `ActivityPub.Observer` EXACTLY as received. Hooked here because this is the single funnel every inbox POST passes through while `conn.body_params` is still untouched, and it sees documents we go on to reject, which nothing downstream does.
  #
  # The conn itself is not passed on: the seam is shared with the fetcher, which has no conn, so only the identifying headers cross it.
  defp maybe_capture_inbox(params, conn) do
    ActivityPub.Observer.maybe_observe(params, %{
      source: :inbox,
      headers: %{
        "signature" => header(conn, "signature"),
        "user-agent" => header(conn, "user-agent")
      }
    })
  end

  defp header(conn, name) do
    Plug.Conn.get_req_header(conn, name)
    |> List.first()
  end

  defp apply_process(conn, %{"type" => "Delete"} = params, fun) do
    # # Check if we know the object locally before enqueueing -> NOTE: can't do here as it may have been pruned from AP db but exists in adapter
    # object_id = ActivityPub.Object.get_ap_id(params["object"])

    # case ActivityPub.Object.get_cached(ap_id: object_id) do
    #   {:ok, _object} ->

    # process the deletion with a delay (in the remote is still in the process of deleting it)
    fun.(conn, params, schedule_in: {2, :minutes})

    #   {:error, :not_found} ->
    #     # Object not cached locally, discard without enqueueing
    #     debug(object_id, "Discarding Delete for unknown object")
    #     json(conn, "nok")
    # end
  end

  defp apply_process(conn, params, fun) do
    fun.(conn, params, [])
  end

  defp process_incoming(conn, params, worker_args) do
    # if Config.federating?() do
    if is_nil(refusal = inbox_refusal(conn)) do
      ReceiverRouter.route_worker(params, true).enqueue(
        "incoming_ap_doc",
        %{
          "params" => params,
          "username" => params["username"],
          # the local actor whose inbox this is (none for the shared inbox), read from the route and not from the body, which its sender wrote
          "inbox_owner" => inbox_owner(conn.path_params),
          # the identity the signature plugs verified for THIS delivery, the only thing we know about authorship when the document itself names no author
          "signed_by" => Utils.ap_id(conn.assigns[:current_actor])
        },
        worker_args
      )
      |> debug("handling enqueued or processed")

      Instances.handle_successful_contact(ActivityPub.Object.get_ap_id(params["actor"]))

      conn
      |> Utils.maybe_advertise_accept_signature()
      |> json("ok")
    else
      # Utils.error_json(conn, "this instance is not currently federating", 403)
      Utils.error_json(conn, refusal, 403)
    end
  end

  defp maybe_process_unsigned(conn, params, worker_args) do
    # if Config.federating?() do
    if is_nil(refusal = inbox_refusal(conn)) do
      ReceiverRouter.route_worker(params, false).enqueue(
        "incoming_unverified_ap_doc",
        %{
          "params" => debug(params, "incoming_unverified_ap_doc params"),
          "headers" => Enum.into(conn.req_headers, %{})
        },
        # The same document delivered again (by anyone, as nothing signs it) is one job, whichever worker its type routes it to: it is verified once, however often it is posted. The headers differ per request, so only the document counts.
        worker_args ++
          [
            unique: [
              period: 600,
              fields: [:args, :worker],
              keys: [:params],
              states: [:available, :scheduled, :executing, :retryable, :completed]
            ]
          ]
      )
      |> debug("verification enqueued or processed")

      # (the host is marked reachable by the worker, once the delivery is verified)
      conn
      |> Utils.maybe_advertise_accept_signature()
      |> json("tbd")
    else
      # Utils.error_json(conn, "this instance is not currently federating", 403)
      Utils.error_json(conn, refusal, 403)
    end
  end

  # Why a delivery to this inbox is refused, or nil to accept it: the instance doesn't federate, or the local actor who owns this inbox turned federation off. The shared inbox has no owner: what it receives is filtered per recipient by the adapter when it is processed.
  defp inbox_refusal(conn) do
    cond do
      !Config.federating?() -> "this instance is not currently federating"
      !inbox_owner_federating?(conn.path_params) -> "this actor is not currently federating"
      true -> nil
    end
  end

  defp inbox_owner_federating?(%{"username" => username}),
    do: actor_federating?(Actor.get_cached(username: username))

  defp inbox_owner_federating?(%{"actor_id" => actor_id}),
    do: actor_federating?(Actor.get_cached(pointer: actor_id))

  defp inbox_owner_federating?(_shared_inbox), do: true

  # as `ActivityPub.Utils.local_actor_for/1` takes it: the actor's id, or `"@username"`
  defp inbox_owner(%{"actor_id" => actor_id}) when is_binary(actor_id), do: actor_id
  defp inbox_owner(%{"username" => username}) when is_binary(username), do: "@" <> username
  defp inbox_owner(_shared_inbox), do: nil

  # The adapter's federation check, asked about a local actor, answers whether that actor federates. Blocks are skipped here: they are applied when the activity is processed, without telling the sender.
  defp actor_federating?({:ok, %Actor{local: true} = actor}),
    do: Adapter.federation_allowed?(actor, direction: :in, skip_block_check: true)

  defp actor_federating?(_), do: true
end
