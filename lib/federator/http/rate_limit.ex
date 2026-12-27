defmodule ActivityPub.Federator.HTTP.RateLimit do
  @moduledoc """
  Rate limit middleware for Tesla using Hammer 7.

  Over the limit, a job waits and goes on, but only if its work runs in `ActivityPub.Federator.Worker.run_job/2` (as that of the federation workers does). Anywhere else the request is refused with `{:error, :rate_limited}`, so a job of another worker that makes requests without it fails.

  Based on `TeslaExtra.RateLimit` and `TeslaExtra.RetryAfter`
  """

  @behaviour Tesla.Middleware

  import Untangle
  alias ActivityPub.Config

  @doc """
  How long to snooze an Oban job for, in SECONDS, given Hammer's retry-after in milliseconds.

  Capped at one rate-limit window, since waiting longer than the window cannot help. Its own function because `call/3` is compiled out under `:test`, and this is the arithmetic worth pinning: `{:snooze, n}` takes seconds while Hammer answers in milliseconds, and multiplying instead of dividing postponed a rate-limited delivery by up to 115 days.
  """
  def snooze_seconds(retry_after_ms, scale_ms) do
    min(retry_after_ms, scale_ms)
    |> div(1000)
    |> max(1)
  end

  @impl Tesla.Middleware
  if Mix.env() == :test and System.get_env("ENABLE_RATE_LIMIT") != "yes" do
    def call(env, next, _opts), do: Tesla.run(env, next)
  else
    def call(env, next, opts) do
      scale_ms =
        Keyword.get(opts, :scale_ms) ||
          Config.get([ActivityPub.Federator.HTTP.RateLimit, :scale_ms], 10_000)

      limit =
        Keyword.get(opts, :limit) ||
          Config.get([ActivityPub.Federator.HTTP.RateLimit, :limit], 20)

      host = ActivityPub.Utils.authority(env.url)

      # Use Hammer 7 API via ActivityPub.RateLimit module
      case ActivityPub.RateLimit.hit("http_client:#{host}", scale_ms, limit) do
        {:allow, _count} ->
          Tesla.run(env, next)

        {:deny, retry_after} ->
          if ActivityPub.Federator.Worker.can_snooze?() do
            wait_sec = snooze_seconds(retry_after, scale_ms)
            info(wait_sec, "HTTP client rate limit reached, snoozing (seconds)")

            raise ActivityPub.Federator.HTTP.RateLimitSnooze, wait_sec: wait_sec
          else
            # with no job to reschedule, the request is refused at once and not sent: waiting would hold the caller (often a web request) for the rest of the window, and sending after the wait would break the limit
            info(
              retry_after,
              "HTTP client rate limit reached, refusing the request (retry after ms)"
            )

            {:error, :rate_limited}
          end
      end
    end
  end
end
