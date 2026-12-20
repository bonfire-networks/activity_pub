defmodule ActivityPub.Federator.UndoUnknownAnnounceTest do
  @moduledoc """
  An `Undo` of an `Announce` or `Like` we never stored (we never received it, or it was already removed) has nothing to take back, and retrying finds nothing again, so the job is cancelled, not retried with an error that carries no reason.
  """
  use ActivityPub.DataCase, async: false

  import ActivityPub.Factory
  import Tesla.Mock

  alias ActivityPub.Object
  alias ActivityPub.Federator.Workers.ReceiverWorker

  @public "https://www.w3.org/ns/activitystreams#Public"

  setup do
    # nothing is served: whatever is needed is stored first
    mock(fn %{method: :get} -> %Tesla.Env{status: 404, body: ""} end)

    n = System.unique_integer([:positive])
    remote_id = "https://undoer-#{n}.example/users/undoer"
    actor(ap_id: remote_id)

    local = local_actor()
    {:ok, note_actor} = ActivityPub.Actor.get_cached(username: local.username)
    note_activity = insert(:note_activity, %{actor: note_actor})

    %{n: n, remote_id: remote_id, note_id: Object.get_ap_id(note_activity.data["object"])}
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

  defp activity(type, %{n: n, remote_id: remote_id, note_id: note_id}) do
    %{
      "@context" => "https://www.w3.org/ns/activitystreams",
      "id" => "#{remote_id}/#{String.downcase(type)}s/#{n}",
      "type" => type,
      "actor" => remote_id,
      "object" => note_id,
      "to" => [@public]
    }
  end

  defp undo(undone, %{remote_id: remote_id}) do
    %{
      "@context" => "https://www.w3.org/ns/activitystreams",
      "id" => "#{undone["id"]}/undo",
      "type" => "Undo",
      "actor" => remote_id,
      "object" => undone,
      "to" => [@public]
    }
  end

  for type <- ["Announce", "Like"] do
    # eg. an old boost undone when its author cleans up, of a post its server no longer serves
    test "an Undo of an #{type} we never stored, of a remote post we can't fetch, is cancelled",
         context do
      gone_post = "https://gone-#{context.n}.example/statuses/1"
      undone = activity(unquote(type), %{context | note_id: gone_post})

      assert {:cancel, _} = ReceiverWorker.perform(job(undo(undone, context)))
    end

    test "control: an Undo of an #{type} we never stored, of a local post, succeeds", context do
      assert {:ok, _} =
               ReceiverWorker.perform(job(undo(activity(unquote(type), context), context)))
    end

    test "control: an Undo of an #{type} we stored succeeds", context do
      undone = activity(unquote(type), context)
      assert {:ok, _} = ReceiverWorker.perform(job(undone))

      assert {:ok, _} = ReceiverWorker.perform(job(undo(undone, context)))
    end
  end
end
