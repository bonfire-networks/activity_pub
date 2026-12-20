defmodule ActivityPub.Federator.AnnounceOfFollowersOnlyTest do
  @moduledoc """
  An incoming `Announce` of a followers-only post is refused, and retrying would be refused again, so the job is cancelled, not retried with an error that carries no reason.
  """
  use ActivityPub.DataCase, async: false

  import ActivityPub.Factory
  import Tesla.Mock

  alias ActivityPub.Federator.Workers.ReceiverWorker

  @public "https://www.w3.org/ns/activitystreams#Public"

  setup do
    # nothing is served: whatever is needed is stored first
    mock(fn %{method: :get} -> %Tesla.Env{status: 404, body: ""} end)

    n = System.unique_integer([:positive])
    remote_id = "https://booster-#{n}.example/users/booster"
    author = actor(ap_id: remote_id)

    %{n: n, remote_id: remote_id, followers: author.data["followers"] || "#{remote_id}/followers"}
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

  defp stored_note(%{remote_id: remote_id}, to) do
    actor = ActivityPub.Actor.get_cached!(ap_id: remote_id)
    note = insert(:note, %{actor: actor, to: to, data: %{"cc" => []}})
    note.data["id"]
  end

  defp announce(%{n: n, remote_id: remote_id}, note_id, to) do
    %{
      "@context" => "https://www.w3.org/ns/activitystreams",
      "id" => "#{remote_id}/statuses/#{n}/activity",
      "type" => "Announce",
      "actor" => remote_id,
      "object" => note_id,
      "to" => to,
      "cc" => [remote_id]
    }
  end

  test "an Announce of a followers-only post is cancelled", context do
    note_id = stored_note(context, [context.followers])

    assert {:cancel, _} =
             ReceiverWorker.perform(job(announce(context, note_id, [context.followers])))
  end

  test "control: an Announce of a public post succeeds", context do
    note_id = stored_note(context, [@public])

    assert {:ok, _} = ReceiverWorker.perform(job(announce(context, note_id, [@public])))
  end
end
