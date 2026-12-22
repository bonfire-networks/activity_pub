defmodule ActivityPub.AttributedToReadersTest do
  @moduledoc "What reads `attributedTo` for one author reads the vouched one (`actor`), when a remote object keeps a list there, or names a group there and a member as its `actor`."
  use ActivityPub.DataCase, async: false

  import ActivityPub.Factory

  alias ActivityPub.Federator.Transformer
  alias ActivityPub.Object

  @public "https://www.w3.org/ns/activitystreams#Public"
  @other "https://other.example/users/other"

  setup do
    # nothing named here has to resolve beyond the author, who is cached below
    Tesla.Mock.mock(fn %{method: :get} -> %Tesla.Env{status: 404, body: ""} end)

    n = System.unique_integer([:positive])
    author = "https://author-#{n}.example/users/author"
    actor(ap_id: author)

    %{n: n, author: author}
  end

  # a note from `author`, kept with the `attributedTo` given, as delivered by them unless other `opts`
  defp received_note(author, n, fields, opts \\ nil) do
    note_id = "#{author}/notes/#{n}"

    assert {:ok, _} =
             Transformer.handle_incoming(
               %{
                 "@context" => "https://www.w3.org/ns/activitystreams",
                 "id" => "#{author}/activities/#{n}",
                 "type" => "Create",
                 "actor" => author,
                 "to" => [@public],
                 "object" =>
                   Map.merge(
                     %{
                       "id" => note_id,
                       "type" => "Note",
                       "content" => "<p>by several</p>",
                       "to" => [@public]
                     },
                     fields
                   )
               },
               opts || [from_inbox: true, authenticated: :http_signature, signed_by: author]
             )

    {:ok, note} = Object.get_cached(ap_id: note_id)
    note
  end

  defp listed_note(author, n),
    do: received_note(author, n, %{"attributedTo" => [@other, author]})

  test "control: the stored note keeps the list, with the author first and as its `actor`", %{
    author: author,
    n: n
  } do
    assert %{"actor" => ^author, "attributedTo" => [^author, @other]} =
             listed_note(author, n).data
  end

  test "deleting it is the author's `Delete`", %{author: author, n: n} do
    assert {:ok, %{data: %{"actor" => ^author}}} =
             ActivityPub.delete(listed_note(author, n), false)
  end

  test "deleting a group's note is its member's `Delete`, as they posted it", %{
    author: author,
    n: n
  } do
    group = "#{author}/group"

    # not as a delivery, where an object owned by someone other than the sender has to be fetched from its origin
    note = received_note(author, n, %{"attributedTo" => group, "actor" => author}, [])

    assert %{"actor" => ^author, "attributedTo" => ^group} = note.data
    assert {:ok, %{data: %{"actor" => ^author}}} = ActivityPub.delete(note, false)
  end

  # a signed `Delete` from the vouched author, with their origin unreachable, so nothing can confirm it there
  for {kept, fields} <- [
        {"a list", quote(do: %{"attributedTo" => [@other, var!(author)]})},
        {"a group",
         quote(do: %{"attributedTo" => "#{var!(author)}/group", "actor" => var!(author)})}
      ] do
    test "the author's signed `Delete` of a note kept with #{kept} needs no word from the origin",
         %{author: author, n: n} do
      note = received_note(author, n, unquote(fields), [])
      test_pid = self()

      Tesla.Mock.mock(fn %{method: :get, url: url} ->
        send(test_pid, {:fetched, url})
        {:error, :nxdomain}
      end)

      assert {:ok, _} =
               Transformer.handle_incoming(
                 %{
                   "@context" => "https://www.w3.org/ns/activitystreams",
                   "id" => "#{author}/activities/delete-#{n}",
                   "type" => "Delete",
                   "actor" => author,
                   "to" => [@public],
                   "object" => note.data["id"]
                 },
                 from_inbox: true,
                 authenticated: :http_signature,
                 signed_by: author
               )

      note_id = note.data["id"]
      refute_received {:fetched, ^note_id}
    end
  end

  test "a like of it goes to the author", %{author: author, n: n} do
    {:ok, liker} = ActivityPub.Actor.get_cached(pointer: local_actor().user)

    assert {:ok, %{data: %{"to" => [^author]}}} =
             ActivityPub.like(%{actor: liker, object: listed_note(author, n)})
  end

  test "a boost of it names the author", %{author: author, n: n} do
    {:ok, booster} = ActivityPub.Actor.get_cached(pointer: local_actor().user)

    assert {:ok, %{data: %{"cc" => cc}}} =
             ActivityPub.announce(%{actor: booster, object: listed_note(author, n)})

    assert author in cc
    refute Enum.any?(cc, &is_list/1)
  end

  test "a request to quote it goes to the author", %{author: author, n: n} do
    {:ok, quoter} = ActivityPub.Actor.get_cached(pointer: local_actor().user)
    instrument = %{"id" => "#{quoter.ap_id}/notes/#{n}", "type" => "Note"}

    assert {:ok, %{data: %{"to" => [^author]}}} =
             ActivityPub.quote_request(%{
               actor: quoter,
               object: listed_note(author, n),
               instrument: instrument
             })
  end

  test "a collection with a list is owned by its first entry", %{author: author} do
    assert author ==
             ActivityPub.collection_owner_ap_id(%{
               "type" => "Collection",
               "attributedTo" => [author, @other]
             })
  end

  test "a document with no id and a list is given the same id each time it arrives", %{
    author: author
  } do
    note = %{
      "@context" => "https://www.w3.org/ns/activitystreams",
      "type" => "Note",
      "attributedTo" => [author, @other],
      "content" => "<p>no id</p>",
      "to" => [@public]
    }

    assert {:ok, first} = Transformer.handle_incoming(note)
    assert {:ok, again} = Transformer.handle_incoming(note)
    assert first.data["id"] == again.data["id"]
  end
end
