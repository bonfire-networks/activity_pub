defmodule ActivityPub.Federator.IncomingDeleteGoneTest do
  @moduledoc """
  An incoming `Delete` of an object its origin no longer serves is handled the same way whether or not the failed fetch of it is still remembered (`Fetcher.cache_fetch_error/1`), and an actor deleting itself is carried out rather than crashing. A server that fails (5xx) is still retried.
  """
  use ActivityPub.DataCase, async: false

  import ActivityPub.Factory
  import Tesla.Mock

  alias ActivityPub.Object
  alias ActivityPub.Federator.Workers.ReceiverWorker

  @public "https://www.w3.org/ns/activitystreams#Public"

  setup do
    n = System.unique_integer([:positive])
    %{n: n, remote_id: "https://deleter-#{n}.example/users/deleter"}
  end

  defp job(received) do
    %Oban.Job{
      attempt: 1,
      args: %{
        "op" => "incoming_ap_doc",
        "params" => received,
        "repo" => ActivityPub.Utils.repo(),
        "signed_by" => received["actor"]
      }
    }
  end

  defp delete(id, actor, object) do
    %{
      "@context" => "https://www.w3.org/ns/activitystreams",
      "id" => id,
      "type" => "Delete",
      "actor" => actor,
      "object" => object,
      "to" => [@public]
    }
  end

  test "an actor deleting itself, its origin answering 410 with a Tombstone that has no id, is deleted",
       %{remote_id: remote_id} do
    mock(fn %{method: :get, url: ^remote_id} ->
      %Tesla.Env{status: 410, body: ~s({"type": "Tombstone"})}
    end)

    actor(ap_id: remote_id)
    assert {:ok, _} = Object.get_cached(ap_id: remote_id)

    assert {:ok, _} =
             ReceiverWorker.perform(job(delete("#{remote_id}#delete", remote_id, remote_id)))

    refute match?({:ok, _}, Object.get_cached(ap_id: remote_id))
  end

  describe "a Delete of an object we do not hold" do
    setup %{n: n, remote_id: remote_id} do
      # what the failed fetch leaves in the cache is what the second Delete reads
      Process.put(:activity_pub_enable_cache, true)
      actor(ap_id: remote_id)
      %{gone: "https://gone-#{n}.example/statuses/1"}
    end

    for status <- [404, 410] do
      test "whose origin answers #{status} is cancelled or done each time, also while the failed fetch is remembered",
           %{remote_id: remote_id, gone: gone} do
        mock(fn %{method: :get, url: ^gone} ->
          %Tesla.Env{status: unquote(status), body: ""}
        end)

        for i <- 1..2 do
          assert result =
                   ReceiverWorker.perform(
                     job(delete("#{remote_id}/deletes/#{i}", remote_id, gone))
                   )

          assert match?({:cancel, _}, result) or match?({:ok, _}, result) or result == :ok,
                 "attempt #{i} gave #{inspect(result)}"
        end
      end
    end

    test "control: whose origin answers 500 stays an error to retry", %{
      remote_id: remote_id,
      gone: gone
    } do
      mock(fn %{method: :get, url: ^gone} ->
        %Tesla.Env{status: 500, body: ""}
      end)

      for i <- 1..2 do
        assert {:error, _} =
                 ReceiverWorker.perform(job(delete("#{remote_id}/deletes/#{i}", remote_id, gone)))
      end
    end
  end
end
