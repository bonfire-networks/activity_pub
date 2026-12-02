defmodule ActivityPub.CreateSkipDeliveryTest do
  @moduledoc """
  `ActivityPub.create/2` with `skip_delivery: true` stores the `Create` and its object, as it does otherwise, but sends it to no one: nothing is queued for publishing. The object is the real one: a later `Update` of it, and a later delivery, reuse it.
  """
  use ActivityPub.DataCase, async: false
  use Oban.Testing, repo: repo()

  import ActivityPub.Factory

  alias ActivityPub.Actor
  alias ActivityPub.Federator.Workers.PublisherWorker
  alias ActivityPub.Object

  setup do
    {:ok, actor} = Actor.get_cached(username: local_actor().username)
    recipient = actor()
    n = System.unique_integer([:positive])

    object = %{
      "id" => "#{actor.data["id"]}/objects/#{n}",
      "type" => "Event",
      "name" => "A gathering",
      "attributedTo" => actor.data["id"],
      "to" => [recipient.data["id"]]
    }

    %{
      actor: actor,
      object: object,
      params: %{
        actor: actor,
        context: "context-#{n}",
        object: object,
        to: [recipient.data["id"]]
      }
    }
  end

  test "without skip_delivery a Create is queued for publishing (control)", %{params: params} do
    assert {:ok, %{data: %{"type" => "Create"}}} = ActivityPub.create(params)

    assert_enqueued(worker: PublisherWorker)
  end

  test "with skip_delivery the Create and its object are stored and nothing is queued", %{
    params: params,
    object: object
  } do
    assert {:ok, %{data: %{"type" => "Create"}} = create} =
             ActivityPub.create(params, skip_delivery: true)

    refute_enqueued(worker: PublisherWorker)

    assert {:ok, %Object{data: %{"type" => "Event"}}} =
             Object.get_cached(ap_id: object["id"])

    assert {:ok, %Object{data: %{"type" => "Create"}}} =
             Object.get_cached(ap_id: create.data["id"])
  end

  test "an Update of the event made later reuses the object stored without delivery", %{
    actor: actor,
    params: params,
    object: object
  } do
    assert {:ok, _create} = ActivityPub.create(params, skip_delivery: true)
    assert {:ok, %Object{id: stored_id}} = Object.get_cached(ap_id: object["id"])

    assert {:ok, %{data: %{"type" => "Update"}}} =
             ActivityPub.update(%{
               actor: actor,
               to: params.to,
               object: Map.put(object, "name", "A better gathering")
             })

    assert {:ok, %Object{id: ^stored_id, data: %{"name" => "A better gathering"}}} =
             Object.get_cached(ap_id: object["id"])
  end
end
