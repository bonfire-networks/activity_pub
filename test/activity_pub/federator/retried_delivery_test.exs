defmodule ActivityPub.Federator.RetriedDeliveryTest do
  @moduledoc """
  A delivery whose activity we stored, but which the app then failed to handle (eg. something it had to fetch was down), is handed to the app again when its job is retried. The same activity in a new delivery is still a duplicate, and so is one the app has made something of.
  """
  use ActivityPub.DataCase, async: false
  use Repatch.ExUnit

  import ActivityPub.Factory
  import Tesla.Mock

  alias ActivityPub.Federator.Adapter
  alias ActivityPub.Federator.Workers.ReceiverWorker
  alias ActivityPub.Object

  setup do
    test_pid = self()

    Repatch.patch(Adapter.adapter(), :handle_activity, [mode: :shared], fn activity ->
      send(test_pid, {:handed_over, activity.data["id"]})

      if Process.get(:app_fails), do: {:error, :timeout}, else: {:ok, :handled}
    end)

    :ok
  end

  defp remote_activity(type) do
    n = System.unique_integer([:positive])
    sender = actor(ap_id: "https://retried-#{n}.local/users/sender")

    %{
      "@context" => "https://www.w3.org/ns/activitystreams",
      "id" => "#{sender.ap_id}/activities/#{n}",
      "type" => type,
      "actor" => sender.ap_id,
      "to" => ["https://www.w3.org/ns/activitystreams#Public"],
      "object" => object_for(type, sender, n)
    }
  end

  defp object_for(type, _sender, _n) when type in ["Block", "Follow"],
    do: ActivityPub.Utils.ap_id(local_actor())

  defp object_for(type, _sender, _n) when type in ["Like", "Announce"],
    do: insert(:note).data["id"]

  defp object_for("Update", sender, n) do
    note = %{
      "id" => "#{sender.ap_id}/notes/#{n}",
      "type" => "Note",
      "attributedTo" => sender.ap_id,
      "content" => "first",
      "to" => ["https://www.w3.org/ns/activitystreams#Public"]
    }

    {:ok, _} = Object.insert(note, false)
    %{note | "content" => "edited"}
  end

  defp signed_job(activity, attempt) do
    %Oban.Job{
      attempt: attempt,
      args: %{
        "op" => "incoming_ap_doc",
        "params" => activity,
        "repo" => ActivityPub.Utils.repo(),
        "signed_by" => activity["actor"]
      }
    }
  end

  defp unsigned_job(activity, attempt) do
    %Oban.Job{
      attempt: attempt,
      args: %{
        "op" => "incoming_unverified_ap_doc",
        "params" => activity,
        "headers" => %{},
        "repo" => ActivityPub.Utils.repo()
      }
    }
  end

  defp fails_at_first(job, %{"id" => id}) do
    Process.put(:app_fails, true)
    refute match?({:ok, _}, ReceiverWorker.perform(job))
    assert_received {:handed_over, ^id}
    assert {:ok, %Object{}} = Object.get_uncached(ap_id: id)
    Process.put(:app_fails, false)
  end

  for type <- ["Block", "Follow", "Like", "Announce", "Update"] do
    test "a #{type} the app failed to handle is handed to it again on the next attempt" do
      %{"id" => id} = activity = remote_activity(unquote(type))
      fails_at_first(signed_job(activity, 1), activity)

      assert {:ok, _} = ReceiverWorker.perform(signed_job(activity, 2))
      assert_received {:handed_over, ^id}
    end
  end

  test "so is one with no signature, which we take from its origin" do
    %{"id" => id} = activity = remote_activity("Block")

    mock(fn
      %{method: :get, url: ^id} -> json(activity)
      %{method: :get} -> %Tesla.Env{status: 404, body: ""}
    end)

    fails_at_first(unsigned_job(activity, 1), activity)

    assert {:ok, _} = ReceiverWorker.perform(unsigned_job(activity, 2))
    assert_received {:handed_over, ^id}
  end

  test "another delivery of it is a duplicate, on its first attempt" do
    activity = remote_activity("Block")
    fails_at_first(signed_job(activity, 1), activity)

    assert {:cancel, _} = ReceiverWorker.perform(signed_job(activity, 1))
    refute_received {:handed_over, _}
  end

  test "one the app has made something of is not handed over again" do
    %{"id" => id} = activity = remote_activity("Block")
    fails_at_first(signed_job(activity, 1), activity)

    {:ok, stored} = Object.get_uncached(ap_id: id)
    {:ok, _} = Object.update_existing(stored.id, %{pointer_id: local_actor().actor.pointer_id})

    assert {:cancel, _} = ReceiverWorker.perform(signed_job(activity, 2))
    refute_received {:handed_over, _}
  end

  test "another activity that takes the same id is not taken for it" do
    activity = remote_activity("Block")
    fails_at_first(signed_job(activity, 1), activity)

    assert {:cancel, _} =
             ReceiverWorker.perform(signed_job(%{activity | "type" => "Follow"}, 2))

    refute_received {:handed_over, _}
  end
end
