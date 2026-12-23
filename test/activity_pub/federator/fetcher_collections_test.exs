defmodule ActivityPub.Federator.FetcherCollectionsTest do
  @moduledoc """
  Tests for fetch_outbox and fetch_thread functions in the Fetcher.
  Pure AP-level tests with no Bonfire dependencies.
  """
  use ActivityPub.DataCase, async: false
  use Oban.Testing, repo: repo()
  use Repatch.ExUnit
  import Tesla.Mock
  import ActivityPub.Factory, only: [local_actor: 0]

  alias ActivityPub.Federator.Fetcher
  alias ActivityPub.Object
  alias ActivityPub.Test.HttpRequestMock

  @karen_ap_id "https://mocked.local/users/karen"
  @outbox_url "https://mocked.local/users/karen/outbox"
  @outbox_ids_url "https://mocked.local/users/karen/outbox_ids"

  setup_all do
    mock_global(fn env -> HttpRequestMock.request(env) end)
    :ok
  end

  describe "fetch_outbox" do
    test "fetches outbox from actor data map" do
      {:ok, entries} =
        Fetcher.fetch_outbox(%{"outbox" => @outbox_url}, fetch_collection: true)

      assert is_list(entries)
      assert length(entries) == 2

      assert Enum.any?(entries, fn
               %Object{data: %{"id" => "https://mocked.local/objects/outbox-note-1"}} -> true
               _ -> false
             end)
    end

    test "fetches outbox with IDs-only entries (no inline objects)" do
      {:ok, entries} =
        Fetcher.fetch_outbox(%{"outbox" => @outbox_ids_url}, fetch_collection: true)

      assert is_list(entries)
      assert length(entries) == 2

      # a bare object URL should be fetched
      assert Enum.any?(entries, fn
               %Object{
                 data: %{
                   "id" => "https://mocked.local/objects/eb3b1181-38cc-4eaf-ba1b-3f5431fa9779"
                 }
               } ->
                 true

               _ ->
                 false
             end)

      # a Create activity wrapping an object ID (not inline) should also be fetched
      assert Enum.any?(entries, fn
               %Object{
                 data: %{
                   "id" => "https://testing.local/objects/d953809b-d968-49c8-aa8f-7545b9480a12"
                 }
               } ->
                 true

               _ ->
                 false
             end)
    end

    test "fetches outbox from actor struct with data" do
      {:ok, actor} = Fetcher.fetch_object_from_id(@karen_ap_id)

      {:ok, entries} =
        Fetcher.fetch_outbox(actor, fetch_collection: true)

      assert is_list(entries)
      assert length(entries) == 2
    end

    test "fetches outbox by pointer lookup" do
      {:ok, actor} = Fetcher.fetch_object_from_id(@karen_ap_id)

      {:ok, entries} =
        Fetcher.fetch_outbox([pointer: actor.id], fetch_collection: true)

      assert is_list(entries)
      assert length(entries) == 2
    end

    test "handles actor without outbox URL" do
      result = Fetcher.fetch_outbox(%{"outbox" => nil}, fetch_collection: true)
      refute match?({:ok, [_ | _]}, result)
    end

    test "async mode queues fetch via Oban" do
      {:ok, _} = Fetcher.fetch_outbox(%{"outbox" => @outbox_url}, fetch_collection: :async)

      assert_enqueued(
        worker: ActivityPub.Federator.Workers.RemoteFetcherWorker,
        args: %{"op" => "fetch_remote", "id" => @outbox_url}
      )
    end
  end

  describe "fetch_thread" do
    test "processes object data with replies and inReplyTo" do
      data = %{
        "id" => "https://mocked.local/objects/outbox-note-2",
        "type" => "Note",
        "inReplyTo" => "https://mocked.local/objects/outbox-note-1",
        "replies" => %{
          "id" => "https://mocked.local/objects/outbox-note-2/replies",
          "type" => "OrderedCollection",
          "totalItems" => 0,
          "first" => "https://mocked.local/objects/outbox-note-2/replies?page=1"
        }
      }

      result = Fetcher.fetch_thread(data, fetch_collection: false)

      assert is_map(result)
      # fix_in_reply_to should have processed inReplyTo
      assert result["inReplyTo"]
    end

    test "fetches thread from object struct" do
      {:ok, note} =
        Fetcher.fetch_object_from_id(
          "https://mocked.local/objects/eb3b1181-38cc-4eaf-ba1b-3f5431fa9779"
        )

      result = Fetcher.fetch_thread(note, fetch_collection: false)
      assert is_map(result)
    end

    test "fetches thread by pointer lookup" do
      {:ok, note} =
        Fetcher.fetch_object_from_id(
          "https://mocked.local/objects/eb3b1181-38cc-4eaf-ba1b-3f5431fa9779"
        )

      result = Fetcher.fetch_thread([pointer: note.id], fetch_collection: false)
      assert is_map(result)
    end

    test "handles object with no replies gracefully" do
      data = %{
        "id" => "https://mocked.local/objects/no-replies",
        "type" => "Note",
        "content" => "A note without replies"
      }

      result = Fetcher.fetch_thread(data, fetch_collection: false)
      assert is_map(result)
      refute Map.has_key?(result, "replies")
    end

    test "returns error for non-existent pointer" do
      result = Fetcher.fetch_thread([pointer: Ecto.UUID.generate()], fetch_collection: false)
      assert {:error, _} = result
    end
  end

  # the collection is read here, and a fetch of each entry is queued, wherever the collection lists its entries: on itself, or on pages it links, as Bonfire serves a group's `narrower`
  describe "fetch_collection with mode: :entries_async" do
    @entries ["https://paged.local/actors/topic-1", "https://paged.local/actors/topic-2"]

    test "queues a fetch of each entry listed on the collection itself" do
      collection = "https://paged.local/collections/inline"

      serve(%{
        collection => ordered_collection(collection, %{"orderedItems" => @entries})
      })

      assert {:ok, _} = Fetcher.fetch_collection(collection, mode: :entries_async)

      for id <- @entries, do: assert_fetch_enqueued(id)
    end

    test "queues a fetch of each entry listed on the page the collection links as `first`" do
      collection = "https://paged.local/collections/linked-first"
      page = "#{collection}?page=1"

      serve(%{
        collection => ordered_collection(collection, %{"first" => page}),
        page => ordered_collection_page(page, collection, %{"orderedItems" => @entries})
      })

      assert {:ok, _} = Fetcher.fetch_collection(collection, mode: :entries_async)

      for id <- @entries, do: assert_fetch_enqueued(id)
    end

    test "queues a fetch of each entry on the `next` page of a `first` page embedded in the collection" do
      [first_entry, next_entry] = @entries
      collection = "https://paged.local/collections/embedded-first"
      next_page = "#{collection}?page=2"

      serve(%{
        collection =>
          ordered_collection(collection, %{
            "first" => %{
              "type" => "OrderedCollectionPage",
              "orderedItems" => [first_entry],
              "next" => next_page
            }
          }),
        next_page =>
          ordered_collection_page(next_page, collection, %{"orderedItems" => [next_entry]})
      })

      assert {:ok, _} = Fetcher.fetch_collection(collection, mode: :entries_async)

      assert_fetch_enqueued(first_entry)
      assert_fetch_enqueued(next_entry)
    end
  end

  # a members-only collection (Mobilizon serves its members only to a signed member) is read as the actor given, never from the copy we hold of what a non-member sees, and `max_items` lifts the cap on how many items are read
  describe "fetch_collection signed as an actor" do
    @members_root "https://members.local/groups/g/members"
    @member_ids for n <- 1..23, do: "https://members.local/actors/m-#{n}"

    setup do
      test = self()
      {:ok, signer} = ActivityPub.Actor.get_cached(username: local_actor().username)
      {:ok, signer} = ActivityPub.Safety.Keys.ensure_keys_present(signer)

      # the non-member shape, as we may hold it from an earlier unsigned read: the count and no items
      {:ok, _} =
        Object.do_insert(%{
          data: %{
            "id" => @members_root,
            "type" => "OrderedCollection",
            "totalItems" => 23
          },
          local: false,
          is_object: true
        })

      pages =
        @member_ids
        |> Enum.chunk_every(10)
        |> Enum.with_index(1)
        |> Map.new(fn {ids, n} ->
          page = %{
            "id" => "#{@members_root}?page=#{n}",
            "type" => "OrderedCollectionPage",
            "partOf" => @members_root,
            "orderedItems" => ids
          }

          {page["id"],
           if(n < 3, do: Map.put(page, "next", "#{@members_root}?page=#{n + 1}"), else: page)}
        end)

      docs =
        Map.put(pages, @members_root, %{
          "id" => @members_root,
          "type" => "OrderedCollection",
          "totalItems" => 23,
          "first" => "#{@members_root}?page=1"
        })

      mock(fn %{method: :get, url: url, headers: headers} ->
        signed_by_signer? =
          Enum.any?(headers, fn {k, v} ->
            String.downcase(k) in ["signature", "signature-input"] and
              String.contains?(v, signer.ap_id)
          end)

        send(test, {:members_get, url, signed_by_signer?})

        cond do
          not Map.has_key?(docs, url) -> %Tesla.Env{status: 404, body: ""}
          signed_by_signer? -> json(docs[url])
          true -> %Tesla.Env{status: 403, body: ""}
        end
      end)

      {:ok, signer: signer}
    end

    defp members_gets(acc \\ []) do
      receive do
        {:members_get, url, signed?} -> members_gets([{url, signed?} | acc])
      after
        0 -> Enum.reverse(acc)
      end
    end

    test "signs the root and each page as that actor, and does not serve the root from the copy we hold",
         %{signer: signer} do
      assert {:ok, entries} =
               Fetcher.fetch_collection(@members_root,
                 mode: :entries_async,
                 current_actor: {:ok, signer},
                 max_items: 50
               )

      assert Enum.sort(entries) == Enum.sort(@member_ids)

      gets = members_gets()
      assert {@members_root, true} in gets
      assert {"#{@members_root}?page=1", true} in gets
      assert {"#{@members_root}?page=3", true} in gets
    end

    test "reads the root fresh, signed as the user, when only the user's id is passed", %{
      signer: signer
    } do
      assert {:ok, entries} =
               Fetcher.fetch_collection(@members_root,
                 mode: :entries_async,
                 user_id: signer.id,
                 max_items: 50
               )

      assert length(entries) == 23
      assert {@members_root, true} in members_gets()
    end

    test "control: without `max_items`, 10 items are read", %{signer: signer} do
      assert {:ok, entries} =
               Fetcher.fetch_collection(@members_root,
                 mode: :entries_async,
                 current_actor: {:ok, signer}
               )

      assert length(entries) == 10
    end

    # the job reads the collection as the user it carries, whole, and hands its items to the adapter with the type and owner it was queued with, so the extension that claims the type applies them
    test "a fetch job with a collection type hands the items to the adapter", %{signer: signer} do
      test = self()

      Repatch.patch(ActivityPub.Federator.Adapter, :handle_remote_collection, fn collection,
                                                                                 items ->
        send(test, {:handled, collection, items})
        {:ok, :handled}
      end)

      args = %{
        "op" => "fetch_collection",
        "id" => @members_root,
        "collection_type" => "members",
        "owner" => "https://members.local/groups/g",
        "user_id" => signer.id,
        "fetch_collection_entries" => "none",
        "max_items" => 50,
        "max_pages" => 5,
        "max_total" => 50
      }

      assert {:ok, :handled} =
               perform_job(ActivityPub.Federator.Workers.RemoteFetcherWorker, args)

      assert_received {:handled, %{type: "members", owner: "https://members.local/groups/g"},
                       items}

      assert Enum.sort(items) == Enum.sort(@member_ids)

      # the control: a collection over the number of items asked for is not read past its root, nor handed over
      flush_members_gets()

      assert {:cancel, _} =
               perform_job(
                 ActivityPub.Federator.Workers.RemoteFetcherWorker,
                 Map.put(args, "max_total", 5)
               )

      refute_received {:handled, _, _}
      assert [{@members_root, true}] = members_gets()
    end

    defp flush_members_gets, do: members_gets()
  end

  # a fetch made for one of our users is signed as them, so what the origin shows its members (or refuses to a signed-out reader) is what that user sees; the service actor signs the rest
  describe "a fetch made for a user" do
    @for_user_url "https://signing.local/objects/1"

    setup do
      test = self()
      {:ok, user_actor} = ActivityPub.Actor.get_cached(username: local_actor().username)
      {:ok, other_actor} = ActivityPub.Actor.get_cached(username: local_actor().username)
      {:ok, service_actor} = ActivityPub.Utils.service_actor()

      mock(fn
        %{method: :get, url: @for_user_url, headers: headers} ->
          send(test, {:signed_with, @for_user_url, signing_headers(headers)})

          json(%{
            "id" => @for_user_url,
            "type" => "Note",
            "content" => "hello",
            "attributedTo" => "https://signing.local/users/a"
          })

        env ->
          HttpRequestMock.request(env)
      end)

      {:ok, user: user_actor, other: other_actor, service: service_actor}
    end

    defp signing_headers(headers) do
      for {k, v} <- headers, String.downcase(k) in ["signature", "signature-input"], do: v
    end

    defp signed_by?(actor) do
      assert_received {:signed_with, @for_user_url, values}
      Enum.any?(values, &String.contains?(&1, actor.ap_id))
    end

    test "is signed as that user when it carries a local user's id", %{user: user} do
      assert {:ok, _} = Fetcher.fetch_remote_object_from_id(@for_user_url, user_id: user.id)
      assert signed_by?(user)
    end

    test "is signed as that user when it carries them as `current_user`, too", %{user: user} do
      assert {:ok, _} =
               Fetcher.fetch_remote_object_from_id(@for_user_url, current_user: user.pointer)

      assert signed_by?(user)
    end

    # their keys are made at the start of the fetch (the work it leads to runs in a transaction, where making them failed), and the request is signed with them
    test "a user with no keys yet gets them, and the fetch is signed with them", %{user: user} do
      # the Note has no addressing, so handling it is refused: what is checked is the signing
      _ = Fetcher.fetch_object_from_id(@for_user_url, user_id: user.id)

      assert signed_by?(user)
      assert {:ok, %{keys: keys}} = ActivityPub.Actor.get_cached(pointer: user.id)
      assert is_binary(keys)
    end

    test "is signed as that user when a fetch job carries their id", %{user: user} do
      perform_job(ActivityPub.Federator.Workers.RemoteFetcherWorker, %{
        "op" => "fetch_remote",
        "id" => @for_user_url,
        "user_id" => user.id
      })

      assert signed_by?(user)
    end

    test "control: with no user it is signed as the service actor", %{
      user: user,
      service: service
    } do
      assert {:ok, _} = Fetcher.fetch_remote_object_from_id(@for_user_url)
      assert_received {:signed_with, @for_user_url, values}
      assert Enum.any?(values, &String.contains?(&1, service.ap_id))
      refute Enum.any?(values, &String.contains?(&1, user.ap_id))
    end

    test "control: an explicit `current_actor` wins over the user's id", %{
      user: user,
      other: other
    } do
      assert {:ok, _} =
               Fetcher.fetch_remote_object_from_id(@for_user_url,
                 user_id: user.id,
                 current_actor: {:ok, other}
               )

      assert signed_by?(other)
    end

    test "control: the id of a user who is not local falls back to the service actor", %{
      service: service
    } do
      {:ok, _} = Fetcher.fetch_object_from_id(@karen_ap_id)
      {:ok, remote} = ActivityPub.Actor.get_cached(ap_id: @karen_ap_id)
      refute remote.local, "control: a remote actor"
      assert {:ok, _} = Fetcher.fetch_remote_object_from_id(@for_user_url, user_id: remote.id)
      assert signed_by?(service)
    end
  end

  # a draft-cavage signature names the request target, which servers check with the query (Hubzilla), without it (Mobilizon, Mitra), or both ways (Mastodon). We sign with the query, and a server that refuses that is asked once more, signed without it
  describe "a signed fetch of a URL with a query" do
    @paged_url "https://signing.local/collections/1?page=1"
    @plain_url "https://signing.local/collections/1"

    setup do
      # what an earlier test learned about this host
      ActivityPub.Instances.delete_host_cache("signing.local", :sign_query)
      :ok
    end

    # answers 401 to the first `refusals` requests, then serves the page
    defp refuse_then_serve(refusals) do
      test = self()
      Process.put(:requests_seen, 0)

      mock(fn
        %{method: :get, url: "https://signing.local/collections/1" <> _ = url, headers: headers} ->
          seen = Process.get(:requests_seen)
          Process.put(:requests_seen, seen + 1)
          send(test, {:requested, url, for({"signature", v} <- headers, do: v)})

          if seen < refusals do
            %Tesla.Env{status: 401, body: "signature does not verify"}
          else
            json(%{
              "id" => String.replace(url, "?page=1", ""),
              "type" => "OrderedCollectionPage",
              "orderedItems" => []
            })
          end

        env ->
          HttpRequestMock.request(env)
      end)
    end

    defp requests do
      receive do
        {:requested, url, signatures} -> [{url, signatures} | requests()]
      after
        0 -> []
      end
    end

    test "refused as signed with the query, is asked again signed without it" do
      refuse_then_serve(1)

      assert {:ok, _} =
               Fetcher.fetch_remote_object_from_id(@paged_url,
                 signature_format: :cavage,
                 skip_contain_origin_check: true
               )

      assert [{_, [first]}, {_, [second]}] = requests()
      assert first != second, "the second request is signed over another request target"
    end

    # which form a host takes is remembered with what else we learn about it, so the second request is paid once
    test "a server that took the signature without the query is asked that way first the next time" do
      # the same date both times, so the same request target gives the same signature
      opts = [
        signature_format: :cavage,
        skip_contain_origin_check: true,
        date: ActivityPub.Utils.format_date()
      ]

      refuse_then_serve(1)
      assert {:ok, _} = Fetcher.fetch_remote_object_from_id(@paged_url, opts)
      assert [{_, [_with_query]}, {_, [without_query]}] = requests()

      refuse_then_serve(0)
      assert {:ok, _} = Fetcher.fetch_remote_object_from_id(@paged_url, opts)
      assert [{_, [^without_query]}] = requests()
    end

    test "a server that stops taking the form we remembered is asked the other way, which is then remembered" do
      opts = [
        signature_format: :cavage,
        skip_contain_origin_check: true,
        date: ActivityPub.Utils.format_date()
      ]

      refuse_then_serve(1)
      assert {:ok, _} = Fetcher.fetch_remote_object_from_id(@paged_url, opts)
      assert [{_, [with_query]}, {_, [without_query]}] = requests()

      refuse_then_serve(1)
      assert {:ok, _} = Fetcher.fetch_remote_object_from_id(@paged_url, opts)
      assert [{_, [^without_query]}, {_, [^with_query]}] = requests()

      refuse_then_serve(0)
      assert {:ok, _} = Fetcher.fetch_remote_object_from_id(@paged_url, opts)
      assert [{_, [^with_query]}] = requests()
    end

    test "refused both ways, is not asked a third time" do
      refuse_then_serve(5)

      assert {:error, _} =
               Fetcher.fetch_remote_object_from_id(@paged_url, signature_format: :cavage)

      assert length(requests()) == 2
    end

    test "control: accepted as signed with the query, is asked once" do
      refuse_then_serve(0)

      assert {:ok, _} =
               Fetcher.fetch_remote_object_from_id(@paged_url,
                 signature_format: :cavage,
                 skip_contain_origin_check: true
               )

      assert length(requests()) == 1
    end

    test "control: a URL with no query that is refused is asked once" do
      refuse_then_serve(5)

      assert {:error, _} =
               Fetcher.fetch_remote_object_from_id(@plain_url, signature_format: :cavage)

      assert length(requests()) == 1
    end

    # its `@target-uri` covers the query, and every server that takes RFC 9421 checks it that way
    test "control: an RFC 9421 signature that is refused is asked once" do
      refuse_then_serve(5)

      assert {:error, _} =
               Fetcher.fetch_remote_object_from_id(@paged_url, signature_format: :rfc9421)

      assert length(requests()) == 1
    end
  end

  defp assert_fetch_enqueued(id) do
    assert_enqueued(
      worker: ActivityPub.Federator.Workers.RemoteFetcherWorker,
      args: %{"op" => "fetch_remote", "id" => id}
    )
  end

  defp serve(docs) do
    mock(fn %{method: :get, url: url} ->
      case docs[url] do
        nil -> %Tesla.Env{status: 404, body: ""}
        doc -> json(doc)
      end
    end)
  end

  defp ordered_collection(id, attrs) do
    Map.merge(
      %{
        "@context" => "https://www.w3.org/ns/activitystreams",
        "id" => id,
        "type" => "OrderedCollection",
        "totalItems" => length(@entries)
      },
      attrs
    )
  end

  defp ordered_collection_page(id, collection, attrs) do
    Map.merge(
      %{
        "@context" => "https://www.w3.org/ns/activitystreams",
        "id" => id,
        "type" => "OrderedCollectionPage",
        "partOf" => collection
      },
      attrs
    )
  end
end
