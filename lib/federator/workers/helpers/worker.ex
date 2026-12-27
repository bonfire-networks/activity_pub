defmodule ActivityPub.Federator.Worker do
  @moduledoc """
  What every Oban job that makes federation requests needs: waiting when rate limited, and cancelling what a retry would not change, with the reason for Federation Status to show.

  A federation worker gets it by `use ActivityPub.Federator.Worker, queue: …` and doing its work in `perform_job/1`. A worker of the app that only sometimes asks other servers for something (eg. an import, or the check of a quote) does its work in `run_job/2`. A worker that does neither has its job fail when a host is rate limited, as there is nothing to make it wait.
  """

  import Untangle
  alias ActivityPub.Config

  @doc "Does the job's work. The `perform/1` that `use` defines calls it, and snoozes the job when the work is rate limited."
  @callback perform_job(Oban.Job.t()) :: Oban.Worker.result()

  def worker_args(queue) do
    case Config.get([:oban_queues, :retries, queue], 3) do
      nil -> []
      max_attempts -> [max_attempts: max_attempts]
    end
  end

  @doc """
  Adds a note to the job's `meta["notes"]`, which Federation Status shows with the job whatever its state: something an admin may want to look at though the job went on, e.g. an activity accepted with a signature over part of it only. Kept as `"kind: what"`, `what` inspected unless it is a string.

  One UPDATE of the job's row. Does nothing without a job row (Oban's inline test mode, or a caller with no job).
  """
  def note(%Oban.Job{id: id}, kind, what) when is_integer(id) do
    import Ecto.Query, only: [from: 2]

    text = "#{kind}: #{if is_binary(what), do: what, else: inspect(what)}"

    from(j in Oban.Job,
      where: j.id == ^id,
      update: [
        set: [
          meta:
            fragment(
              "jsonb_set(?, '{notes}', coalesce(? -> 'notes', '[]'::jsonb) || to_jsonb(?::text))",
              j.meta,
              j.meta,
              ^text
            )
        ]
      ]
    )
    |> ActivityPub.Utils.repo().update_all([])
  end

  def note(_no_job, _kind, _what), do: :ok

  @doc """
  What a job is for, from its args: the id of the object it fetches, the id of the activity it receives or sends (which for one of our own can be a local id rather than a URL), or the `identifier` of an import. `nil` when the args name none.

      iex> ActivityPub.Federator.Worker.identifier(%{"op" => "fetch_remote", "id" => "https://example.local/objects/1"})
      "https://example.local/objects/1"
      iex> ActivityPub.Federator.Worker.identifier(%{"op" => "incoming_ap_doc", "params" => %{"id" => "https://example.local/activities/1"}})
      "https://example.local/activities/1"
      iex> ActivityPub.Federator.Worker.identifier(%{"media_id" => "1"})
      nil
  """
  def identifier(%{"identifier" => identifier}), do: identifier
  def identifier(%{"id" => identifier}), do: identifier
  def identifier(%{"activity_id" => identifier}), do: identifier
  def identifier(%{"activity" => %{"id" => identifier}}), do: identifier
  def identifier(%{"params" => %{"id" => identifier}}), do: identifier
  def identifier(_), do: nil

  @doc "A failed fetch that is still remembered (`ActivityPub.Federator.Fetcher.cache_fetch_error/2`) reaches a job as `{:error, {:remote_error, reason}}`: it is read as the fetch gave it (`{:error, reason}`), so that gone from its origin is cancelled and no answer is retried, as when it was fetched now."
  def unwrap_remembered_error({:error, {:remote_error, :not_found}}), do: {:error, :not_found}
  def unwrap_remembered_error({:error, {:remote_error, reason}}), do: {:error, reason}
  def unwrap_remembered_error(result), do: result

  @doc """
  Does the work of an Oban job that makes federation requests (`fun`), and gives Oban the result to go by:

  - rate limited, by the remote (a 429) or by our own limit per host: `{:snooze, seconds}`. Waiting costs no attempt, so it also works for a job with a single one
  - a failure that a retry would not change (eg. we don't federate with the instance, or the object isn't there): `{:cancel, reason}`, which Federation Status shows, and which isn't reported as an error
  - any other failure: `{:error, reason}`, retried if the job has attempts left

  Workers that `use` this module do their `perform_job/1` through it. Any other worker whose work can fetch from other servers should call it in its `perform/1`, or a rate limit fails its job for good.
  """
  def run_job(job, fun) when is_function(fun, 0) do
    could_snooze? = Process.put(:ap_can_snooze, true)

    try do
      fun.()
      |> unwrap_remembered_error()
      |> job_result(job)
    rescue
      e in ActivityPub.Federator.HTTP.RateLimitSnooze ->
        {:snooze, max(e.wait_sec, 1)}
    after
      # a job can run in its caller's process (Oban's inline mode), which has nothing to snooze afterwards
      if could_snooze?,
        do: Process.put(:ap_can_snooze, could_snooze?),
        else: Process.delete(:ap_can_snooze)
    end
  end

  @doc "Whether this runs in a job that waits when rate limited (see `run_job/2`), so the HTTP client raises `RateLimitSnooze` rather than answering that it is rate limited."
  def can_snooze?,
    do: (ProcessTree.get(:ap_can_snooze) || ProcessTree.get(:ap_oban_worker)) == true

  # NOTE possible return values:
  # :ok - the job is successful and marked as completed.
  # {:ok, ignored} - the job is successful, marked as completed, and the return value is ignored.
  # {:cancel, reason} - the job is marked as cancelled for the provided reason and no longer retried.
  # {:error, reason} - the job is marked as retryable for the provided reason, or discarded if it has exhausted all attempts.
  # {:snooze, seconds} - mark the job as scheduled to run again seconds in the future.
  defp job_result(result, job) do
    case result do
      :ok ->
        :ok

      {:cancel, _} = cancel ->
        cancel

      {:snooze, seconds} ->
        {:snooze, seconds}

      {:ok, :skip} ->
        {:cancel, :skip}

      {:ok, :ignore} ->
        {:cancel, :ignore}

      {:ok, _} = ok ->
        ok

      {:error, :skip} ->
        {:cancel, :skip}

      {:error, :ignore} ->
        {:cancel, :ignore}

      # a failure a retry would not change is cancelled with its code, which Federation Status writes out in the viewer's language:
      # - `:already_exists`: the id is stored already (a redelivery), retrying would find the same row
      # - `:not_deleted`: a `Delete` whose object its origin still serves, retrying re-fetches the same answer
      # - `:not_found`: something the activity needs is gone or was never there (eg. the Undo of a boost we never stored, of a post its origin no longer serves)
      # - `:wrong_id_host`, `:not_contained`, `:local_id_claimed`: a fetched document that breaks the rules of where it may come from, which the origin serves again
      # - `:owner_change_not_allowed`: an edit that would hand the object to another owner
      # - `:not_in_also_known_as`: a Move to an account that does not list the origin in `alsoKnownAs`
      # - `:nothing_to_undo`: an Undo of something that was never stored here
      # - `:not_public`: a boost of something not addressed to Public
      # - `:not_allowed`: a fetch the activity needs was refused by our own rules on who we federate with (`ActivityPub.Safety.ORF`), which stay the same on a retry
      # - `:not_permitted`: refused by the app's own permissions (eg. an imported follow of someone the user may not follow)
      {:error, code}
      when code in [
             :already_exists,
             :not_deleted,
             :not_found,
             :wrong_id_host,
             :not_contained,
             :local_id_claimed,
             :owner_change_not_allowed,
             :not_in_also_known_as,
             :nothing_to_undo,
             :not_public,
             :not_allowed,
             :not_permitted
           ] ->
        {:cancel, code}

      # a fetch the activity needs was refused because its host has a private or otherwise reserved address (`ActivityPub.Safety.ORF`). A host that didn't resolve is retried, as that can be passing
      {:error, {:ssrf, :reserved_address}} ->
        {:cancel, :reserved_address}

      # a cancel that a caller on the way wrapped as an error (eg. with `Untangle.error/1`): retrying would get the same refusal
      {:error, {:cancel, _} = cancel} ->
        cancel

      # refused by our federation rules (`ActivityPub.MRF`), as `ActivityPub.insert` cancels it
      {:reject, reason} ->
        {:cancel, {:rejected, reason}}

      {:error, {:reject, reason}} ->
        {:cancel, {:rejected, reason}}

      # the remote refused us (401/403): one retry, in case the refusal was passing (eg. it held a stale copy of our key), then cancelled with the refusal as the reason, and announced as `[:activity_pub, :fetch, :refused]` so the app can report the ones that may be our bug
      {:error, reason} = error ->
        if match?(%{attempt: attempt} when attempt > 1, job) and
             ActivityPub.Federator.Fetcher.refused?(error) do
          # for a job other than a fetch, this is the activity it handles, whose server may not be the one that refused us (eg. a boost of another server's post): the error doesn't say what was fetched
          url = identifier(job.args)

          :telemetry.execute([:activity_pub, :fetch, :refused], %{}, %{
            host: if(is_binary(url), do: URI.parse(url).host || url),
            url: url,
            worker: job.worker,
            reason: reason,
            signature_failed?: ActivityPub.Federator.Fetcher.signature_refused?(error)
          })

          {:cancel, {:remote_refused, inspect(reason)}}
        else
          error
        end

      :skip ->
        {:cancel, :skip}

      :ignore ->
        {:cancel, :ignore}

      {:skip, reason} ->
        {:cancel, {:skip, reason}}

      {:ignore, reason} ->
        {:cancel, {:ignore, reason}}

      other ->
        error(other, "Unexpected return value from perform_job: #{inspect(other)}")
    end
  end

  defmacro __using__(opts) do
    caller_module = __CALLER__.module
    queue = Keyword.fetch!(opts, :queue)
    opts = Keyword.put_new(opts, :max_attempts, 3)

    quote do
      # Note: `max_attempts` is intended to be overridden in `new/2` call
      use Oban.Worker, unquote(opts)
      @behaviour ActivityPub.Federator.Worker
      import Untangle

      @doc """
      Default perform/1 implementation. Calls perform_job/1, handling rate limiting by snoozing the job.
      """
      @impl Oban.Worker
      def perform(job) do
        # Mark this process as an Oban worker for downstream checks
        Process.put(:ap_oban_worker, true)
        # tag for storm attribution (StormRecorder); perform_job refines `action:` per op
        Logger.metadata(caller_class: :oban, queue: unquote(queue))

        ActivityPub.Federator.Worker.run_job(job, fn -> perform_job(job) end)
      end

      def enqueueable(op, params, worker_args \\ []) do
        params = Map.merge(%{"op" => op, "repo" => ActivityPub.Utils.repo()}, params)
        queue_atom = String.to_atom(unquote(queue))

        worker_args =
          worker_args ++
            ActivityPub.Federator.Worker.worker_args(queue_atom)

        unquote(caller_module).new(params, worker_args)
      end

      def enqueue(op, params, worker_args \\ []) do
        changeset = enqueueable(op, params, worker_args || [])
        # Route to the correct Oban instance based on current repo context
        # (e.g. Oban.TestInstance for the test instance database)
        oban_name =
          case ActivityPub.Utils.repo() do
            active_repo when is_atom(active_repo) and not is_nil(active_repo) ->
              configured_repo = ActivityPub.Config.get!(:repo)

              if active_repo != configured_repo and Oban.whereis(Oban.TestInstance) != nil do
                info(
                  "Routing Oban job to Oban.TestInstance (active_repo: #{active_repo}, configured: #{configured_repo})"
                )

                Oban.TestInstance
              else
                info(
                  "Routing Oban job to Oban (active_repo: #{active_repo}, configured: #{configured_repo}, test_instance_running?: #{Oban.whereis(Oban.TestInstance) != nil})"
                )

                Oban
              end

            _ ->
              Oban
          end

        Oban.insert(oban_name, changeset)
      end
    end
  end
end
