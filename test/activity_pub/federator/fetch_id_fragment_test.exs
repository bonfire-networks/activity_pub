defmodule ActivityPub.Federator.FetchIdFragmentTest do
  @moduledoc """
  The part of an id after `#` is never sent to a server, so asking for `https://host/users/alice#likes/1` gets whatever is at `https://host/users/alice`. That is taken only when it has the very id we asked for, and isn't asked for at all when we already hold it as something else.
  """
  use ActivityPub.DataCase, async: false

  @moduletag :backend

  import ActivityPub.Factory
  import Tesla.Mock

  alias ActivityPub.Federator.Fetcher
  alias ActivityPub.Federator.Transformer
  alias ActivityPub.Object

  setup do
    n = System.unique_integer([:positive])
    %{url: "https://fragments-#{n}.local/users/alice"}
  end

  # serves `document` at `url` (as a server does, which never sees the fragment), and tells the test about each request for it
  defp serve(url, document) do
    test_pid = self()

    mock(fn %{method: :get, url: requested} ->
      if requested |> String.split("#") |> hd() == url do
        send(test_pid, {:requested, url})
        json(document, headers: [{"content-type", "application/activity+json"}])
      else
        %Tesla.Env{status: 404, body: ""}
      end
    end)
  end

  defp person(id, url),
    do: %{
      "id" => id,
      "type" => "Person",
      "preferredUsername" => "alice",
      "inbox" => url <> "/inbox",
      "outbox" => url <> "/outbox"
    }

  test "a document with the very id asked for is taken", %{url: url} do
    id = url <> "#me"
    serve(url, person(id, url))

    assert {:ok, %{"id" => ^id}} = Fetcher.fetch_remote_object_from_id(id)
  end

  test "a document with another id is not taken for the one asked for", %{url: url} do
    serve(url, person(url, url))

    assert {:ok, %{"id" => ^url}} = Fetcher.fetch_remote_object_from_id(url),
           "control: the document is served and taken by its own id"

    assert {:error, :not_found} = Fetcher.fetch_remote_object_from_id(url <> "#likes/1")
  end

  test "nothing is requested when what is at that address is already held under its own id", %{
    url: url
  } do
    serve(url, person(url, url))

    assert {:error, :not_found} = Fetcher.fetch_remote_object_from_id(url <> "#likes/1")
    assert_received {:requested, ^url}, "control: requested while it isn't held"

    assert {:ok, _} = Object.insert(person(url, url), false)

    assert {:error, :not_found} = Fetcher.fetch_remote_object_from_id(url <> "#likes/2")
    refute_received {:requested, ^url}
  end

  describe "a Mastodon like that the author of the liked post relays (FEP-171b)" do
    setup do
      author = insert(:actor)
      liker = insert(:actor)
      author_id = author.data["id"]
      note_id = author_id <> "/item/liked"
      conversation = author_id <> "/conversation/liked"

      assert {:ok, _} =
               Object.insert(
                 %{
                   "type" => "Note",
                   "id" => note_id,
                   "attributedTo" => author_id,
                   "context" => conversation,
                   "content" => "a post of a Hubzilla channel",
                   "to" => ["https://www.w3.org/ns/activitystreams#Public"]
                 },
                 false
               )

      like_id = liker.data["id"] <> "#likes/333028332"

      add = %{
        "type" => "Add",
        "id" => author_id <> "/activity/add-like",
        "actor" => author_id,
        "context" => conversation,
        "target" => %{
          "id" => conversation,
          "type" => "Collection",
          "attributedTo" => author_id
        },
        "to" => [],
        "cc" => [],
        "object" => %{
          "type" => "Like",
          "id" => like_id,
          "actor" => liker.data["id"],
          "object" => note_id
        }
      }

      %{add: add, like_id: like_id, liker: liker}
    end

    test "is refused for good, as its origin has no such like", %{add: add, like_id: like_id} do
      mock(fn %{method: :get} -> %Tesla.Env{status: 404, body: ""} end)

      assert {:error, {:cancel, reason}} = Transformer.handle_incoming(add)
      assert reason =~ "a relayed Like"

      assert {:error, _} = Object.get_cached(ap_id: like_id), "the like must not be stored"
    end

    test "is tried again when its origin fails to answer", %{add: add} do
      # an id with no fragment, so that its origin is asked
      add =
        put_in(
          add,
          ["object", "id"],
          "https://failing-#{System.unique_integer([:positive])}.local/likes/1"
        )

      mock(fn %{method: :get} -> %Tesla.Env{status: 500, body: ""} end)

      assert {:error, reason} = Transformer.handle_incoming(add)
      refute match?({:cancel, _}, reason)
    end
  end
end
