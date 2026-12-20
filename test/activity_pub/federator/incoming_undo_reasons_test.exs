defmodule ActivityPub.Federator.IncomingUndoReasonsTest do
  @moduledoc """
  An incoming `Undo` that has nothing to undo, or that is not one we act on, is cancelled with a reason that says so, rather than being retried with a bare value or an inspected tuple as its error.
  """
  use ActivityPub.DataCase, async: false

  import ActivityPub.Factory

  alias ActivityPub.Federator.Workers.ReceiverWorker

  @public "https://www.w3.org/ns/activitystreams#Public"

  setup do
    n = System.unique_integer([:positive])
    remote_id = "https://undoer-#{n}.example/users/undoer"
    actor(ap_id: remote_id)
    Tesla.Mock.mock(fn %{method: :get} -> %Tesla.Env{status: 404, body: ""} end)
    %{n: n, remote_id: remote_id}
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

  defp undo_of_block(%{n: n, remote_id: remote_id}, blocked_id) do
    %{
      "@context" => "https://www.w3.org/ns/activitystreams",
      "id" => "#{remote_id}/undos/#{n}",
      "type" => "Undo",
      "actor" => remote_id,
      "to" => [@public],
      "object" => %{
        "id" => "#{remote_id}/blocks/#{n}",
        "type" => "Block",
        "actor" => remote_id,
        "object" => blocked_id
      }
    }
  end

  test "an Undo of a Block we never stored is cancelled, saying there is nothing to undo",
       context do
    local = local_actor()
    {:ok, local} = ActivityPub.Actor.get_cached(username: local.username)

    assert {:cancel, :nothing_to_undo} =
             ReceiverWorker.perform(job(undo_of_block(context, local.ap_id)))
  end

  test "an Undo of a Block of someone who is not ours is cancelled, saying so", context do
    other_id = "https://blocked-#{context.n}.example/users/blocked"
    actor(ap_id: other_id)

    assert {:cancel, reason} = ReceiverWorker.perform(job(undo_of_block(context, other_id)))
    assert reason =~ "not ours"
  end

  test "an Undo of a Delete that we never received is cancelled, saying so", %{
    n: n,
    remote_id: remote_id
  } do
    undo = %{
      "@context" => "https://www.w3.org/ns/activitystreams",
      "id" => "#{remote_id}/undos/#{n}",
      "type" => "Undo",
      "actor" => remote_id,
      "to" => [@public],
      "object" => %{
        "id" => "#{remote_id}#delete",
        "type" => "Delete",
        "actor" => remote_id,
        "object" => remote_id
      }
    }

    assert {:cancel, reason} = ReceiverWorker.perform(job(undo))
    assert reason =~ "Delete"
    assert reason =~ "received"
  end
end
