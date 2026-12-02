defmodule ActivityPub.Federator.AddressedOnlyTest do
  @moduledoc """
  An activity of a type in `ActivityPub.Config.addressed_only_activity_types/0` (an `Invite` by default, and the `Undo` of one) is delivered to the actors it addresses and never to the followers of its sender, even when it is addressed to the sender's followers too. The list is read when the activity is published.
  """
  use ActivityPub.DataCase, async: false

  import ActivityPub.Factory

  alias ActivityPub.Actor
  alias ActivityPub.Federator.APPublisher
  alias ActivityPub.Federator.Transformer

  setup do
    n = System.unique_integer([:positive])

    {:ok, sender} = Actor.get_cached(username: local_actor().username)

    # on different hosts, so each has an inbox of its own
    invitee = remote_actor("https://invitee-#{n}.example", "invitee")
    follower = remote_actor("https://follower-#{n}.example", "follower")
    assert {:ok, _} = follows(follower, sender)

    event =
      insert(:note,
        data: %{"type" => "Event", "name" => "A gathering", "attributedTo" => sender.ap_id}
      )

    %{sender: sender, invitee: invitee, follower: follower, event: event}
  end

  defp remote_actor(origin, name),
    do: actor(ap_id: "#{origin}/users/#{name}", shared_inbox: "#{origin}/inbox")

  defp follows(follower, followed) do
    Transformer.handle_incoming(
      %{
        "@context" => "https://www.w3.org/ns/activitystreams",
        "id" => "#{follower.ap_id}/follows/#{System.unique_integer([:positive])}",
        "type" => "Follow",
        "actor" => follower.ap_id,
        "object" => followed.data["id"]
      },
      from_inbox: true,
      authenticated: :http_signature,
      signed_by: follower.ap_id
    )
  end

  defp inbox(%{ap_id: id}), do: id <> "/inbox"

  defp inboxes(sender, activity),
    do:
      sender
      |> APPublisher.prepare_publish_params(activity)
      |> Enum.map(& &1.inbox)
      |> Enum.sort()

  # addressed to the sender's followers as well as the invitee: the case where a fan-out could happen
  defp invite!(sender, invitee, event) do
    assert {:ok, invite} =
             ActivityPub.invite(%{
               actor: sender,
               object: event,
               to: [invitee.ap_id, sender.data["followers"]]
             })

    invite
  end

  defp put_addressed_only!(types) do
    previous = Application.get_env(:activity_pub, :instance)

    Application.put_env(
      :activity_pub,
      :instance,
      Keyword.put(previous || [], :addressed_only_activity_types, types)
    )

    on_exit(fn -> Application.put_env(:activity_pub, :instance, previous) end)
  end

  test "an Invite goes to its addressees only", %{
    sender: sender,
    invitee: invitee,
    event: event
  } do
    invite = invite!(sender, invitee, event)

    assert inboxes(sender, invite) == [inbox(invitee)]
  end

  test "the Undo of an Invite goes to its addressees only", %{
    sender: sender,
    invitee: invitee,
    event: event
  } do
    invite = invite!(sender, invitee, event)
    assert {:ok, undo} = ActivityPub.undo(%{actor: sender, object: invite})

    assert inboxes(sender, undo) == [inbox(invitee)]
  end

  test "with Invite taken off the configured list, an Invite also goes to the followers", %{
    sender: sender,
    invitee: invitee,
    follower: follower,
    event: event
  } do
    put_addressed_only!(["Accept", "Reject", "Follow", "Like"])
    invite = invite!(sender, invitee, event)

    assert inboxes(sender, invite) == Enum.sort([inbox(invitee), inbox(follower)])
  end

  test "a type added to the configured list is addressed-only, and so is its Undo", %{
    sender: sender,
    invitee: invitee,
    event: event
  } do
    put_addressed_only!(["Join"])

    assert {:ok, join} =
             ActivityPub.join(%{
               actor: sender,
               object: event,
               to: [invitee.ap_id, sender.data["followers"]]
             })

    assert inboxes(sender, join) == [inbox(invitee)]

    assert {:ok, undo} = ActivityPub.undo(%{actor: sender, object: join})
    assert inboxes(sender, undo) == [inbox(invitee)]
  end
end
