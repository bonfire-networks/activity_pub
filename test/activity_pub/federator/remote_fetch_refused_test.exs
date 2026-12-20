defmodule ActivityPub.Federator.RemoteFetchRefusedTest do
  @moduledoc """
  A remote that refuses our fetch (HTTP 401 or 403) gets one retry, in case the refusal was passing (eg. it held a stale copy of our key), then the job is cancelled with the refusal as its reason. It still shows as failed, with why, but is not retried again or sent to Sentry, which skips cancelled jobs. Other failures keep retrying.
  """
  use ActivityPub.DataCase, async: false
  import Tesla.Mock

  alias ActivityPub.Federator.Workers.RemoteFetcherWorker

  @json_401 ~s({"error":"authentication NOT PASSED for public key"})

  setup do
    mock(fn
      %{url: "https://refusing.local/401-json/" <> _} -> %Tesla.Env{status: 401, body: @json_401}
      %{url: "https://refusing.local/401-empty/" <> _} -> %Tesla.Env{status: 401, body: ""}
      %{url: "https://refusing.local/403-empty/" <> _} -> %Tesla.Env{status: 403, body: ""}
      %{url: "https://refusing.local/500/" <> _} -> %Tesla.Env{status: 500, body: ""}
    end)

    :ok
  end

  # a new url each time, so a failure remembered by `Fetcher.cache_fetch_error/1` doesn't answer the next attempt
  defp job(kind, attempt) do
    %Oban.Job{
      attempt: attempt,
      args: %{
        "op" => "fetch_remote",
        "id" => "https://refusing.local/#{kind}/#{System.unique_integer([:positive])}",
        "repo" => ActivityPub.Utils.repo()
      }
    }
  end

  for kind <- ["401-json", "401-empty", "403-empty"] do
    test "#{kind}: the first attempt is retried, the second is cancelled" do
      assert {:error, _} = RemoteFetcherWorker.perform(job(unquote(kind), 1))
      assert {:cancel, reason} = RemoteFetcherWorker.perform(job(unquote(kind), 2))
      assert reason =~ "refused", "the reason should say why the job stopped, got: #{reason}"
    end
  end

  describe "when a refused fetch is given up" do
    setup do
      test_pid = self()
      handler_id = {__MODULE__, make_ref()}

      :telemetry.attach(
        handler_id,
        [:activity_pub, :fetch, :refused],
        fn _event, _measurements, metadata, _config -> send(test_pid, {:refused, metadata}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)
    end

    test "a 401 saying our signature failed emits an event marked as a signature failure, with the host" do
      assert {:cancel, _} = RemoteFetcherWorker.perform(job("401-json", 2))

      assert_received {:refused,
                       %{host: "refusing.local", signature_failed?: true, reason: reason}}

      assert reason =~ "authentication NOT PASSED"
    end

    for kind <- ["401-empty", "403-empty"] do
      test "#{kind}: the event is not marked as a signature failure" do
        assert {:cancel, _} = RemoteFetcherWorker.perform(job(unquote(kind), 2))

        assert_received {:refused, %{host: "refusing.local", signature_failed?: false}}
      end
    end

    test "control: a first attempt, which is retried, emits nothing" do
      assert {:error, _} = RemoteFetcherWorker.perform(job("401-json", 1))

      refute_received {:refused, _}
    end
  end

  test "a 500 is still retried on a later attempt" do
    assert {:error, _} = RemoteFetcherWorker.perform(job("500", 2))
  end
end
