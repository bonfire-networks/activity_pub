defmodule ActivityPub.Federator.Transformer.AttributedToTest do
  @moduledoc "`attributedTo` is kept as sent, and `actor` holds the one entry we can vouch for: the signer when the object names them, else the first on the host of the object's id."
  use ActivityPub.DataCase, async: true

  alias ActivityPub.Federator.Transformer
  alias ActivityPub.Safety.Containment

  @id "https://a.example/objects/1"
  @a "https://a.example/users/a"
  @b "https://b.example/users/b"
  @group "https://a.example/groups/g"
  @member "https://a.example/users/member"

  defp event(extra), do: Map.merge(%{"id" => @id, "type" => "Event", "name" => "Fête"}, extra)

  defp fixed(extra, opts \\ []), do: extra |> event() |> Transformer.fix_object(opts)

  test "keeps a list, with the signer as `actor`" do
    assert %{"actor" => @a, "attributedTo" => [@a, @b]} =
             fixed(%{"attributedTo" => [@a, @b]}, signed_by: @a)
  end

  test "moves the signer to the front of the list" do
    assert %{"actor" => @a, "attributedTo" => [@a, @b]} =
             fixed(%{"attributedTo" => [@b, @a]}, signed_by: @a)
  end

  test "keeps a group as `attributedTo` when a member signs as its `actor`, without adding them" do
    assert %{"actor" => @member, "attributedTo" => @group} =
             fixed(%{"attributedTo" => @group, "actor" => @member}, signed_by: @member)
  end

  test "with no signer, takes the entry on the host of the object's id, and moves it to the front" do
    assert %{"actor" => @a, "attributedTo" => [@a, @b]} = fixed(%{"attributedTo" => [@b, @a]})
  end

  test "keeps embedded entries as sent, with the verified one's id as `actor`" do
    a = %{"type" => "Person", "id" => @a}
    b = %{"type" => "Person", "id" => @b}

    assert %{"actor" => @a, "attributedTo" => [^a, ^b]} = fixed(%{"attributedTo" => [b, a]})
  end

  test "control: a single `attributedTo` comes out as it was, and is the `actor`" do
    assert %{"actor" => @a, "attributedTo" => @a} = fixed(%{"attributedTo" => @a})
  end

  test "control: an `actor` with no `attributedTo` is copied into it" do
    assert %{"actor" => @a, "attributedTo" => @a} = fixed(%{"actor" => @a})
  end

  test "control: entries all on other hosts than the object's id are refused" do
    other = "https://c.example/users/c"

    refute Containment.contain_origin(@id, fixed(%{"attributedTo" => [@b, other]}))
  end

  describe "who signed an `Announce` of the object says nothing of who made it" do
    setup do
      n = System.unique_integer([:positive])
      author = "https://author-#{n}.example/users/author"
      booster = "https://booster-#{n}.example/users/booster"
      for id <- [author, booster], do: ActivityPub.Factory.actor(ap_id: id)

      %{n: n, author: author, booster: booster}
    end

    # the booster announces the note with it embedded, and its origin serves it
    defp announced(author, booster, n, fields) do
      note_id = "#{author}/notes/#{n}"

      note =
        Map.merge(
          %{
            "@context" => "https://www.w3.org/ns/activitystreams",
            "id" => note_id,
            "type" => "Note",
            "content" => "<p>announced</p>",
            "to" => ["https://www.w3.org/ns/activitystreams#Public"]
          },
          fields
        )

      Tesla.Mock.mock(fn
        %{method: :get, url: ^note_id} ->
          Tesla.Mock.json(note, headers: [{"content-type", "application/activity+json"}])

        %{method: :get} ->
          %Tesla.Env{status: 404, body: ""}
      end)

      assert {:ok, _} =
               Transformer.handle_incoming(
                 %{
                   "@context" => "https://www.w3.org/ns/activitystreams",
                   "id" => "#{booster}/announces/#{n}",
                   "type" => "Announce",
                   "actor" => booster,
                   "to" => ["https://www.w3.org/ns/activitystreams#Public"],
                   "object" => note
                 },
                 from_inbox: true,
                 authenticated: :http_signature,
                 signed_by: booster
               )

      {:ok, %{data: data}} = ActivityPub.Object.get_cached(ap_id: note_id)
      data
    end

    # `activity` as delivered with the booster's signature, then the note it carries as stored
    defp signed_by_booster(activity, booster, note_id) do
      Tesla.Mock.mock(fn %{method: :get} -> %Tesla.Env{status: 404, body: ""} end)

      assert {:ok, _} =
               Transformer.handle_incoming(activity,
                 from_inbox: true,
                 authenticated: :http_signature,
                 signed_by: booster
               )

      {:ok, %{data: data}} = ActivityPub.Object.get_cached(ap_id: note_id)
      data
    end

    defp note_by_both(author, booster, n),
      do: %{
        "id" => "#{author}/notes/#{n}",
        "type" => "Note",
        "attributedTo" => [author, booster],
        "content" => "<p>by both</p>",
        "to" => ["https://www.w3.org/ns/activitystreams#Public"]
      }

    test "nor does who delivered it on its own", %{author: author, booster: booster, n: n} do
      note = note_by_both(author, booster, n)

      assert %{"actor" => ^author} = signed_by_booster(note, booster, note["id"])
    end

    test "nor who signed the delivery of someone else's `Create` of it", %{
      author: author,
      booster: booster,
      n: n
    } do
      note = note_by_both(author, booster, n)

      create = %{
        "id" => "#{author}/activities/#{n}",
        "type" => "Create",
        "actor" => author,
        "to" => ["https://www.w3.org/ns/activitystreams#Public"],
        "object" => note
      }

      data = signed_by_booster(create, booster, note["id"])

      # not authenticated as its owner, so it may be kept by id only, to be fetched from its origin
      refute data["actor"] == booster
    end

    test "when the booster is not in `attributedTo`", %{author: author, booster: booster, n: n} do
      group = "#{author}/group"

      assert %{"actor" => ^group, "attributedTo" => ^group} =
               announced(author, booster, n, %{"attributedTo" => group})
    end

    test "when the booster is in `attributedTo`", %{author: author, booster: booster, n: n} do
      assert %{"actor" => ^author, "attributedTo" => [^author, ^booster]} =
               announced(author, booster, n, %{"attributedTo" => [author, booster]})
    end
  end
end
