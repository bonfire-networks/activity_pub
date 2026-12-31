defmodule ActivityPub.Federator.FetcherTest do
  use ActivityPub.DataCase, async: false
  import Tesla.Mock
  import Mock

  alias ActivityPub.Federator.Fetcher
  alias ActivityPub.Federator.WebFinger

  alias ActivityPub.Object, as: Activity
  alias ActivityPub.Instances
  alias ActivityPub.Object

  alias ActivityPub.Test.HttpRequestMock

  @sample_object "{\"actor\": \"https://mocked.local/users/karen\", \"id\": \"https://mocked.local/2\", \"to\": \"#{ActivityPub.Config.public_uri()}\"}"

  setup_all do
    mock_global(fn
      env ->
        HttpRequestMock.request(env)
    end)

    :ok
  end

  describe "fetching objects" do
    test "fetches a pleroma note" do
      {:ok, object} =
        Fetcher.fetch_object_from_id(
          "https://mocked.local/objects/eb3b1181-38cc-4eaf-ba1b-3f5431fa9779"
        )

      assert object
    end

    test "an id that isn't a web address is not found" do
      for id <- ["urn:uuid:018252a2-9aa3-41f7-a90f-66328f37c963", "did:key:z6Mkabc"] do
        assert {:error, :not_found} = Fetcher.fetch_fresh_object_from_id(id)
      end
    end

    test "fetches a pleroma actor" do
      {:ok, object} = Fetcher.fetch_object_from_id("https://mocked.local/users/karen")

      assert object
    end

    test "fetches a mastodon actor by AP ID" do
      {:ok, object} = Fetcher.fetch_object_from_id("https://mastodon.local/users/admin")

      assert object
    end

    test "fetches a mastodon actor by friendly URL" do
      {:ok, object} = Fetcher.fetch_object_from_id("https://mastodon.local/@karen")

      assert object
    end

    test "fetches a same mastodon actor by friendly URL and AP ID" do
      {:ok, object1} = Fetcher.fetch_object_from_id("https://mastodon.local/@karen")

      {:ok, object2} = Fetcher.fetch_object_from_id("https://mastodon.local/users/admin")

      assert object1.data == object2.data
    end

    test "fetches a same mastodon actor by AP ID and friendly URL" do
      {:ok, object1} = Fetcher.fetch_object_from_id("https://mastodon.local/users/admin")

      {:ok, object2} = Fetcher.fetch_object_from_id("https://mastodon.local/@karen")

      assert object1.data == object2.data
    end

    test "fetches a same mastodon actor by AP ID and a 3rd URL" do
      {:ok, object1} = Fetcher.fetch_object_from_id("https://mastodon.local/users/admin")

      {:ok, object2} = Fetcher.fetch_object_from_id("https://mastodon.local/user/karen")

      assert object1.data == object2.data
    end

    test "fetches a same mastodon actor by webfinger, AP ID and friendly URL" do
      {:ok, fingered} = WebFinger.finger("karen@mastodon.local")
      {:ok, object1} = Fetcher.fetch_object_from_id(fingered["id"])

      {:ok, object2} = Fetcher.fetch_object_from_id("https://mastodon.local/@karen")

      # why is fetch_object_from_id returning an Object instead of an Actor
      # IO.inspect(MapDiff.diff(object1, object2), label: "Diff", pretty: true)

      assert object1.data == object2.data
      assert object1.id == object2.id
      assert object1.__struct__ == object2.__struct__

      {:ok, object3} = Fetcher.fetch_object_from_id("https://mastodon.local/users/admin")

      assert object2.data == object3.data
      assert object2.id == object3.id
      assert object2.__struct__ == object3.__struct__
    end

    test "fetches a same mastodon actor by AP ID and friendly URL and webfinger" do
      {:ok, object1} = Fetcher.fetch_object_from_id("https://mastodon.local/users/admin")

      {:ok, object2} = Fetcher.fetch_object_from_id("https://mastodon.local/@karen")

      assert object1.data == object2.data
      assert object1.id == object2.id
      assert object1.__struct__ == object2.__struct__

      {:ok, fingered} = WebFinger.finger("karen@mastodon.local")
      {:ok, object3} = Fetcher.fetch_object_from_id(fingered["id"])

      assert object2.data == object3.data
      assert object2.id == object3.id
      assert object2.__struct__ == object3.__struct__
    end

    # test "rejects private posts" do # why?
    #   {:error, _} =
    #     Fetcher.fetch_object_from_id(
    #       "https://testing.local/objects/d953809b-d968-49c8-aa8f-7545b9480a12"
    #     )
    # end

    test "rejects posts with spoofed origin" do
      {:error, _} =
        Fetcher.fetch_object_from_id(
          "https://instance.local/objects/89a60bfd-6b05-42c0-acde-ce73cc9780e6"
        )
    end

    test "doesn't insert posts twice" do
      {:ok, object_1} =
        Fetcher.fetch_object_from_id(
          "https://mocked.local/objects/eb3b1181-38cc-4eaf-ba1b-3f5431fa9779"
        )

      {:ok, object_2} =
        Fetcher.fetch_object_from_id(
          "https://mocked.local/objects/eb3b1181-38cc-4eaf-ba1b-3f5431fa9779"
        )

      assert object_1.id == object_2.id
    end

    test "accepts objects containing different scheme than requested" do
      {:ok, object} = Fetcher.fetch_object_from_id("https://home.local/1")

      assert object
    end
  end

  describe "handles errors" do
    test "handle HTTP 410 Gone response" do
      assert {:error, :not_found} ==
               Fetcher.fetch_remote_object_from_id("https://fedi.local/userisgone410")
    end

    test "handle HTTP 404 response" do
      assert {:error, :not_found} ==
               Fetcher.fetch_remote_object_from_id("https://fedi.local/userisgone404")
    end

    test "handle HTTP 502 response" do
      assert {:error, _} = Fetcher.fetch_remote_object_from_id("https://fedi.local/userisgone502")
    end
  end

  describe "error cases" do
    setup do
      mock(fn
        %{method: :get, url: "https://sakamoto.local/notice/9wTkLEnuq47B25EehM"} ->
          %Tesla.Env{
            status: 200,
            body: file("fixtures/fetch_mocks/9wTkLEnuq47B25EehM.json"),
            headers: Utils.activitypub_object_headers()
          }

        %{method: :get, url: "https://sakamoto.local/users/eal"} ->
          %Tesla.Env{
            status: 200,
            body: file("fixtures/fetch_mocks/eal.json"),
            headers: Utils.activitypub_object_headers()
          }

        %{method: :get, url: "https://busshi.local/users/tuxcrafting/statuses/104410921027210069"} ->
          %Tesla.Env{
            status: 200,
            body: file("fixtures/fetch_mocks/104410921027210069.json"),
            headers: Utils.activitypub_object_headers()
          }

        %{method: :get, url: "https://busshi.local/users/tuxcrafting"} ->
          %Tesla.Env{
            status: 500
          }

        %{
          method: :get,
          url: "https://stereophonic.space/objects/02997b83-3ea7-4b63-94af-ef3aa2d4ed17"
        } ->
          %Tesla.Env{
            status: 500
          }

        env ->
          HttpRequestMock.request(env)
      end)

      :ok
    end

    test "fetch works even when fetching the OP actor errors out" do
      # Here we simulate a case where the author of the OP can't be read
      assert {:ok, _} =
               Fetcher.fetch_object_from_id("https://sakamoto.local/notice/9wTkLEnuq47B25EehM")
    end
  end

  describe "actor origin containment" do
    test "it rejects objects with a bogus origin" do
      {:error, _} = Fetcher.fetch_object_from_id("https://akkoma.local/activity.json")
    end

    test "it rejects objects when attributedTo is wrong (variant 1)" do
      {:error, _} = Fetcher.fetch_object_from_id("https://akkoma.local/activity2.json")
    end

    test "it rejects objects when attributedTo is wrong (variant 2)" do
      {:error, _} = Fetcher.fetch_object_from_id("https://akkoma.local/activity3.json")
    end
  end

  describe "fetching an object" do
    test "it fetches an object by URL or canonical ID" do
      {:ok, object} =
        Fetcher.fetch_object_from_id("https://mastodon.local/@admin/99512778738411822")

      assert _activity = Activity.get_cached(ap_id: object.data["id"])

      # TODO?
      # assert [attachment] = object.data["attachment"]
      # assert is_list(attachment["url"])

      {:ok, object_by_id} =
        Fetcher.fetch_object_from_id(
          "https://mastodon.local/users/admin/statuses/99512778738411822"
        )

      assert stripped_object(object) == stripped_object(object_by_id)

      # third time lucky
      {:ok, object_again} =
        Fetcher.fetch_object_from_id("https://mastodon.local/@admin/99512778738411822")

      assert stripped_object(object) == stripped_object(object_again)
    end

    @tag :todo
    test "Return MRF reason when fetched status is rejected by one" do
      clear_config([:mrf_keyword, :reject], ["yeah"])
      clear_config([:mrf, :policies], [ActivityPub.Web.MRF.KeywordPolicy])

      assert {:reject, "[KeywordPolicy] Matches with rejected keyword"} ==
               Fetcher.fetch_object_from_id("https://mastodon.local/@admin/99512778738411822")
    end

    test "does not fetch anything from a rejected instance" do
      clear_config([:mrf_simple, :reject], ["evil.example.org", "i said so"])

      assert reject_or_no_recipients?(
               Fetcher.fetch_object_from_id("http://evil.example.org/@admin/99512778738411822")
             )
    end

    @tag :todo
    test "does not fetch anything if mrf_simple accept is on" do
      clear_config([:mrf_simple, :accept], [{"mastodon.local", "i said so"}])
      clear_config([:mrf_simple, :reject], [])

      assert reject_or_no_recipients?(
               Fetcher.fetch_object_from_id(
                 "http://notlisted.example.org/@admin/99512778738411822"
               )
             )

      assert {:ok, _object} =
               Fetcher.fetch_object_from_id("https://mastodon.local/@admin/99512778738411822")
    end

    test "it resets instance reachability on successful fetch" do
      id = "https://mastodon.local/@admin/99512778738411822"
      Instances.set_consistently_unreachable(id)
      refute Instances.reachable?(id)

      {:ok, _object} =
        Fetcher.fetch_object_from_id("https://mastodon.local/@admin/99512778738411822",
          force_instance_reachable: true
        )

      assert Instances.reachable?(id)
    end
  end

  describe "a host past the reachability threshold" do
    @probed_id "https://mastodon.local/@admin/99512778738411822"

    test "is not fetched while it was tried recently" do
      Instances.set_consistently_unreachable(@probed_id)

      assert {:error, _} = Fetcher.fetch_object_from_id(@probed_id)
    end

    test "and the refusal says which host, since when, and when it will be probed" do
      Instances.set_consistently_unreachable(@probed_id)

      since =
        ActivityPub.Instances.Instance.get_by_host("mastodon.local").unreachable_since
        |> NaiveDateTime.to_date()
        |> Date.to_iso8601()

      assert {:error, reason} = Fetcher.fetch_remote_object_from_id(@probed_id)

      assert reason =~ "mastodon.local",
             "a search that finds nothing has to say which server it gave up on"

      assert reason =~ since,
             "and since when, which is what tells a stale write-off from a real outage"

      assert reason =~ "next probe"
    end

    test "is probed once it is due, and a success clears it" do
      Instances.set_consistently_unreachable(@probed_id)
      last_attempted_a_window_ago("mastodon.local")

      assert {:ok, _object} = Fetcher.fetch_object_from_id(@probed_id),
             "searching a URL from a host that failed once weeks ago and has since recovered must work"

      assert Instances.reachable?(@probed_id)

      assert is_nil(
               ActivityPub.Instances.Instance.get_by_host("mastodon.local").unreachable_since
             )
    end

    test "and a probe that times out closes the gate again" do
      id = "https://down.local/objects/1"
      Instances.set_consistently_unreachable(id)
      last_attempted_a_window_ago("down.local")

      mock(fn %{url: "https://down.local" <> _} -> {:error, :timeout} end)

      assert {:error, _} = Fetcher.fetch_remote_object_from_id(id)

      refute Instances.reachable?(id),
             "otherwise every fetch to a host that is still down waits out its own timeout"
    end
  end

  # a URL whose fetch failed is remembered for as long as the object cache keeps an entry (`cache_fetch_error/1`), so that each thread or collection that names it doesn't fetch it again
  describe "a URL whose fetch just failed" do
    setup do
      # tests bypass the AP caches by default, where prod has them on
      Process.put(:activity_pub_enable_cache, true)
      ActivityPub.Utils.cache_clear()
      on_exit(fn -> ActivityPub.Utils.cache_clear() end)

      test_pid = self()

      mock(fn %{method: :get, url: url} ->
        send(test_pid, {:requested, url})
        %Tesla.Env{status: 404, body: ""}
      end)

      :ok
    end

    test "is not requested again when its JSON is asked for" do
      gone = "https://gone.local/objects/json-1"
      other = "https://gone.local/objects/json-2"

      assert {:error, :not_found} = Fetcher.get_cached_or_fetch_object_json(gone)
      assert_received {:requested, ^gone}

      assert {:error, :not_found} = Fetcher.get_cached_or_fetch_object_json(other)
      assert_received {:requested, ^other}, "control: a different URL is still fetched"

      assert {:error, :not_found} = Fetcher.get_cached_or_fetch_object_json(gone)
      refute_received {:requested, ^gone}, "the URL that just failed is not requested again"
    end

    test "is not requested again when its object is asked for" do
      gone = "https://gone.local/objects/object-1"
      other = "https://gone.local/objects/object-2"

      assert {:error, :not_found} = Fetcher.fetch_object_from_id(gone)
      assert_received {:requested, ^gone}

      assert {:error, :not_found} = Fetcher.fetch_object_from_id(other)
      assert_received {:requested, ^other}, "control: a different URL is still fetched"

      assert {:error, :not_found} = Fetcher.fetch_object_from_id(gone)
      refute_received {:requested, ^gone}, "the URL that just failed is not requested again"
    end

    test "is requested again once the error's lifetime has passed" do
      previous = Application.get_env(:activity_pub, :fetch_error_cache_ttl)
      Application.put_env(:activity_pub, :fetch_error_cache_ttl, 5)

      on_exit(fn ->
        if previous,
          do: Application.put_env(:activity_pub, :fetch_error_cache_ttl, previous),
          else: Application.delete_env(:activity_pub, :fetch_error_cache_ttl)
      end)

      gone = "https://gone.local/objects/ttl-1"

      assert {:error, :not_found} = Fetcher.get_cached_or_fetch_object_json(gone)
      assert_received {:requested, ^gone}

      assert {:error, :not_found} = Fetcher.get_cached_or_fetch_object_json(gone)
      refute_received {:requested, ^gone}, "control: not requested again within the lifetime"

      Process.sleep(10)

      assert {:error, :not_found} = Fetcher.get_cached_or_fetch_object_json(gone)
      assert_received {:requested, ^gone}, "requested again once the lifetime has passed"
    end
  end

  # a host that answers is up, whatever it answered, as with deliveries (`APPublisher.unreachable_status?/1`)
  describe "a flagged host that answers a fetch" do
    @answering_id "https://answering.local/objects/gone"

    setup do
      Instances.set_unreachable(@answering_id)

      refute is_nil(
               ActivityPub.Instances.Instance.get_by_host("answering.local").unreachable_since
             )

      :ok
    end

    test "with a 404 is cleared" do
      mock(fn %{url: "https://answering.local" <> _} -> %Tesla.Env{status: 404, body: ""} end)

      Fetcher.fetch_remote_object_from_id(@answering_id)

      assert is_nil(
               ActivityPub.Instances.Instance.get_by_host("answering.local").unreachable_since
             ),
             "the object is gone, the host is not"
    end

    test "but not with a 502, which is the host not answering" do
      mock(fn %{url: "https://answering.local" <> _} -> %Tesla.Env{status: 502, body: ""} end)

      Fetcher.fetch_remote_object_from_id(@answering_id)

      refute is_nil(
               ActivityPub.Instances.Instance.get_by_host("answering.local").unreachable_since
             )
    end
  end

  # just past the moment a written-off host is due a probe, whatever that is configured to
  defp last_attempted_a_window_ago(host) do
    now = NaiveDateTime.utc_now(Calendar.ISO) |> NaiveDateTime.truncate(:second)
    %{unreachable_since: since} = ActivityPub.Instances.Instance.get_by_host(host)
    window = Instances.dead_probe_sec(NaiveDateTime.diff(now, since))

    repo().update_all(
      Ecto.Query.from(i in ActivityPub.Instances.Instance, where: i.host == ^host),
      set: [updated_at: NaiveDateTime.add(now, -window - 60)]
    )
  end

  describe "implementation quirks" do
    test "it can fetch plume articles" do
      {:ok, object} =
        Fetcher.fetch_object_from_id(
          "https://xyz.local/~/PlumeDevelopment/this-month-in-plume-june-2018/"
        )

      assert object
    end

    # results in  ** (DBConnection.ConnectionError) transaction rolling back when inserting User
    test "it can fetch peertube videos, incl. a Group actor" do
      {:ok, object} =
        Fetcher.fetch_object_from_id(
          "https://group.local/videos/watch/df5f464b-be8d-46fb-ad81-2d4c2d1630e3"
        )

      assert object
    end

    test "it can fetch Mobilizon events" do
      {:ok, object} =
        Fetcher.fetch_object_from_id(
          "https://mobilizon.local/events/252d5816-00a3-4a89-a66f-15bf65c33e39"
        )

      assert object
    end

    test "it can fetch wedistribute articles" do
      {:ok, object} =
        Fetcher.fetch_object_from_id(
          "https://wedistribute.local/wp-json/pterotype/v1/object/85810"
        )

      assert object
    end

    test "all objects with fake directions are rejected by the object fetcher" do
      assert {:error, _} = Fetcher.fetch_object_from_id("https://akkoma.local/activity4.json")
    end

    test "handle HTTP 410 Gone response" do
      # TODO: {:error, {"Object has been deleted", "https://mastodon.local/users/userisgone", 410}}
      assert {:error, _} = Fetcher.fetch_object_from_id("https://mastodon.local/users/userisgone")
    end

    test "handle HTTP 404 response" do
      # TODO: assert {:error, {"Object has been deleted", "https://mastodon.local/users/userisgone404", 404}} == 
      assert {:error, _} =
               Fetcher.fetch_object_from_id("https://mastodon.local/users/userisgone404")
    end

    test "it can fetch pleroma polls with attachments" do
      {:ok, object} =
        Fetcher.fetch_object_from_id("https://patch.local/objects/poll_attachment")

      assert object
    end
  end

  describe "pruning" do
    test "it can refetch pruned objects" do
      object_id = "https://mastodon.local/@admin/99512778738411822"

      {:ok, object_one} = Fetcher.fetch_object_from_id(object_id)
      # FIXME: re-fetch gives un activity rather than object?
      # {:ok, %Object{} = object_one} = Fetcher.fetch_object_from_id(object_id) 

      assert object_one

      {:ok, _object} = Object.hard_delete(object_one)

      refute Object.get_cached!(ap_id: object_id)

      {:ok, %Object{} = object_two} = Fetcher.fetch_object_from_id(object_id)

      assert object_two.data["id"] =~ object_one.data["id"]
      assert object_one.id != object_two.id
    end
  end

  describe "refetching" do
    setup do
      object1 = %{
        "id" => "https://mocked.local/1",
        "actor" => "https://mocked.local/users/emelie",
        "attributedTo" => "https://mocked.local/users/emelie",
        "type" => "Note",
        "content" => "test 1",
        "bcc" => [],
        "bto" => [],
        "cc" => [],
        "to" => ActivityPub.Config.public_uri(),
        "summary" => ""
      }

      object2 = %{
        "id" => "https://mocked.local/2",
        "actor" => "https://mocked.local/users/emelie",
        "attributedTo" => "https://mocked.local/users/emelie",
        "type" => "Note",
        "content" => "test 2",
        "bcc" => [],
        "bto" => [],
        "cc" => [],
        "to" => ActivityPub.Config.public_uri(),
        "summary" => "",
        "formerRepresentations" => %{
          "type" => "OrderedCollection",
          "orderedItems" => [
            %{
              "type" => "Note",
              "content" => "orig 2",
              "actor" => "https://mocked.local/users/emelie",
              "attributedTo" => "https://mocked.local/users/emelie",
              "bcc" => [],
              "bto" => [],
              "cc" => [],
              "to" => [],
              "summary" => ""
            }
          ],
          "totalItems" => 1
        }
      }

      mock(fn
        %{
          method: :get,
          url: "https://mocked.local/1"
        } ->
          %Tesla.Env{
            status: 200,
            headers: [{"content-type", "application/activity+json"}],
            body: Jason.encode!(object1)
          }

        %{
          method: :get,
          url: "https://mocked.local/2"
        } ->
          %Tesla.Env{
            status: 200,
            headers: [{"content-type", "application/activity+json"}],
            body: Jason.encode!(object2)
          }

        %{
          method: :get,
          url: "https://mocked.local/users/emelie/collections/featured"
        } ->
          %Tesla.Env{
            status: 200,
            headers: [{"content-type", "application/activity+json"}],
            body:
              Jason.encode!(%{
                "id" => "https://mocked.local/users/emelie/collections/featured",
                "type" => "OrderedCollection",
                "actor" => "https://mocked.local/users/emelie",
                "attributedTo" => "https://mocked.local/users/emelie",
                "orderedItems" => [],
                "totalItems" => 0
              })
          }

        env ->
          HttpRequestMock.request(env)
      end)

      # these are about the edit history a received object carries, which is dropped unless kept
      clear_config([:keep_received_edit_history], true)

      %{object1: object1, object2: object2}
    end

    test "it keeps formerRepresentations if remote does not have this attr", %{object1: object1} do
      full_object1 =
        object1
        |> Map.merge(%{
          "formerRepresentations" => %{
            "type" => "OrderedCollection",
            "orderedItems" => [
              %{
                "type" => "Note",
                "content" => "orig 2",
                "actor" => "https://mocked.local/users/emelie",
                "attributedTo" => "https://mocked.local/users/emelie",
                "bcc" => [],
                "bto" => [],
                "cc" => [],
                "to" => ActivityPub.Config.public_uri(),
                "summary" => ""
              }
            ],
            "totalItems" => 1
          }
        })

      {:ok, o} = Object.insert(full_object1, false)

      assert {:ok, refetched} = Fetcher.fetch_fresh_object_from_id(o)
      # assert {:ok, refetched} = Fetcher.refetch_object(o)

      assert %{"formerRepresentations" => %{"orderedItems" => [%{"content" => "orig 2"}]}} =
               refetched.data
    end

    test "it uses formerRepresentations from remote if possible", %{object2: object2} do
      {:ok, o} = Object.insert(object2, false)

      assert {:ok, refetched} = Fetcher.fetch_fresh_object_from_id(o)
      # assert {:ok, refetched} = Fetcher.refetch_object(o)

      assert %{"formerRepresentations" => %{"orderedItems" => [%{"content" => "orig 2"}]}} =
               refetched.data
    end

    test "it replaces formerRepresentations with the one from remote", %{object2: object2} do
      full_object2 =
        object2
        |> Map.merge(%{
          "content" => "mew mew #def",
          "formerRepresentations" => %{
            "type" => "OrderedCollection",
            "orderedItems" => [
              %{"type" => "Note", "content" => "mew mew 2"}
            ],
            "totalItems" => 1
          }
        })

      {:ok, o} = Object.insert(full_object2, false)

      assert {:ok, refetched} = Fetcher.fetch_fresh_object_from_id(o)
      # assert {:ok, refetched} = Fetcher.refetch_object(o)

      assert %{
               "content" => "test 2",
               "formerRepresentations" => %{"orderedItems" => [%{"content" => "orig 2"}]}
             } = refetched.data
    end

    @tag :todo
    test "it adds to formerRepresentations if the remote does not have one and the object has changed",
         %{object1: object1} do
      full_object1 =
        object1
        |> Map.merge(%{
          "content" => "mew mew #def",
          "formerRepresentations" => %{
            "type" => "OrderedCollection",
            "orderedItems" => [
              %{
                "type" => "Note",
                "content" => "mew mew 1",
                "to" => ActivityPub.Config.public_uri()
              }
            ],
            "totalItems" => 1
          }
        })

      {:ok, o} = Object.insert(full_object1, false)

      assert {:ok, refetched} = Fetcher.fetch_fresh_object_from_id(o)
      # assert {:ok, refetched} = Fetcher.refetch_object(o)

      assert %{
               "content" => "test 1",
               "formerRepresentations" => %{
                 "orderedItems" => [
                   %{"content" => "mew mew #def"},
                   %{"content" => "mew mew 1"}
                 ],
                 "totalItems" => 2
               }
             } = refetched.data
    end
  end

  describe "fetch with history" do
    setup do
      # about the edit history a received object carries, which is dropped unless kept
      clear_config([:keep_received_edit_history], true)

      object2 = %{
        "id" => "https://mocked.local/2",
        "actor" => "https://mocked.local/users/emelie",
        "attributedTo" => "https://mocked.local/users/emelie",
        "type" => "Note",
        "content" => "test 2",
        "bcc" => [],
        "bto" => [],
        "cc" => ["https://mocked.local/users/emelie/followers"],
        "to" => [],
        "summary" => "",
        "formerRepresentations" => %{
          "type" => "OrderedCollection",
          "orderedItems" => [
            %{
              "type" => "Note",
              "content" => "orig 2",
              "actor" => "https://mocked.local/users/emelie",
              "attributedTo" => "https://mocked.local/users/emelie",
              "bcc" => [],
              "bto" => [],
              "cc" => ["https://mocked.local/users/emelie/followers"],
              "to" => [],
              "summary" => ""
            }
          ],
          "totalItems" => 1
        }
      }

      mock(fn
        %{
          method: :get,
          url: "https://mocked.local/2"
        } ->
          %Tesla.Env{
            status: 200,
            headers: [{"content-type", "application/activity+json"}],
            body: Jason.encode!(object2)
          }

        %{
          method: :get,
          url: "https://mocked.local/users/emelie/collections/featured"
        } ->
          %Tesla.Env{
            status: 200,
            headers: [{"content-type", "application/activity+json"}],
            body:
              Jason.encode!(%{
                "id" => "https://mocked.local/users/emelie/collections/featured",
                "type" => "OrderedCollection",
                "actor" => "https://mocked.local/users/emelie",
                "attributedTo" => "https://mocked.local/users/emelie",
                "orderedItems" => [],
                "totalItems" => 0
              })
          }

        env ->
          HttpRequestMock.request(env)
      end)

      %{object2: object2}
    end

    test "it gets history", %{object2: object2} do
      {:ok, object} = Fetcher.fetch_object_from_id(object2["id"])

      assert %{
               "formerRepresentations" => %{
                 "type" => "OrderedCollection",
                 "orderedItems" => [%{}]
               }
             } = object.data
    end
  end

  describe "get_object/1" do
    test "should return ok if the content type is application/activity+json" do
      Tesla.Mock.mock(fn
        %{
          method: :get,
          url: "https://mocked.local/2"
        } ->
          %Tesla.Env{
            status: 200,
            headers: [{"content-type", "application/activity+json"}],
            body: @sample_object
          }

        env ->
          HttpRequestMock.request(env)
      end)

      assert {:ok, _} = Fetcher.fetch_object_from_id("https://mocked.local/2")
    end

    test "should return ok if the content type is application/ld+json with a profile" do
      Tesla.Mock.mock(fn
        %{
          method: :get,
          url: "https://mocked.local/2"
        } ->
          %Tesla.Env{
            status: 200,
            headers: [
              {"content-type",
               "application/ld+json; profile=\"https://www.w3.org/ns/activitystreams\""}
            ],
            body: @sample_object
          }

        env ->
          HttpRequestMock.request(env)
      end)

      assert {:ok, _} = Fetcher.fetch_object_from_id("https://mocked.local/2")

      Tesla.Mock.mock(fn
        %{
          method: :get,
          url: "https://mocked.local/2"
        } ->
          %Tesla.Env{
            status: 200,
            headers: [
              {"content-type",
               "application/ld+json; profile=\"http://www.w3.org/ns/activitystreams\""}
            ],
            body: @sample_object
          }

        env ->
          HttpRequestMock.request(env)
      end)

      assert {:ok, _} = Fetcher.fetch_object_from_id("https://mocked.local/2")
    end

    # test "should not return ok with other content types" do
    #   Tesla.Mock.mock(fn
    #     %{
    #       method: :get,
    #       url: "https://mocked.local/2"
    #     } ->
    #       %Tesla.Env{
    #         status: 200,
    #         headers: [{"content-type", "text/plain"}],
    #         body: @sample_object
    #       }
    #       env ->
    #       HttpRequestMock.request(env)
    #   end)

    #   assert {:error, {:content_type, "text/plain"}} =
    #            Fetcher.fetch_object_from_id("https://mocked.local/2")
    # end
  end
end
