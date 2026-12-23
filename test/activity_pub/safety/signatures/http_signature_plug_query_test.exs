defmodule ActivityPub.Web.Plugs.HTTPSignaturePlugQueryTest do
  @moduledoc """
  A signed RFC 9421 GET of a URL with a query is validated with the query covered, as the signer covers it in `@target-uri`. A draft-cavage one is valid over the request target with the query or without it.

  Lives apart from `http_signature_plug_test.exs`, which swaps `HTTPSignatures.validate` for a stub: these tests need the real check.
  """
  use ActivityPub.Web.ConnCase, async: false

  import ActivityPub.Factory
  import Plug.Conn
  import Phoenix.Controller, only: [put_format: 2]

  alias ActivityPub.Safety.Keys
  alias ActivityPub.Web.Plugs.HTTPSignaturePlug

  setup do
    clear_config([:reject_unsigned], true)
    {:ok, signer} = ActivityPub.Actor.get_cached(username: local_actor().username)
    {:ok, signer: signer}
  end

  defp signed_get(url, signer) do
    uri = URI.parse(url)

    headers =
      Keys.maybe_add_fetch_signature_headers([], uri,
        signature_format: :rfc9421,
        current_actor: {:ok, signer}
      )

    assert Enum.any?(headers, fn {k, _} -> k == "signature-input" end)

    conn = build_conn(:get, url) |> put_format("activity+json")

    headers
    |> Enum.reduce(conn, fn {k, v}, conn -> put_req_header(conn, k, v) end)
    |> HTTPSignaturePlug.call(%{})
  end

  test "a signed GET of a URL with a query is valid", %{signer: signer} do
    conn =
      signed_get(ActivityPub.Utils.ap_base_url() <> "/collections/narrower/abc?page=1", signer)

    assert conn.assigns.valid_signature == true
  end

  test "control: a signed GET of the same URL without a query is valid", %{signer: signer} do
    conn = signed_get(ActivityPub.Utils.ap_base_url() <> "/collections/narrower/abc", signer)

    assert conn.assigns.valid_signature == true
  end

  # A draft-cavage signature names the request target. Most servers sign it with the query (Mastodon, Akkoma, GoToSocial, Misskey, Friendica, Hubzilla), some with the path only (Mobilizon, Mitra, and Bonfire before it signed the query), so both are taken.
  describe "a draft-cavage signature on a GET of a URL with a query" do
    @path "/pub/collections/narrower/abc"

    defp our_host, do: ActivityPub.Utils.authority(ActivityPub.Web.base_uri())

    # a GET of `requested`, with a signature made over `signed_target`
    defp cavage_get(signer, signed_target, requested) do
      date = ActivityPub.Utils.format_date()

      {:ok, signature} =
        Keys.sign(signer, %{
          "(request-target)": "get #{signed_target}",
          host: our_host(),
          date: date
        })

      through_plug(requested, [{"signature", signature}, {"host", our_host()}, {"date", date}])
    end

    defp through_plug(requested, headers) do
      conn = build_conn(:get, requested) |> put_format("activity+json")

      # set as a web server does: `put_req_header/3` refuses `host`
      %{conn | req_headers: headers ++ conn.req_headers}
      |> HTTPSignaturePlug.call(%{})
    end

    test "is valid when made over the path and the query", %{signer: signer} do
      conn = cavage_get(signer, @path <> "?page=1", @path <> "?page=1")

      assert conn.assigns.valid_signature == true
    end

    test "is valid when made over the path only", %{signer: signer} do
      conn = cavage_get(signer, @path, @path <> "?page=1")

      assert conn.assigns.valid_signature == true
    end

    test "is not valid when made over another query", %{signer: signer} do
      conn = cavage_get(signer, @path <> "?page=1", @path <> "?page=2")

      assert conn.assigns.valid_signature == false
    end

    test "is not valid when made over another path", %{signer: signer} do
      conn = cavage_get(signer, "/pub/collections/other", @path <> "?page=1")

      assert conn.assigns.valid_signature == false
    end

    # as this instance signs a fetch: the query is covered, so the signature does not hold for another page
    test "ours covers the query", %{signer: signer} do
      url = ActivityPub.Utils.ap_base_url() <> "/collections/narrower/abc?page=1"

      headers =
        Keys.maybe_add_fetch_signature_headers([], URI.parse(url),
          signature_format: :cavage,
          current_actor: {:ok, signer}
        )

      assert through_plug(@path <> "?page=1", [{"host", our_host()} | headers]).assigns.valid_signature ==
               true,
             "control: valid for the page it was made for"

      assert through_plug(@path <> "?page=2", [{"host", our_host()} | headers]).assigns.valid_signature ==
               false
    end
  end
end
