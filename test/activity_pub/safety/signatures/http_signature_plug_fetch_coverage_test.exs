defmodule ActivityPub.Web.Plugs.HTTPSignaturePlugFetchCoverageTest do
  @moduledoc """
  A signed GET counts as signed only when its signature vouches for this request: the request target, this instance as the host, and a recent time. A signature that covers less could be one the signer made for a fetch from another server, sent on to us by that server.

  Uses the real check, like `http_signature_plug_query_test.exs`.
  """
  use ActivityPub.Web.ConnCase, async: false

  import ActivityPub.Factory
  import Plug.Conn
  import Phoenix.Controller, only: [put_format: 2]

  alias ActivityPub.Safety.Keys
  alias ActivityPub.Web.Plugs.HTTPSignaturePlug

  @path "/pub/objects/abc"

  setup do
    clear_config([:reject_unsigned], true)
    {:ok, signer} = ActivityPub.Actor.get_cached(username: local_actor().username)
    {:ok, signer: signer}
  end

  defp our_host, do: ActivityPub.Utils.authority(ActivityPub.Web.base_uri())

  # a draft-cavage GET of @path, signed over `signed` (a map of header name to value), sent with `sent` as its headers
  defp cavage_get(signer, signed, sent) do
    {:ok, signature} = Keys.sign(signer, signed)

    [{"signature", signature} | sent]
    |> through_plug()
  end

  defp rfc9421_get(signer, components, opts \\ []) do
    {:ok, {sig_input, sig}} =
      Keys.sign(
        signer,
        %{
          "@method" => "GET",
          "@scheme" => ActivityPub.Web.base_uri().scheme || "https",
          "@authority" => our_host(),
          "@path" => @path,
          "@query" => nil
        },
        [format: :rfc9421, components: components] ++ opts
      )

    through_plug([{"signature-input", sig_input}, {"signature", sig}])
  end

  defp through_plug(headers) do
    conn = build_conn(:get, @path) |> put_format("activity+json")

    # set as a web server does: `put_req_header/3` refuses `host`
    %{conn | req_headers: headers ++ conn.req_headers}
    |> HTTPSignaturePlug.call(%{})
  end

  describe "a draft-cavage signature on a GET" do
    test "control: is valid over the request target, our host and the date", %{signer: signer} do
      date = ActivityPub.Utils.format_date()

      conn =
        cavage_get(
          signer,
          %{"(request-target)": "get #{@path}", host: our_host(), date: date},
          [{"host", our_host()}, {"date", date}]
        )

      assert conn.assigns.valid_signature == true
    end

    test "is not valid over the date alone", %{signer: signer} do
      date = ActivityPub.Utils.format_date()

      conn = cavage_get(signer, %{date: date}, [{"host", our_host()}, {"date", date}])

      assert conn.assigns.valid_signature == false
    end

    test "is not valid when it was made for another server's host", %{signer: signer} do
      date = ActivityPub.Utils.format_date()

      conn =
        cavage_get(
          signer,
          %{"(request-target)": "get #{@path}", host: "relayer.example.com", date: date},
          [{"host", "relayer.example.com"}, {"date", date}]
        )

      assert conn.assigns.valid_signature == false
    end

    test "is not valid with no date", %{signer: signer} do
      conn =
        cavage_get(
          signer,
          %{"(request-target)": "get #{@path}", host: our_host()},
          [{"host", our_host()}]
        )

      assert conn.assigns.valid_signature == false
    end
  end

  describe "an RFC 9421 signature on a GET" do
    test "is not valid over the method alone", %{signer: signer} do
      conn = rfc9421_get(signer, ["@method"])

      assert conn.assigns.valid_signature == false
    end

    test "is not valid when it was created two hours ago", %{signer: signer} do
      conn =
        rfc9421_get(signer, ["@method", "@target-uri"], created: System.os_time(:second) - 7200)

      assert conn.assigns.valid_signature == false
    end
  end
end
