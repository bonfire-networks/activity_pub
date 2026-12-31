defmodule ActivityPub.Federator.Worker.ReceiverHelpers do
  @moduledoc """
  Shared helpers for all incoming federation receiver workers.

  Provides shared `perform/1` and `maybe_process_unsigned/2` logic for
  handling incoming AP docs, including unsigned and unverified cases.

  ## Verification cascade

  When an activity arrives without a valid HTTP signature, verification
  is attempted in this order:

  1. Check for an object integrity proof (FEP-8b32) in the body. It goes first because
     the FEP gives it precedence over an HTTP signature, and because it needs nothing
     fetched but a key we usually hold
  2. Re-fetch the actor's public key and re-validate the HTTP signature
  3. Check for a Linked Data Signature (RsaSignature2017) embedded in the body
  4. Re-fetch the activity from its source URI
  5. Accept anyway, as `config :activity_pub, :incoming_signatures` says: `unsigned:`
     when nothing signed it (`ActivityPub.Safety.accept_unsigned?/0`), `invalid:` when
     a signature did not hold (`ActivityPub.Safety.accept_invalid?/0`). Both refuse by
     default

  A proof or LD signature that does not verify goes on to the rest. One we cannot
  check counts as none.

  ## Over an HTTP signature

  A proof or LD signature in the body is checked too (FEP-8b32: "Recipients of an
  object SHOULD perform proof verification if it contains integrity proofs"), so what
  is stored says it vouched for the document (`authenticated:`), and whoever passes it
  on need not check it again. One that does not hold makes the delivery partly
  invalid, handled as `ActivityPub.Safety.partly_invalid/0` says: accepted on the
  HTTP signature by default, refetched from its origin, or refused.

  ## What is kept for an admin

  Federation Status shows a job's cancel message and its notes (`ActivityPub.Federator.Worker.note/3`). A refusal names the signature reasons in its cancel message. An activity accepted with something worth a look (a proof or signature that does not hold or cannot be checked, one over part of it only, accepted anyway by config) gets a `signature:` note for each. Plainly unsigned or fully signed, nothing is noted, so most jobs write nothing more.

  ## Usage

      defmodule ActivityPub.Federator.Workers.ReceiverMentionsWorker do
        use ActivityPub.Federator.Worker, queue: "federator_incoming_mentions"
        @impl Oban.Worker
        def perform(job), do: ActivityPub.Federator.Worker.ReceiverHelpers.perform(job, :mentions)
      end

  """

  require Untangle
  import ActivityPub.Config
  alias ActivityPub.Federator.Fetcher
  alias ActivityPub.Federator.Forwarder
  alias ActivityPub.Federator.Worker
  alias ActivityPub.Object
  alias ActivityPub.Safety.IntegrityProofs
  alias ActivityPub.Safety.LinkedDataSignatures

  @doc """
  Handles incoming AP doc jobs for all receiver queues.

  The `type` argument is an atom indicating the queue type:
  `:mentions`, `:follows`, `:verified`, `:unverified`, etc.
  """
  def perform(
        %Oban.Job{args: %{"op" => op, "params" => params, "repo" => repo} = args} = job,
        _type
      )
      when op in ["incoming_ap_doc", "incoming_ap_doc_mentions", "incoming_ap_doc_follows"] do
    ActivityPub.Federator.Adapter.set_multi_tenant_context(repo)
    # ap_type is the boost-storm fingerprint ("Announce" vs "Create" vs "Like") — StormRecorder
    Logger.metadata(action: op, ap_type: params["type"])
    Untangle.debug("Handling incoming AP activity (#{op})")

    # carry the identity the signature plugs verified for this delivery: it is the only thing we know about authorship when the document itself names no author
    handle_received(
      params,
      [from_inbox: true, inbox_owner: args["inbox_owner"]] ++
        signed_by_http_signature(args["signed_by"]),
      job
    )
    |> Untangle.debug("result of handling incoming AP activity")
  end

  def perform(
        %Oban.Job{
          args: %{
            "op" => "incoming_unverified_ap_doc",
            "params" => params,
            "headers" => headers,
            "repo" => repo
          }
        } = job,
        _type
      ) do
    ActivityPub.Federator.Adapter.set_multi_tenant_context(repo)
    Logger.metadata(action: "incoming_unverified_ap_doc", ap_type: params["type"])
    Untangle.debug("Handling incoming AP activity with no verified signature")
    maybe_process_unsigned(headers, params, job)
  end

  # Every delivery we accept goes on with the document as it reached us (`data_received:`), so it can be relayed unchanged (a group's Announce of it): whatever the handling normalises, this stays as the author sent it.
  # A reply in one of our users' threads is then forwarded to their followers (`Forwarder`). Whom it goes to is asked before handling it, since a `Delete` takes away the reply it is found through.
  # `job` is the Oban job handling it, for `Worker.note/3`; never put in `opts`, which go on to the handling
  defp handle_received(params, opts, job) do
    opts = opts ++ retrying(job)

    case signature_in_body(params, opts, job) do
      {:ok, opts} -> do_handle_received(params, opts)
      {:refetch, why} -> refetch_or_cancel(params, why, job)
      {:cancel, _reason} = cancel -> cancel
    end
  end

  # on another attempt, what an earlier one stored without the adapter handling it is not a duplicate (`Object.retry_of?/3`)
  defp retrying(%Oban.Job{attempt: attempt}) when attempt > 1, do: [retrying: true]
  defp retrying(_job), do: []

  # Accepted over an HTTP signature: a proof or LD signature in the body is checked too, so what is stored says it vouched for the document. Accepted another way, it was what vouched for it, or was checked already.
  defp signature_in_body(params, opts, job) do
    if opts[:authenticated] == :http_signature do
      case ActivityPub.Safety.with_author_signature(opts, params) do
        {:ok, opts} ->
          {:ok, opts}

        result ->
          if ActivityPub.Safety.broken_signature?(result) do
            broken_signature(result, opts, job)
          else
            # one we cannot check, or over part of it only: as none, but worth a look
            Worker.note(job, :signature, result)
            {:ok, opts}
          end
      end
    else
      {:ok, opts}
    end
  end

  defp broken_signature(result, opts, job) do
    case ActivityPub.Safety.partly_invalid() do
      :accept ->
        Untangle.warn(
          result,
          "Proof or LD signature does not hold, accepting on the HTTP signature"
        )

        Worker.note(job, :signature, {:accepted_on_http_signature, result})
        {:ok, opts}

      :refetch ->
        {:refetch, "its proof or LD signature does not hold (#{inspect(result)})"}

      :reject ->
        reason =
          "Rejecting activity: its proof or LD signature does not hold (#{inspect(result)})"

        Untangle.error(result, reason)
        {:cancel, reason}
    end
  end

  # what a refusal says about the signatures it found, for its cancel message
  defp because([]), do: ""
  defp because(reasons), do: " (#{reasons |> Enum.reverse() |> Enum.map_join(", ", &inspect/1)})"

  defp do_handle_received(params, opts) do
    opts = Keyword.put(opts, :data_received, params)

    # what the activity leads us to fetch (the post it boosts, likes, quotes or replies to) is fetched signed as a local actor it is for: the owner of the inbox it came to, one it is addressed to, or a follower of its sender
    {inbox_owner, opts} = Keyword.pop(opts, :inbox_owner)

    opts =
      case ActivityPub.Utils.delivered_to(params, inbox_owner) do
        [] -> opts
        addressed_to -> Keyword.put(opts, :addressed_to, addressed_to)
      end

    forwarding = Forwarder.recipients(params, opts)

    result = ActivityPub.Federator.Transformer.handle_incoming(params, opts)

    Forwarder.maybe_forward(params, result, forwarding)
    describe_not_found(result, params)
  end

  # a `:not_found` says nothing of what was not found, so the job is cancelled with what the activity was looking for as the detail of the code
  defp describe_not_found(result, params)
       when result in [{:error, :not_found}, {:error, {:remote_error, :not_found}}] do
    {:cancel, {:not_found, "the #{params["type"]} #{params["id"]}#{refers_to(params)}"}}
  end

  defp describe_not_found(result, _params), do: result

  # an `Undo` is of an activity, which refers to the object that is looked for
  defp refers_to(%{"type" => "Undo", "object" => %{"object" => object}}), do: refers_to(object)
  defp refers_to(%{"object" => object}), do: refers_to(object)
  defp refers_to(object) when is_binary(object), do: " refers to #{object}"
  defp refers_to(%{"id" => id}) when is_binary(id), do: " refers to #{id}"
  defp refers_to(_), do: ""

  # the job argument is only the signer's id, kept as it is so jobs queued before the mark existed still run
  defp signed_by_http_signature(signer) when is_binary(signer),
    do: [authenticated: :http_signature, signed_by: signer]

  defp signed_by_http_signature(_), do: []

  @doc """
  Handles unsigned or unverified incoming AP docs.

  Attempts an integrity proof first, then HTTP signature re-validation, then
  Linked Data Signature verification, then falls back to refetching the
  activity from source.

  `job`, the Oban job handling it, is where what is worth a look about its signatures is noted (see the moduledoc).
  """
  def maybe_process_unsigned(headers, params, job \\ nil) do
    case IntegrityProofs.check(params) do
      {:valid, controller} ->
        # the proof names who made the document, just as a verified HTTP signature names who sent it, so it stands as the author of one that names none (e.g. relay-forwarded)
        Untangle.info("Valid integrity proof from #{controller}, processing activity")

        handle_received(
          params,
          [from_inbox: true, authenticated: :integrity_proof, signed_by: controller],
          job
        )
        |> reachable_if_ok(params)

      {:none, :no_proof} ->
        maybe_process_unsigned_cascade(headers, params, false, [], job)

      # one that does not hold, cannot be checked, or does not stand for this activity (on an object of someone else, in an envelope adding to it)
      {_invalid_unverifiable_or_none, reason} = result ->
        Untangle.warn(
          reason,
          "Integrity proof did not verify, falling back to the other ways to authenticate"
        )

        Worker.note(job, :signature, result)

        maybe_process_unsigned_cascade(
          headers,
          params,
          ActivityPub.Safety.broken_signature?(result),
          [result],
          job
        )
    end
  end

  # `invalid?`: a signature did not hold (here a proof in the body; then the actor's HTTP signature, or an LD signature), which decides which config says whether it can be accepted anyway at the end (`accept_anyway?/1`). `reasons`: what was found about its signatures so far, latest first, for a refusal to name
  defp maybe_process_unsigned_cascade(headers, params, invalid?, reasons, job) do
    actor = Object.actor_id_from_data(params)
    signer = http_signer(headers)
    signed? = is_binary(signer) and is_binary(actor)

    fetch_fresh_public_key? =
      if signed? do
        # the signature's key has to BELONG to the actor: containing the actor's id as text is not that (an account whose id merely names the actor's would pass)
        if signer == actor do
          Untangle.warn(
            "HTTP signature validation failed for #{actor}, will start by re-fetching public key"
          )

          true
        else
          Untangle.warn(
            headers["signature"],
            "HTTP signature actor mismatch (expected it to contain #{actor}), skipping key re-fetch"
          )

          false
        end
      else
        Untangle.warn("No HTTP signature provided, will try LD signature or re-fetch from source")

        false
      end

    if fetch_fresh_public_key? and HTTPSignatures.validate(headers) do
      Untangle.debug("HTTP signature valid after key re-fetch, processing activity")
      handle_received(params, [from_inbox: true], job) |> reachable_if_ok(params)
    else
      # the actor's own HTTP signature, which still fails: a signature that does not hold. One by somebody else (a relay passing it on) says nothing about this actor either way
      {invalid?, reasons} =
        if fetch_fresh_public_key? do
          Untangle.warn("HTTP signature still invalid after key re-fetch")
          {true, [:http_signature_invalid | reasons]}
        else
          {invalid?, reasons}
        end

      # Try Linked Data Signature (RsaSignature2017) embedded in the activity body.
      # This covers relay-forwarded activities and activities from shutting-down servers.
      if LinkedDataSignatures.has_verifiable_signature?(params) do
        case LinkedDataSignatures.verify_document(params) do
          # what the signature covers: `params` without the keys it says nothing about
          {:ok, creator, signed} ->
            if signer_may_vouch_for?(creator, signed) do
              Untangle.info("Valid Linked Data Signature from #{creator}, processing activity")

              # the same error `LinkedDataSignatures.verify/1` gives for it
              if signed != params, do: Worker.note(job, :signature, {:error, :partially_unsigned})

              # an LD signature verifies an identity just as an HTTP signature does, so it can stand
              # as the author of a document that names none (e.g. relay-forwarded)
              handle_received(
                signed,
                [from_inbox: true, authenticated: :ld_signature, signed_by: creator],
                job
              )
              |> reachable_if_ok(signed)
            else
              Untangle.warn(
                creator,
                "Linked Data Signature is not by the activity's actor, so it vouches for nothing"
              )

              # evidence against the document, as a broken proof is
              not_actors = {:ld_signer_not_actor, creator}
              Worker.note(job, :signature, not_actors)
              maybe_process_unsigned_fallback(params, true, [not_actors | reasons], job)
            end

          {:error, reason} = result ->
            Untangle.warn(
              reason,
              "Linked Data Signature verification failed, falling back to activity or object refetch"
            )

            Worker.note(job, :signature, result)

            maybe_process_unsigned_fallback(
              params,
              invalid? or ActivityPub.Safety.broken_signature?(result),
              [result | reasons],
              job
            )
        end
      else
        maybe_process_unsigned_fallback(params, invalid?, reasons, job)
      end
    end
  end

  # A host counts as reachable only once a delivery from it is verified: one nobody signed says nothing about the host it names.
  defp reachable_if_ok({:ok, _} = result, params) do
    ActivityPub.Instances.handle_successful_contact(Object.get_ap_id(params["actor"]))
    result
  end

  defp reachable_if_ok(result, _params), do: result

  # the actor an HTTP signature's key belongs to, mapped as the signature plug maps it (the key id without its fragment and known suffixes), or `nil` when there is none to read
  defp http_signer(headers) do
    # (skips parsing when there is no signature header; `extract_signature/1` would return `{:error, :no_signature}`, which the `else` below also handles)
    with true <- is_binary(headers["signature"]) or is_binary(headers["signature-input"]),
         %{"keyId" => key_id} when is_binary(key_id) <- HTTPSignatures.extract_signature(headers),
         {:ok, actor_id} <- ActivityPub.Safety.Keys.key_id_to_actor_id(key_id) do
      actor_id
    else
      _ -> nil
    end
  end

  # An LD signature vouches for a document only when its signer is the document's actor (as a proof's controller must be its owner): a valid signature by SOMEONE ELSE says nothing about this actor, and without this check anyone could sign an activity naming another. A document naming no actor is the signer's (e.g. relay-forwarded). `Object.actor_id_from_data/1` is what the author of the activity is resolved from, so the two cannot differ.
  defp signer_may_vouch_for?(creator, params) do
    case Object.actor_id_from_data(params) do
      nil -> true
      actor_id -> actor_id == creator
    end
  end

  # Fallback logic for activities without valid HTTP or LD signatures: tries refetching from source, validates follow responses locally, or accepts anyway when the config says so (`accept_anyway?/1`).
  defp maybe_process_unsigned_fallback(params, invalid?, reasons, job) do
    # An Accept that names its Follow by id alone (or by one we never sent) is let through when it comes from an actor we have a Follow pending to and is addressed to the user who sent it: that Follow is what it answers.
    # A Follow written out inside an Accept or Reject is no proof of anything (anyone can write one), so those are verified like any other unsigned activity: by what the origin serves, else by config.
    is_follow_response? = answers_pending_follow?(params)

    if is_follow_response? do
      Untangle.debug(
        "Accept of Follow by id - validating against local Follow activity (URLs are typically unfetchable)"
      )

      handle_received(params, [from_inbox: true], job)
    else
      case refetch_from_origin(params, job) do
        {:ok, object} ->
          # its origin serves it: the host is there
          reachable_if_ok({:ok, object}, params)

        e ->
          if accept_anyway?(invalid?) do
            Untangle.warn(
              e,
              "No valid signature and re-fetch failed, but accepting because the config says so (incoming_signatures #{if invalid?, do: "invalid", else: "unsigned"}: :accept)"
            )

            Worker.note(
              job,
              :signature,
              {:accepted_anyway, if(invalid?, do: :invalid, else: :unsigned)}
            )

            handle_received(params, [from_inbox: true], job)
          else
            reason =
              "Rejecting activity: no valid HTTP or LD signature#{because(reasons)}, and re-fetch from source failed (#{inspect(e, limit: 5, printable_limit: 200)})"

            Untangle.error(
              e,
              reason
            )

            {:cancel, reason}
          end
      end
    end
  end

  # only an Accept naming its Follow by id: one with a Follow written out has to be verified at its origin
  defp answers_pending_follow?(
         %{"type" => "Accept", "actor" => actor, "object" => object} = params
       )
       when is_binary(object),
       do: match?(%Object{}, Object.get_pending_follow(actor, params["to"]))

  defp answers_pending_follow?(_params), do: false

  # unsigned and invalid are told apart: accepting what nobody signed is not accepting what a signature says is not what was signed
  defp accept_anyway?(true = _invalid?), do: ActivityPub.Safety.accept_invalid?()
  defp accept_anyway?(false = _invalid?), do: ActivityPub.Safety.accept_unsigned?()

  # the copy its origin serves, in place of the one delivered to us
  defp refetch_from_origin(params, job) do
    is_deleted? =
      Untangle.debug(
        is_in(params["type"], ["Delete", "Tombstone"]) or
          (is_map(params["object"]) and is_in(params["object"]["type"], ["Tombstone"])),
        "is_deleted?"
      )

    with id when is_binary(id) <- params["id"],
         {:ok, object} <-
           Fetcher.fetch_fresh_object_from_id(
             id,
             [return_tombstones: is_deleted?] ++ retrying(job)
           ) do
      Untangle.debug(object, "Activity verified by re-fetching from source")
      {:ok, object}
    end
  end

  defp refetch_or_cancel(params, why, job) do
    case refetch_from_origin(params, job) do
      {:ok, object} ->
        {:ok, object}

      e ->
        reason = "Rejecting activity: #{why}, and re-fetch from source failed"
        Untangle.error(e, reason)
        {:cancel, reason}
    end
  end
end
