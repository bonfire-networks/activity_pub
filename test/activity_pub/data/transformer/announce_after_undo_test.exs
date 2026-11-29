defmodule ActivityPub.Federator.Transformer.AnnounceAfterUndoTest do
  @moduledoc """
  An `Announce` or `Like` its actor has undone stays undone: the same activity delivered again (a replay, or a copy relayed late) doesn't bring it back. A new one, with an id of its own, counts again.
  """
  use ActivityPub.DataCase, async: false

  alias ActivityPub.Object
  alias ActivityPub.Actor
  alias ActivityPub.Federator.Transformer

  import ActivityPub.Factory

  setup_all do
    Tesla.Mock.mock_global(fn env -> HttpRequestMock.request(env) end)
    :ok
  end

  setup do
    actor = local_actor()
    {:ok, note_actor} = Actor.get_cached(username: actor.username)
    note_activity = insert(:note_activity, %{actor: note_actor})
    note_id = Object.get_ap_id(note_activity.data["object"])

    %{note_id: note_id}
  end

  # `activity` as received, then its Undo
  defp receive_then_undo(activity) do
    {:ok, _} = Transformer.handle_incoming(activity)

    {:ok, _} =
      Transformer.handle_incoming(%{
        "@context" => "https://www.w3.org/ns/activitystreams",
        "id" => activity["id"] <> "/undo",
        "type" => "Undo",
        "actor" => activity["actor"],
        "object" => activity
      })

    activity
  end

  describe "an Announce" do
    setup %{note_id: note_id} do
      announcer = insert(:actor)

      announce =
        file("fixtures/mastodon/mastodon-announce.json")
        |> Jason.decode!()
        |> Map.put(
          "id",
          announcer.data["id"] <> "/statuses/#{System.unique_integer([:positive])}/activity"
        )
        |> Map.put("actor", announcer.data["id"])
        |> Map.put("object", note_id)
        |> receive_then_undo()

      %{announce: announce, announcer: announcer, note: %{data: %{"id" => note_id}}}
    end

    test "the undo took the boost away", %{announcer: announcer, note: note} do
      refute Object.get_existing_announce(announcer.data["id"], note)
    end

    test "the same Announce delivered again doesn't bring it back", %{
      announce: announce,
      announcer: announcer,
      note: note
    } do
      Transformer.handle_incoming(announce)

      refute Object.get_existing_announce(announcer.data["id"], note),
             "an undone Announce was stored again when it was delivered again"
    end

    test "a new boost of the same note, with its own id, is stored", %{
      announce: announce,
      announcer: announcer,
      note: note
    } do
      reboost = Map.put(announce, "id", announce["id"] <> "-again")

      assert {:ok, _} = Transformer.handle_incoming(reboost)
      assert %Object{} = Object.get_existing_announce(announcer.data["id"], note)
    end
  end

  describe "a Like" do
    setup %{note_id: note_id} do
      liker = insert(:actor)

      like =
        file("fixtures/mastodon/mastodon-like.json")
        |> Jason.decode!()
        |> Map.put("id", liker.data["id"] <> "#likes/#{System.unique_integer([:positive])}")
        |> Map.put("actor", liker.data["id"])
        |> Map.put("object", note_id)
        |> receive_then_undo()

      %{like: like, liker: liker, note_id: note_id}
    end

    test "the undo took the like away", %{liker: liker, note_id: note_id} do
      assert [] = Object.get_existing_likes(liker.data["id"], note_id)
    end

    test "the same Like delivered again doesn't bring it back", %{
      like: like,
      liker: liker,
      note_id: note_id
    } do
      Transformer.handle_incoming(like)

      assert [] = Object.get_existing_likes(liker.data["id"], note_id),
             "an undone Like was stored again when it was delivered again"
    end

    test "a new like of the same note, with its own id, is stored", %{
      like: like,
      liker: liker,
      note_id: note_id
    } do
      assert {:ok, _} = Transformer.handle_incoming(Map.put(like, "id", like["id"] <> "-again"))
      assert [%Object{}] = Object.get_existing_likes(liker.data["id"], note_id)
    end
  end
end
