defmodule ActivityPub.Federator.RunJobTest do
  @moduledoc """
  A job that isn't a federation worker but asks other servers for something (eg. an import) does its work through `ActivityPub.Federator.Worker.run_job/2`, so it waits when rate limited and is cancelled when refused, as the federation workers are.
  """
  use ExUnit.Case, async: true

  @moduletag :backend

  alias ActivityPub.Federator.HTTP.RetryAfter
  alias ActivityPub.Federator.Worker

  @job %Oban.Job{args: %{"identifier" => "someone@remote.local"}, attempt: 1, max_attempts: 1}

  # a remote that rate limits us, through the middleware that reads its answer
  defp rate_limited_request do
    [RetryAfter]
    |> Tesla.client(
      {ActivityPub.FunctionAdapter,
       fun: fn env -> {:ok, %{env | status: 429, headers: [{"retry-after", "30"}]}} end}
    )
    |> Tesla.get("https://remote.local/users/someone")
  end

  test "a job that is rate limited waits as long as the remote asked" do
    assert {:snooze, 30} = Worker.run_job(@job, &rate_limited_request/0)
  end

  test "only what runs in the job waits: afterwards a 429 is answered at once again" do
    Worker.run_job(@job, fn -> :ok end)

    assert {:ok, %{status: 429}} = rate_limited_request()
  end

  test "the rest of what federation workers do with requests stays off" do
    Worker.run_job(@job, fn ->
      refute ProcessTree.get(:ap_oban_worker)
      :ok
    end)
  end

  test "a refusal of ours is cancelled with its code" do
    assert {:cancel, :not_allowed} = Worker.run_job(@job, fn -> {:error, :not_allowed} end)
  end

  test "a refusal by the federation rules is cancelled with its reason, also when wrapped in an error" do
    for refusal <- [{:reject, "blocked"}, {:error, {:reject, "blocked"}}] do
      assert {:cancel, {:rejected, "blocked"}} = Worker.run_job(@job, fn -> refusal end)
    end
  end

  test "another failure stays an error" do
    assert {:error, :network_error} = Worker.run_job(@job, fn -> {:error, :network_error} end)
  end
end
