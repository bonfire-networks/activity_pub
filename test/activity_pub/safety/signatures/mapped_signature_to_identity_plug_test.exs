# Pleroma: A lightweight social networking server
# Copyright © 2017-2021 Pleroma Authors <https://pleroma.social/>
# SPDX-License-Identifier: AGPL-3.0-only

defmodule ActivityPub.Web.Plugs.MappedSignatureToIdentityPlugTest do
  use ActivityPub.Web.ConnCase, async: false
  alias ActivityPub.Web.Plugs.MappedSignatureToIdentityPlug
  alias ActivityPub.Config
  alias ActivityPub.Safety.HTTP.Signatures

  import Tesla.Mock
  import Plug.Conn

  setup do
    mock(fn env -> apply(ActivityPub.Test.HttpRequestMock, :request, [env]) end)
    :ok
  end

  defp set_signature(conn, key_id) do
    conn
    |> put_req_header("signature", "keyId=\"#{key_id}\"")
    |> assign(:valid_signature, true)
  end

  test "it successfully maps a valid identity with a valid signature" do
    conn =
      build_conn(:get, "/doesntmattter")
      |> set_signature("https://mastodon.local/users/admin")

    # added this line because the plug should not fetch but only use an already known key/actor
    {:ok, {:RSAPublicKey, _, _}} = Signatures.fetch_fresh_public_key(conn)

    conn =
      conn
      |> MappedSignatureToIdentityPlug.call(%{})

    refute is_nil(Map.get(conn.assigns, :current_actor))
  end

  test "it successfully maps a valid identity with a valid signature with payload" do
    conn =
      build_conn(:post, "/doesntmattter", %{"actor" => "https://mastodon.local/users/admin"})
      |> set_signature("https://mastodon.local/users/admin")

    # added this line because the plug should not fetch but only use an already known key/actor
    {:ok, {:RSAPublicKey, _, _}} = Signatures.fetch_fresh_public_key(conn)

    conn =
      conn
      |> MappedSignatureToIdentityPlug.call(%{})

    refute is_nil(Map.get(conn.assigns, :current_actor))
  end

  test "it considers a mapped identity to be invalid when it mismatches a payload" do
    conn =
      build_conn(:post, "/doesntmattter", %{"actor" => "https://mastodon.local/users/admin"})
      |> set_signature("https://niu.local/users/rye")

    # added this line because the plug should not fetch but only use an already known key/actor
    {:ok, {:RSAPublicKey, _, _}} = Signatures.fetch_fresh_public_key(conn)

    conn =
      conn
      |> MappedSignatureToIdentityPlug.call(%{})

    assert %{valid_signature: false} == conn.assigns
  end

  describe "a payload whose actor is a `Link` or an embedded object" do
    @signer "https://mastodon.local/users/admin"
    @other "https://niu.local/users/rye"

    defp signed_by_admin(actor) do
      conn =
        build_conn(:post, "/doesntmattter", %{"actor" => actor})
        |> set_signature(@signer)

      {:ok, {:RSAPublicKey, _, _}} = Signatures.fetch_fresh_public_key(conn)

      MappedSignatureToIdentityPlug.call(conn, %{})
    end

    test "is mapped to the signer, when it is who the `Link` links to" do
      conn = signed_by_admin(%{"type" => "Link", "href" => @signer})

      assert %{valid_signature: true, current_actor: %{ap_id: @signer}} = conn.assigns
    end

    test "is not mapped to a signer whom the `Link` doesn't link to, even when its `id` names them" do
      for link <- [
            %{"type" => "Link", "href" => @other},
            %{"type" => "Link", "href" => @other, "id" => @signer}
          ] do
        assert %{valid_signature: false} == signed_by_admin(link).assigns
      end
    end

    test "is not valid when the signer is unknown, instead of crashing" do
      for actor <- [
            %{"type" => "Link", "href" => @other},
            %{"type" => "Person", "id" => @other},
            [%{"type" => "Person", "id" => @other}]
          ] do
        conn =
          build_conn(:post, "/doesntmattter", %{"actor" => actor})
          |> set_signature("https://unknown.local/users/nobody")
          |> MappedSignatureToIdentityPlug.call(%{})

        assert %{valid_signature: false} == conn.assigns
      end
    end
  end

  # a payload that names no top-level `actor` still has an author: the `attributedTo` of the object it carries
  describe "a payload naming no top-level actor" do
    defp create_with_only(author_id) do
      %{
        "type" => "Create",
        "id" => "https://mastodon.local/users/admin/activities/x",
        "object" => %{
          "id" => "https://mastodon.local/users/admin/notes/x",
          "type" => "Note",
          "attributedTo" => author_id
        }
      }
    end

    test "control: signed by the author of its object, it is mapped to them" do
      conn =
        build_conn(
          :post,
          "/doesntmattter",
          create_with_only("https://mastodon.local/users/admin")
        )
        |> set_signature("https://mastodon.local/users/admin")

      {:ok, {:RSAPublicKey, _, _}} = Signatures.fetch_fresh_public_key(conn)

      conn = MappedSignatureToIdentityPlug.call(conn, %{})

      refute is_nil(Map.get(conn.assigns, :current_actor))
    end

    test "signed by somebody who is not the author of its object, it is not mapped to the signer" do
      conn =
        build_conn(:post, "/doesntmattter", create_with_only("https://niu.local/users/rye"))
        |> set_signature("https://mastodon.local/users/admin")

      {:ok, {:RSAPublicKey, _, _}} = Signatures.fetch_fresh_public_key(conn)

      conn = MappedSignatureToIdentityPlug.call(conn, %{})

      assert %{valid_signature: false} == conn.assigns
    end
  end

  test "it considers a mapped identity to be invalid when the associated instance is blocked" do
    clear_config([:reject_unsigned], true)

    clear_config([:mrf_simple, :reject], [
      {"mastodon.local", "anime is banned"}
    ])

    on_exit(fn ->
      Config.put([:reject_unsigned], false)
      Config.put([:mrf_simple, :reject], [])
    end)

    conn =
      build_conn(:post, "/doesntmattter", %{"actor" => "https://mastodon.local/users/admin"})
      |> set_signature("https://mastodon.local/users/admin")

    # added this line because the plug should not fetch but only use an already known key/actor
    Signatures.fetch_fresh_public_key(conn)

    conn =
      conn
      |> MappedSignatureToIdentityPlug.call(%{})

    assert %{valid_signature: false} == conn.assigns
  end

  test "allowlist federation: it considers a mapped identity to be valid when the associated instance is allowed" do
    clear_config([:reject_unsigned], true)

    clear_config([:mrf_simple, :accept], [
      {"mastodon.local", "anime is allowed"}
    ])

    on_exit(fn ->
      Config.put([:reject_unsigned], false)
      Config.put([:mrf_simple, :accept], [])
    end)

    conn =
      build_conn(:post, "/doesntmattter", %{"actor" => "https://mastodon.local/users/admin"})
      |> set_signature("https://mastodon.local/users/admin")

    # added this line because the plug should not fetch but only use an already known key/actor
    {:ok, {:RSAPublicKey, _, _}} = Signatures.fetch_fresh_public_key(conn)

    conn =
      conn
      |> MappedSignatureToIdentityPlug.call(%{})

    assert conn.assigns[:valid_signature]
    refute is_nil(Map.get(conn.assigns, :current_actor))
  end

  # TODO: allowlist?
  # test "allowlist federation: it considers a mapped identity to be invalid when the associated instance is not allowed" do
  #   clear_config([:reject_unsigned], true)

  #   clear_config([:mrf_simple, :accept], [
  #     {"misskey.example.org", "anime is allowed"}
  #   ])

  #   on_exit(fn ->
  #     Config.put([:reject_unsigned], false)
  #     Config.put([:mrf_simple, :accept], [])
  #   end)

  #   conn =
  #     build_conn(:post, "/doesntmattter", %{"actor" => "https://mastodon.local/users/admin"})
  #     |> set_signature("https://mastodon.local/users/admin")
  #     |> MappedSignatureToIdentityPlug.call(%{})

  #   assert %{valid_signature: false} == conn.assigns
  # end

  # @tag skip: "known breakage; the testsuite presently depends on it"
  test "it considers a mapped identity to be invalid when the identity cannot be found" do
    conn =
      build_conn(:post, "/doesntmattter", %{"actor" => "https://mastodon.local/users/admin"})
      |> set_signature("https://niu.local/users/rye")

    # added this line because the plug should not fetch but only use an already known key/actor
    {:ok, {:RSAPublicKey, _, _}} = Signatures.fetch_fresh_public_key(conn)

    conn =
      conn
      |> MappedSignatureToIdentityPlug.call(%{})

    assert %{valid_signature: false} == conn.assigns
  end
end
