defmodule ActivityPub.RSVPBuildersTest do
  @moduledoc """
  The activities an answer to an event is made of: `TentativeAccept` ("interested"), `Join`/`Leave` addressed to the organiser rather than a group, and a generic `Undo` of an earlier answer.
  """
  use ActivityPub.DataCase, async: false

  import ActivityPub.Factory

  alias ActivityPub.Object

  @organiser_id "https://events.example/actors/organiser"

  defp event do
    insert(:note,
      data: %{"type" => "Event", "name" => "A gathering", "attributedTo" => @organiser_id}
    )
  end

  test "tentative_accept of an Event is addressed to the organiser and names the event" do
    actor = insert(:actor)
    event = event()

    assert {:ok, activity} =
             ActivityPub.tentative_accept(%{
               actor: actor,
               object: event,
               to: [@organiser_id]
             })

    assert %{
             "type" => "TentativeAccept",
             "actor" => actor_id,
             "object" => object,
             "to" => [@organiser_id]
           } = activity.data

    assert actor_id == actor.data["id"]
    assert object == event.data["id"]
    refute Map.has_key?(activity.data, "cc")

    assert {:ok, %Object{data: %{"type" => "TentativeAccept"}}} =
             Object.get_cached(ap_id: activity.data["id"])
  end

  test "tentative_accept of an Invite answers it by its id, with cc kept" do
    actor = insert(:actor)
    invite_id = "https://hubzilla.example/item/invite-1"

    assert {:ok, activity} =
             ActivityPub.tentative_accept(%{
               actor: actor,
               object: invite_id,
               to: [@organiser_id],
               cc: ["https://hubzilla.example/actors/other"]
             })

    assert %{
             "type" => "TentativeAccept",
             "object" => ^invite_id,
             "to" => [@organiser_id],
             "cc" => ["https://hubzilla.example/actors/other"]
           } = activity.data
  end

  test "leave addressed to the organiser names the event, and a group still gets the default" do
    actor = insert(:actor)
    event = event()
    group = insert(:actor, type: "Group")

    assert {:ok, leave} =
             ActivityPub.leave(%{actor: actor, object: event, to: [@organiser_id]})

    assert %{"type" => "Leave", "to" => [@organiser_id]} = leave.data
    assert leave.data["object"] == event.data["id"]

    assert {:ok, group_leave} = ActivityPub.leave(%{actor: actor, object: group})
    assert group_leave.data["to"] == [group.data["id"]]
  end

  # what is sent to each inbox, as the publisher builds it from the stored activity
  defp sent_to(actor, activity) do
    {:ok, sender} = ActivityPub.Actor.get_cached(ap_id: actor.data["id"])

    sender
    |> ActivityPub.Federator.APPublisher.prepare_publish_params(activity)
    |> Enum.map(&{&1.inbox, Jason.decode!(&1.json)})
  end

  test "invite of an Event goes to the invitee alone, with the Event's data inside" do
    actor = insert(:actor)
    event = event()
    invitee = insert(:actor, ap_id: "https://other.example/actors/guest")

    assert {:ok, invite} =
             ActivityPub.invite(%{actor: actor, object: event, to: [invitee.data["id"]]})

    assert %{"type" => "Invite", "to" => [invitee_id]} = invite.data
    assert invitee_id == invitee.data["id"]
    assert invite.data["actor"] == actor.data["id"]
    assert invite.data["object"] == event.data["id"]
    refute Map.has_key?(invite.data, "cc")

    assert {:ok, %Object{data: %{"type" => "Invite"}}} =
             Object.get_cached(ap_id: invite.data["id"])

    assert [{_inbox, %{"type" => "Invite", "object" => embedded}}] = sent_to(actor, invite)
    assert %{"type" => "Event", "name" => "A gathering"} = embedded
    assert embedded["id"] == event.data["id"]
  end

  test "invite takes the Event by its id too, and keeps cc" do
    actor = insert(:actor)
    event = event()
    invitee = insert(:actor, ap_id: "https://other.example/actors/guest")
    other_id = "https://other.example/actors/other"

    assert {:ok, invite} =
             ActivityPub.invite(%{
               actor: actor,
               object: event.data["id"],
               to: [invitee.data["id"]],
               cc: [other_id]
             })

    assert %{"type" => "Invite", "cc" => [^other_id]} = invite.data
    assert invite.data["object"] == event.data["id"]

    assert [{_inbox, %{"type" => "Invite", "object" => %{"type" => "Event"} = embedded}} | _] =
             sent_to(actor, invite)

    assert embedded["id"] == event.data["id"]
  end

  test "undo of a Join embeds the Join and goes where it went" do
    actor = insert(:actor)
    event = event()

    assert {:ok, join} = ActivityPub.join(%{actor: actor, object: event, to: [@organiser_id]})

    assert {:ok, undo} = ActivityPub.undo(%{actor: actor, object: join})

    assert %{"type" => "Undo", "object" => %{"type" => "Join"} = undone, "to" => [@organiser_id]} =
             undo.data

    assert undone["id"] == join.data["id"]
    assert undone["object"] == event.data["id"]
    assert undo.data["actor"] == actor.data["id"]
  end

  test "undo takes the undone activity by id too, and an explicit to" do
    actor = insert(:actor)
    event = event()

    assert {:ok, join} = ActivityPub.join(%{actor: actor, object: event, to: [@organiser_id]})

    assert {:ok, undo} =
             ActivityPub.undo(%{
               actor: actor,
               object: join.data["id"],
               to: ["https://events.example/actors/other"]
             })

    assert %{
             "type" => "Undo",
             "object" => %{"id" => id},
             "to" => ["https://events.example/actors/other"]
           } =
             undo.data

    assert id == join.data["id"]
  end
end
