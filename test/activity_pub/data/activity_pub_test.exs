defmodule ActivityPubTest do
  use ActivityPub.DataCase

  # SharedDataCase creates fake actors for this whole test suite, and sets up mock endpoints for them
  use ActivityPub.SharedDataCase
  import ActivityPub.Factory
  import Tesla.Mock
  alias ActivityPub.Actor
  alias ActivityPub.Object
  alias ActivityPub.Utils
  alias ActivityPub.Safety.Keys

  doctest ActivityPub

  describe "create" do
    test "creates a create activity", context do
      actor = context[:actor1]
      context = "blabla"
      object = %{"content" => "content", "type" => "Note"}
      to = ["https://testing.local/users/karen"]

      params = %{
        actor: actor,
        context: context,
        object: object,
        to: to
      }

      assert {:ok, activity} = ActivityPub.create(params)

      assert actor.data["id"] == activity.data["actor"]
      assert Object.get_ap_id(activity.data["object"]) =~ activity.object.data["id"]
    end

    test "it doesn't insert an object with the same ID twice", context do
      actor = cached_or_handle(context[:actor1])
      context = "blabla"
      object = %{"id" => "some_id", "content" => "content", "type" => "Note"}
      to = ["https://testing.local/users/karen"]

      params = %{
        actor: actor,
        context: context,
        object: object,
        to: to
      }

      # First time the function goes through fine and returns a Create activity and new object
      assert {:ok, created} = ActivityPub.create(params)
      assert %{data: %{"type" => "Create"}} = created

      # Second time the function return the same object (in a new create activity)
      assert {:ok, second} = ActivityPub.create(params)
      assert created.object == second.object
    end
  end

  describe "following / unfollowing" do
    test "creates a follow activity", context do
      follower = context[:actor1]
      followed = context[:actor2]

      assert {:ok, activity} = ActivityPub.follow(%{actor: follower, object: followed})
      assert activity.data["type"] == "Follow"
      assert activity.data["actor"] == follower.data["id"]
      assert Object.get_ap_id(activity.data["object"]) =~ followed.data["id"]
    end
  end

  test "creates an undo activity for the last follow", context do
    follower = context[:actor1]
    followed = context[:actor2]

    assert {:ok, follow_activity} = ActivityPub.follow(%{actor: follower, object: followed})
    assert {:ok, activity} = ActivityPub.unfollow(%{actor: follower, object: followed})

    assert activity.data["type"] == "Undo"
    assert activity.data["actor"] == follower.data["id"]

    embedded_object = activity.data["object"]
    assert is_map(embedded_object)
    assert embedded_object["type"] == "Follow"
    assert embedded_object["object"] == followed.data["id"]
    assert embedded_object["id"] == follow_activity.data["id"]
  end

  describe "blocking / unblocking" do
    test "creates a block activity", context do
      blocker = context[:actor1]
      blocked = context[:actor2]

      assert {:ok, activity} = ActivityPub.block(%{actor: blocker, object: blocked})

      assert activity.data["type"] == "Block"
      assert activity.data["actor"] == blocker.data["id"]
      assert Object.get_ap_id(activity.data["object"]) =~ blocked.data["id"]
    end

    # Which follow a block ends, if any, is the adapter's decision and it differs by direction: an adapter may sever the blocked person's follow of the blocker, or the blocker's of them, or neither, and may offer it as a choice. Severing one here took that decision away and made it unrecoverable, since nothing records that the block is what ended the follow, so an `Undo{Block}` could not put it back.
    test "does not end a follow between the two actors", context do
      blocker = context[:actor1]
      blocked = context[:actor2]

      assert {:ok, _} = ActivityPub.follow(%{actor: blocker, object: blocked})

      assert %Object{} =
               Object.fetch_latest_activity(blocker, blocked, "Follow"),
             "control: the follow this test is about must exist before the block"

      assert {:ok, _} = ActivityPub.block(%{actor: blocker, object: blocked})

      assert %Object{} = Object.fetch_latest_activity(blocker, blocked, "Follow"),
             "the follow must survive the block, so that undoing the block can restore the prior state"

      refute Object.fetch_latest_activity(blocker, blocked, "Undo"),
             "and no Undo{Follow} should have been made on the blocker's behalf"
    end

    test "creates an undo activity for the last block", context do
      blocker = context[:actor1]
      blocked = context[:actor2]

      assert {:ok, block_activity} = ActivityPub.block(%{actor: blocker, object: blocked})
      assert {:ok, activity} = ActivityPub.unblock(%{actor: blocker, object: blocked})

      assert activity.data["type"] == "Undo"
      assert activity.data["actor"] == blocker.data["id"]

      embedded_object = activity.data["object"]
      assert is_map(embedded_object)
      assert embedded_object["type"] == "Block"
      assert embedded_object["object"] == blocked.data["id"]
      assert embedded_object["id"] == block_activity.data["id"]
    end
  end

  describe "deletion" do
    test "it creates a delete activity and deletes the original object", context do
      actor =
        context[:actor1]
        |> cached_or_handle()

      context = "blabla"

      object = %{
        "content" => "content",
        "type" => "Note",
        "actor" => actor.data["id"]
      }

      to = ["https://testing.local/users/karen"]

      params = %{
        actor: actor,
        context: context,
        object: object,
        to: to,
        local: false
      }

      assert {:ok, activity} = ActivityPub.create(params)
      object = activity.object
      assert {:ok, delete} = ActivityPub.delete(object, false)

      assert delete.data["type"] == "Delete"
      assert delete.data["actor"] == (object.data["attributedTo"] || object.data["actor"])
      assert Object.get_ap_id(delete.data["object"]) =~ object.data["id"]

      assert Object.get_cached!(id: delete.id) != nil

      assert repo().get(Object, object.id).data["type"] == "Tombstone"
    end

    test "it creates a delete activity for a local actor", context do
      actor = local_actor()
      assert {:ok, actor} = Actor.get_cached(username: actor.username)

      assert {:ok, activity} = ActivityPub.delete(actor, true)

      assert activity.data["type"] == "Delete"
      assert activity.data["actor"] == actor.data["id"]
      assert Object.get_ap_id(activity.data["object"]) =~ actor.data["id"]
    end
  end

  describe "like a private object" do
    #  because creating a private note is not working
    @tag :skip
    test "adds a like activity to the db", context do
      actor = local_actor()
      {:ok, note_actor} = Actor.get_cached(username: actor.username)

      note_activity =
        insert(:note_activity, %{
          actor: note_actor,
          to: ["https://testing.local/users/karen"],
          text: "hello @karen@testing.local"
        })

      assert object =
               Object.normalize(note_activity)
               |> debug("object to like")

      actor = context[:actor1]

      assert {:ok, like_activity} = ActivityPub.like(%{actor: actor, object: object})

      assert like_activity.data["actor"] == actor.data["id"]
      assert like_activity.data["type"] == "Like"
      assert Object.get_ap_id(like_activity.data["object"]) =~ object.data["id"]

      assert like_activity.data["to"] == [
               #  note_activity.data["attributedTo"] || note_activity.data["actor"]
             ]

      assert like_activity.data["cc"] == [
               note_activity.data["attributedTo"] || note_activity.data["actor"]
             ]

      assert like_activity.data["context"] == object.data["context"]

      # Just return the original activity if the user already liked it.
      assert {:ok, same_like_activity} = ActivityPub.like(%{actor: actor, object: object})

      assert like_activity.data == same_like_activity.data
    end
  end

  describe "like a public object" do
    # TODO: if user opts-in for likes to be public
    @tag :todo
    test "adds a public like activity to the db", context do
      actor = local_actor()
      {:ok, note_actor} = Actor.get_cached(username: actor.username)

      note_activity =
        insert(:note_activity, %{
          actor: note_actor,
          to: ["https://www.w3.org/ns/activitystreams#Public"]
        })

      assert object = Object.normalize(note_activity)

      actor = context[:actor1]

      assert {:ok, like_activity} = ActivityPub.like(%{actor: actor, object: object})

      assert like_activity.data["actor"] == actor.data["id"]
      assert like_activity.data["type"] == "Like"
      assert Object.get_ap_id(like_activity.data["object"]) =~ object.data["id"]

      assert like_activity.data["to"] == [
               "https://www.w3.org/ns/activitystreams#Public",
               actor.data["followers"],
               note_activity.data["attributedTo"] || note_activity.data["actor"] ||
                 note_actor.data["id"]
             ]

      assert like_activity.data["cc"] == [
               #  note_activity.data["attributedTo"] || note_activity.data["actor"]
             ]

      assert like_activity.data["context"] == object.data["context"]

      # Just return the original activity if the user already liked it.
      assert {:ok, same_like_activity} = ActivityPub.like(%{actor: actor, object: object})

      assert like_activity.data == same_like_activity.data
    end
  end

  describe "unliking" do
    test "unliking a previously liked object", context do
      actor = local_actor()
      {:ok, note_actor} = Actor.get_cached(username: actor.username)
      note_activity = insert(:note_activity, %{actor: note_actor})
      object = Object.normalize(note_activity)
      actor = context[:actor1]

      # cannot unlike something that hasn't been liked
      assert {:error, :nothing_to_undo} = ActivityPub.unlike(%{actor: actor, object: object})

      assert {:ok, like_activity} = ActivityPub.like(%{actor: actor, object: object})

      assert {:ok, _} = ActivityPub.unlike(%{actor: actor, object: object})

      assert Object.get_cached!(id: like_activity.id) == nil
    end
  end

  describe "an incoming Undo of an activity whose row was pruned" do
    setup context do
      note_actor = local_actor()
      {:ok, note_actor} = Actor.get_cached(username: note_actor.username)
      note_activity = insert(:note_activity, %{actor: note_actor})

      %{object: Object.normalize(note_activity), actor: context[:actor1], other: context[:actor2]}
    end

    defp incoming_undo(actor, undone) do
      [
        incoming_activity: %{
          "id" => "#{actor.data["id"]}/undos/#{System.unique_integer([:positive])}",
          "type" => "Undo",
          "actor" => actor.data["id"],
          "object" => undone
        }
      ]
    end

    test "unlike is still stored", %{actor: actor, object: object} do
      opts = incoming_undo(actor, %{"type" => "Like", "object" => object.data["id"]})

      assert {:ok, %{data: %{"type" => "Undo"}}} =
               ActivityPub.unlike(%{actor: actor, object: object, local: false}, opts)
    end

    test "unannounce is still stored", %{actor: actor, object: object} do
      opts = incoming_undo(actor, %{"type" => "Announce", "object" => object.data["id"]})

      assert {:ok, %{data: %{"type" => "Undo"}}} =
               ActivityPub.unannounce(%{actor: actor, object: object, local: false}, opts)
    end

    test "unfollow still reaches the adapter", %{actor: actor, other: other} do
      opts = incoming_undo(actor, %{"type" => "Follow", "object" => other.data["id"]})

      # the test adapter holds no follow, which is what it answers (`:not_found`, which ends an incoming job rather than retrying it): it was asked, where a local unfollow with no row returns before it
      assert {:error, :not_found} =
               ActivityPub.unfollow(%{actor: actor, object: other, local: false}, opts)
    end

    test "an incoming Undo only deletes the Like of its own actor", %{
      actor: actor,
      other: other,
      object: object
    } do
      assert {:ok, like} = ActivityPub.like(%{actor: actor, object: object})
      opts = incoming_undo(other, %{"type" => "Like", "object" => object.data["id"]})

      assert {:ok, %{data: %{"type" => "Undo"}}} =
               ActivityPub.unlike(%{actor: other, object: object, local: false}, opts)

      assert Object.get_cached!(id: like.id), "another actor's Undo deleted the Like"
    end

    test "a local unlike with no row is still refused", %{actor: actor, object: object} do
      assert {:error, :nothing_to_undo} = ActivityPub.unlike(%{actor: actor, object: object})
    end
  end

  describe "announcing an object" do
    test "adds an announce activity to the db", context do
      note_activity = insert(:note_activity)
      object = Object.normalize(note_activity)
      actor = context[:actor1]

      {:ok, announce_activity} = ActivityPub.announce(%{actor: actor, object: object})

      assert announce_activity.data["to"] == [
               "https://www.w3.org/ns/activitystreams#Public",
               actor.data["followers"]
               # note_activity.data["attributedTo"] ||  note_activity.data["actor"],
             ]

      assert announce_activity.data["cc"] == [
               note_activity.data["attributedTo"] || note_activity.data["actor"]
             ]

      assert Object.get_ap_id(announce_activity.data["object"]) =~ object.data["id"]
      assert announce_activity.data["actor"] == actor.data["id"]
      assert announce_activity.data["context"] == object.data["context"]
    end
  end

  describe "unannouncing an object" do
    test "unannouncing a previously announced object", context do
      note_activity = insert(:note_activity)
      object = Object.normalize(note_activity)
      actor = context[:actor1]

      assert {:ok, announce_activity} = ActivityPub.announce(%{actor: actor, object: object})

      assert {:ok, unannounce_activity} = ActivityPub.unannounce(%{actor: actor, object: object})

      assert unannounce_activity.data["to"] == [
               actor.data["followers"],
               announce_activity.data["actor"],
               "https://www.w3.org/ns/activitystreams#Public"
             ]

      assert unannounce_activity.data["type"] == "Undo"

      assert Object.get_ap_id(unannounce_activity.data["object"]) ==
               Object.get_ap_id(announce_activity.data)

      assert unannounce_activity.data["actor"] == actor.data["id"]

      assert unannounce_activity.data["context"] ==
               announce_activity.data["context"]

      assert Object.get_cached!(id: announce_activity.id) == nil
    end

    test "undoing a followers-only boost is not addressed to Public", context do
      note_activity = insert(:note_activity)
      object = Object.normalize(note_activity)
      actor = context[:actor1]

      assert {:ok, announce_activity} =
               ActivityPub.announce(%{actor: actor, object: object, public: false})

      # control: the boost itself went to followers only
      refute Utils.has_as_public?(
               List.wrap(announce_activity.data["to"]) ++ List.wrap(announce_activity.data["cc"])
             )

      assert {:ok, unannounce_activity} = ActivityPub.unannounce(%{actor: actor, object: object})

      assert actor.data["followers"] in unannounce_activity.data["to"]

      refute Utils.has_as_public?(
               List.wrap(unannounce_activity.data["to"]) ++
                 List.wrap(unannounce_activity.data["cc"])
             )
    end
  end

  describe "hard deleting an object" do
    test "reports success when the row is already gone", context do
      note_activity = insert(:note_activity)
      object = Object.normalize(note_activity)
      actor = context[:actor1]

      assert {:ok, _} = ActivityPub.announce(%{actor: actor, object: object})

      # the struct `unannounce/2` holds when it comes to delete
      assert %Object{} =
               announce_activity = Object.get_existing_announce(actor.data["id"], object)

      assert {:ok, _} = Object.hard_delete(announce_activity)

      # a concurrent delete leaves the caller holding a struct whose row is gone, and the caller still has work left to do after it (`unannounce/2` has yet to tell the adapter to remove the boost)
      assert {:ok, _} = Object.hard_delete(announce_activity)
    end
  end

  describe "update" do
    test "it creates an update activity with the new user data", context do
      actor = local_actor()
      assert {:ok, actor} = Actor.get_cached(username: actor.username)
      actor = Keys.add_public_key(actor)

      actor_data = ActivityPub.Web.ActorView.render("actor.json", %{actor: actor})

      assert {:ok, update} =
               ActivityPub.update(%{
                 actor: actor,
                 to: [actor.data["followers"]],
                 cc: [],
                 object: actor_data
               })

      assert update.data["actor"] == actor.data["id"]
      assert update.data["to"] == [actor.data["followers"]]
      assert embedded_object = update.data["object"]
      assert embedded_object["id"] == actor_data["id"]
      assert embedded_object["type"] == actor_data["type"]
      assert embedded_object["updated"]
      refute Map.has_key?(embedded_object, "update")
    end

    test "it keeps the given published date on the updated object", context do
      actor = local_actor()
      assert {:ok, actor} = Actor.get_cached(username: actor.username)
      actor = Keys.add_public_key(actor)

      actor_data = ActivityPub.Web.ActorView.render("actor.json", %{actor: actor})
      published = "2020-01-01T00:00:00Z"

      assert {:ok, update} =
               ActivityPub.update(%{
                 actor: actor,
                 to: [actor.data["followers"]],
                 cc: [],
                 object: actor_data,
                 published: published
               })

      assert update.data["object"]["published"] == published
      assert update.data["object"]["updated"] != published
    end
  end

  test "it can create a Flag activity", context do
    reporter = context[:actor1]
    target_account = context[:actor1]
    note_activity = insert(:note_activity, %{actor: target_account})
    content = "foobar"

    reporter_ap_id = reporter.data["id"]
    target_ap_id = target_account.data["id"]
    activity_ap_id = note_activity.data["id"]

    assert {:ok, activity} =
             ActivityPub.flag(%{
               actor: reporter,
               account: target_account,
               statuses: [note_activity],
               content: content
             })

    assert %Object{
             data: %{
               "actor" => ^reporter_ap_id,
               "type" => "Flag",
               "content" => ^content,
               "object" => [^target_ap_id, ^activity_ap_id]
             }
           } = activity
  end

  # describe "activity forwarding", context do
  #   test "works" do
  #     group_actor = community()

  #     activity =
  #       insert(:note_activity, %{
  #         data_attrs: %{
  #           "to" => [group_actor.ap_id, "https://www.w3.org/ns/activitystreams#Public"]
  #         }
  #       })

  #     [{:ok, forwarded_activity}] = ActivityPub.maybe_forward_activity(activity)

  #     assert forwarded_activity.data["actor"] == group_actor.ap_id
  #     assert forwarded_activity.data["attributedTo"] == activity.data["actor"]
  #     assert forwarded_activity.Object.get_ap_id(data["object"]) =~ activity.data["object"]
  #   end
  # end
end
