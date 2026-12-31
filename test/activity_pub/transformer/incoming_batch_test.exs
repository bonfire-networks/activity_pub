defmodule ActivityPub.Federator.Transformer.IncomingBatchTest do
  @moduledoc """
  A `Create`, `Like`, `Announce`, `Lock` or `Delete` whose `object` is a list (PieFed batches its announces) is handled one element at a time, each of which may fetch and store. So one delivery could make any number of fetches and rows: a batch is capped by what the instance takes of any collection (`[:instance, :federation_incoming_max_items]`), the first ones handled and the rest dropped, and a batch inside a batch only as deep as incoming threads may go (`[:instance, :federation_incoming_max_recursion]`).
  """
  use ActivityPub.DataCase, async: false

  import ActivityPub.Factory
  import Tesla.Mock

  alias ActivityPub.Object
  alias ActivityPub.Federator.Transformer

  setup do
    mock(fn %{method: :get} -> %Tesla.Env{status: 404, body: ""} end)

    n = System.unique_integer([:positive])
    liker = "https://batcher-#{n}.example/users/liker"
    actor(ap_id: liker)

    local = local_actor()
    {:ok, note_actor} = ActivityPub.Actor.get_cached(username: local.username)

    note_ids =
      for _ <- 1..3 do
        insert(:note_activity, %{actor: note_actor}).data["object"] |> Object.get_ap_id()
      end

    %{n: n, liker: liker, note_ids: note_ids}
  end

  defp put_instance_config(key, value) do
    previous = ActivityPub.Config.get([:instance, key])
    ActivityPub.Config.put([:instance, key], value)
    on_exit(fn -> ActivityPub.Config.put([:instance, key], previous) end)
  end

  defp batch(%{liker: liker, n: n}, objects) do
    %{
      "id" => "#{liker}/likes/batch-#{n}-#{System.unique_integer([:positive])}",
      "type" => "Like",
      "actor" => liker,
      "object" => objects
    }
  end

  defp delivered(doc),
    do:
      Transformer.handle_incoming(doc,
        from_inbox: true,
        authenticated: :http_signature,
        signed_by: doc["actor"]
      )

  defp liked?(%{liker: liker}, note_id),
    do: match?(%Object{}, Object.get_existing_like(liker, note_id))

  test "control: a batch within the cap is handled whole", %{note_ids: [a, b, _]} = c do
    put_instance_config(:federation_incoming_max_items, 2)

    delivered(batch(c, [a, b]))

    assert liked?(c, a)
    assert liked?(c, b)
  end

  test "a batch over the cap is handled up to it, and the rest dropped",
       %{note_ids: [a, b, d]} = c do
    put_instance_config(:federation_incoming_max_items, 2)

    delivered(batch(c, [a, b, d]))

    assert liked?(c, a)
    assert liked?(c, b)
    refute liked?(c, d), "handled past the cap"
  end

  # each is stored under the batch's id and its own object's
  defp stored(batch, object_id),
    do: Object.get_uncached(ap_id: "#{batch["id"]}##{URI.encode_www_form(object_id)}")

  test "a Follow, Block, Invite, Offer or type we don't know, of several objects, is handled for each",
       %{note_ids: notes} = c do
    actors = for _ <- 1..2, do: local_actor().data["id"]

    for {type, [one, two]} <- [
          {"Follow", actors},
          {"Block", actors},
          {"Invite", Enum.take(notes, 2)},
          {"Offer", Enum.take(notes, 2)},
          {"Read", Enum.take(notes, 2)},
          {"Zorblify", Enum.take(notes, 2)}
        ] do
      batch = %{batch(c, [one, two]) | "type" => type}
      delivered(batch)

      for id <- [one, two] do
        assert {:ok, %{data: %{"type" => ^type, "object" => object}}} = stored(batch, id),
               "no #{type} of #{id}"

        assert Object.get_ap_id(object) == id
      end
    end
  end

  test "an Undo of several likes undoes each", %{note_ids: [a, b, _]} = c do
    likes = for id <- [a, b], do: batch(c, id)
    for like <- likes, do: delivered(like)
    assert liked?(c, a) and liked?(c, b), "control: both are liked"

    delivered(%{batch(c, likes) | "type" => "Undo"})

    refute liked?(c, a)
    refute liked?(c, b)
  end

  test "a Follow or Block of a `Link` is of the actor it links to", c do
    actor_id = local_actor().data["id"]

    for type <- ["Follow", "Block"] do
      doc = %{batch(c, %{"type" => "Link", "href" => actor_id}) | "type" => type}
      delivered(doc)

      assert {:ok, %{data: %{"type" => ^type, "object" => object}}} =
               Object.get_uncached(ap_id: doc["id"]),
             "no #{type}"

      assert Object.get_ap_id(object) == actor_id
    end
  end

  test "a Move with no object or no target is refused, instead of crashing", c do
    move = %{batch(c, c.liker) | "type" => "Move"}

    assert {:error, _} = delivered(move)
    assert {:error, _} = move |> Map.delete("object") |> Map.put("target", c.liker) |> delivered()
  end

  test "a batch that came with no id is handled for each object", %{note_ids: [a, b, _]} = c do
    delivered(c |> batch([a, b]) |> Map.delete("id"))

    assert liked?(c, a)
    assert liked?(c, b)
  end

  describe "an activity with several types" do
    test "is handled as the first one we support", %{note_ids: [a, b, _]} = c do
      for {types, note} <- [{["Like", "Activity"], a}, {["Zorblify", "Like", "Dislike"], b}] do
        assert {:ok, %{data: %{"type" => "Like"}}} =
                 delivered(%{batch(c, note) | "type" => types})

        assert liked?(c, note)
      end
    end

    test "is handled as one we support that is third in the list", %{note_ids: [a, _, _]} = c do
      delivered(%{batch(c, a) | "type" => ["Zorblify", "Activity", "Like"]})

      assert liked?(c, a)
    end

    test "is batched too, when it has several objects", %{note_ids: [a, b, _]} = c do
      delivered(%{batch(c, [a, b]) | "type" => ["Like", "Activity"]})

      assert liked?(c, a)
      assert liked?(c, b)
    end
  end

  test "a Follow, Block, Invite or Offer of nothing is refused, instead of crashing", c do
    for type <- ["Follow", "Block", "Invite", "Offer"] do
      assert {:error, _} = delivered(%{batch(c, nil) | "type" => type} |> Map.delete("object"))
    end
  end

  test "a batch inside a batch goes no deeper than incoming threads may",
       %{note_ids: [a, b, d]} = c do
    put_instance_config(:federation_incoming_max_recursion, 0)

    delivered(batch(c, [a, [b, d]]))

    assert liked?(c, a), "control: the outer batch is handled"
    refute liked?(c, b), "a nested batch was handled past the recursion limit"
    refute liked?(c, d)
  end
end
