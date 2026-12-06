# SPDX-License-Identifier: AGPL-3.0-only

defmodule ActivityPub.Federator.AdaptiveSigningTest do
  @moduledoc "Tests for AP Publisher adaptive signing (RFC 9421 vs draft-cavage format selection)"

  use ActivityPub.DataCase, async: false

  alias ActivityPub.Federator.APPublisher
  alias ActivityPub.Safety.HTTP.Signatures, as: SignaturesAdapter

  import ActivityPub.Factory
  import Mock
  import Tesla.Mock

  setup do
    mock(fn env -> apply(ActivityPub.Test.HttpRequestMock, :request, [env]) end)
    :ok
  end

  describe "publish_one format selection" do
    test "uses RFC 9421 signing when host format is :rfc9421" do
      actor = local_actor()
      {:ok, ap_actor} = ActivityPub.Actor.get_cached(username: actor.username)

      host = "rfc-pub-#{System.unique_integer([:positive])}.example.com"
      inbox = "https://#{host}/inbox"

      # Pre-cache the format so discovery is skipped
      SignaturesAdapter.maybe_put_signature_format(host, :rfc9421)

      with_mock ActivityPub.Federator.HTTP,
        post: fn ^inbox, _body, headers ->
          header_names = Enum.map(headers, fn {k, _v} -> String.downcase(k) end)

          # RFC 9421 should include signature-input and content-digest headers
          assert "signature-input" in header_names
          assert "content-digest" in header_names

          {:ok, %{status: 202, headers: []}}
        end do
        result =
          APPublisher.publish_one(%{
            json: ~s[{"type":"Create"}],
            actor: ap_actor,
            inbox: inbox,
            id: "https://localhost/activities/test-rfc"
          })

        assert {:ok, _} = result
      end
    end

    # NodeBB compares a `digest` header, whenever one is present, with the RFC 3230 form of the body's hash (`SHA-256=<base64>`), and refuses the request with a 400 when it differs. An RFC 9421 request signs `content-digest` (`sha-256=:<base64>:`, RFC 9530) and has no need of `digest`, but must not send one in the wrong form. Found against activitypub.space on 20 October: the first request to it (a `Follow`) went out draft-cavage and was accepted, its `Accept-Signature` answer then moved the host to RFC 9421, and every later request was refused.
    test "an RFC 9421 delivery sends no digest header that disagrees with the body" do
      actor = local_actor()
      {:ok, ap_actor} = ActivityPub.Actor.get_cached(username: actor.username)

      host = "rfc-digest-#{System.unique_integer([:positive])}.example.com"
      inbox = "https://#{host}/inbox"
      json = ~s[{"type":"Create"}]

      SignaturesAdapter.maybe_put_signature_format(host, :rfc9421)

      with_mock ActivityPub.Federator.HTTP,
        post: fn ^inbox, body, headers ->
          headers = Map.new(headers, fn {k, v} -> {String.downcase(k), v} end)
          hash = Base.encode64(:crypto.hash(:sha256, body))

          assert headers["content-digest"] == "sha-256=:#{hash}:",
                 "control: the RFC 9530 digest that the signature covers is right"

          case headers["digest"] do
            nil ->
              :ok

            digest ->
              assert digest == "SHA-256=#{hash}",
                     "a `digest` header is RFC 3230, `SHA-256=<base64>`, and not the RFC 9530 value, got #{inspect(digest)}"
          end

          {:ok, %{status: 202, headers: []}}
        end do
        assert {:ok, _} =
                 APPublisher.publish_one(%{
                   json: json,
                   actor: ap_actor,
                   inbox: inbox,
                   id: "https://localhost/activities/test-rfc-digest"
                 })
      end
    end

    test "uses draft-cavage signing when host format is :cavage" do
      actor = local_actor()
      {:ok, ap_actor} = ActivityPub.Actor.get_cached(username: actor.username)

      host = "cavage-pub-#{System.unique_integer([:positive])}.example.com"
      inbox = "https://#{host}/inbox"

      # Pre-cache as cavage
      SignaturesAdapter.maybe_put_signature_format(host, :cavage)

      with_mock ActivityPub.Federator.HTTP,
        post: fn ^inbox, _body, headers ->
          header_names = Enum.map(headers, fn {k, _v} -> String.downcase(k) end)

          # Cavage should include signature but NOT signature-input
          assert "signature" in header_names
          refute "signature-input" in header_names

          {:ok, %{status: 202, headers: []}}
        end do
        result =
          APPublisher.publish_one(%{
            json: ~s[{"type":"Create"}],
            actor: ap_actor,
            inbox: inbox,
            id: "https://localhost/activities/test-cavage"
          })

        assert {:ok, _} = result
      end
    end

    test "defaults to cavage for unknown hosts" do
      actor = local_actor()
      {:ok, ap_actor} = ActivityPub.Actor.get_cached(username: actor.username)

      host = "unknown-pub-#{System.unique_integer([:positive])}.example.com"
      inbox = "https://#{host}/inbox"

      # Mark discovery as attempted so it doesn't try HTTP.get for WebFinger
      ActivityPub.Instances.put_host_cache(host, :discovery, true)

      with_mock ActivityPub.Federator.HTTP,
        post: fn ^inbox, _body, headers ->
          header_names = Enum.map(headers, fn {k, _v} -> String.downcase(k) end)

          # Should default to cavage (no signature-input)
          refute "signature-input" in header_names

          {:ok, %{status: 202, headers: []}}
        end do
        result =
          APPublisher.publish_one(%{
            json: ~s[{"type":"Create"}],
            actor: ap_actor,
            inbox: inbox,
            id: "https://localhost/activities/test-default"
          })

        assert {:ok, _} = result
      end
    end

    test "falls back to cavage when RFC 9421 signing fails" do
      actor = local_actor()
      {:ok, ap_actor} = ActivityPub.Actor.get_cached(username: actor.username)

      host = "fallback-#{System.unique_integer([:positive])}.example.com"
      inbox = "https://#{host}/inbox"

      SignaturesAdapter.maybe_put_signature_format(host, :rfc9421)

      # Mock Keys.sign/3 to fail for rfc9421; Keys.sign/2 (cavage) passes through
      with_mocks [
        {ActivityPub.Safety.Keys, [:passthrough],
         sign: fn _actor, _headers, _opts ->
           {:error, "test rfc9421 failure"}
         end},
        {ActivityPub.Federator.HTTP, [],
         post: fn ^inbox, _body, _headers ->
           {:ok, %{status: 202, headers: []}}
         end}
      ] do
        result =
          APPublisher.publish_one(%{
            json: ~s[{"type":"Create"}],
            actor: ap_actor,
            inbox: inbox,
            id: "https://localhost/activities/test-fallback"
          })

        # Should still succeed via cavage fallback
        assert {:ok, _} = result
      end
    end

    test "caches Accept-Signature from successful response" do
      actor = local_actor()
      {:ok, ap_actor} = ActivityPub.Actor.get_cached(username: actor.username)

      host = "accept-cache-#{System.unique_integer([:positive])}.example.com"
      inbox = "https://#{host}/inbox"

      # Mark discovery as attempted so it doesn't try HTTP.get for WebFinger
      ActivityPub.Instances.put_host_cache(host, :discovery, true)

      with_mock ActivityPub.Federator.HTTP,
        post: fn ^inbox, _body, _headers ->
          {:ok, %{status: 200, headers: [{"Accept-Signature", "sig1=()"}]}}
        end do
        APPublisher.publish_one(%{
          json: ~s[{"type":"Create"}],
          actor: ap_actor,
          inbox: inbox,
          id: "https://localhost/activities/test-accept-cache"
        })
      end

      assert SignaturesAdapter.get_signature_format(host) == :rfc9421
    end
  end

  # Which key signs an RFC 9421 delivery: Ed25519 or ML-DSA only to a host known to verify it, RSA to everyone else. ML-DSA at the instance's level if the host takes it, else at the lowest higher level it takes (making that key), never a lower one.
  describe "the key an RFC 9421 delivery is signed with" do
    setup do
      %{username: username} = local_actor()
      {:ok, ap_actor} = ActivityPub.Actor.get_cached(username: username)
      {:ok, ap_actor} = ActivityPub.Safety.Keys.ensure_keys_present(ap_actor)
      %{actor: ap_actor}
    end

    # delivers to a host known to verify `algs`, and returns the keyid and alg it was signed with, after checking the signature verifies with the key we publish under that keyid
    defp delivered_with(actor, algs) do
      host = "algs-#{System.unique_integer([:positive])}.example.com"
      inbox = "https://#{host}/inbox"
      SignaturesAdapter.maybe_put_signature_format(host, :rfc9421)
      if algs != [], do: SignaturesAdapter.maybe_put_signature_algs(host, algs)

      test_pid = self()

      with_mock ActivityPub.Federator.HTTP,
        post: fn ^inbox, _body, headers ->
          send(test_pid, {:sent, Map.new(headers, fn {k, v} -> {String.downcase(k), v} end)})
          {:ok, %{status: 202, headers: []}}
        end do
        assert {:ok, _} =
                 APPublisher.publish_one(%{
                   json: ~s[{"type":"Create"}],
                   actor: actor,
                   inbox: inbox,
                   id: "https://localhost/activities/algs"
                 })
      end

      assert_received {:sent, headers}
      signature = HTTPSignatures.RFC9421.parse(headers["signature-input"], headers["signature"])

      {:ok, actor} = ActivityPub.Actor.get_cached(username: actor.username)
      public_key = published_key(actor, signature["keyId"])

      assert HTTPSignatures.RFC9421.verify(
               %{
                 "@method" => "POST",
                 "@scheme" => "https",
                 "@authority" => host,
                 "@path" => "/inbox",
                 "content-digest" => headers["content-digest"]
               },
               signature,
               public_key
             ),
             "the delivery's signature doesn't verify with the key published under its keyid"

      {signature["keyId"] |> String.split("#") |> List.last(), signature["algorithm"]}
    end

    # the key a receiver gets for a keyid of ours: `publicKey` for #main-key, else the Multikey in `assertionMethod`
    defp published_key(actor, key_id) do
      data = ActivityPub.Safety.Keys.add_public_key(actor, false).data

      if String.ends_with?(key_id, "#main-key") do
        {:ok, key} = ActivityPub.Safety.Keys.public_key_decode(data["publicKey"]["publicKeyPem"])
        key
      else
        entry = Enum.find(data["assertionMethod"], &(&1["id"] == key_id))
        assert entry, "#{key_id} is not published"

        case ActivityPub.Safety.Multibase.decode_multikey(entry["publicKeyMultibase"]) do
          {:ok, {:ed25519, raw}} -> {:ed_pub, :ed25519, raw}
          {:ok, {type, raw}} -> {:"ML-DSAPublicKey", type, raw}
        end
      end
    end

    defp stored_keys(actor) do
      {:ok, %{keys: keys}} = ActivityPub.Federator.Adapter.get_actor_by_username(actor.username)
      keys
    end

    test "control: a host that verifies RFC 9421 but whose algorithms we don't know gets RSA, as before",
         %{actor: actor} do
      assert delivered_with(actor, []) == {"main-key", nil}
    end

    test "a host that verifies ML-DSA-44 gets ML-DSA-44", %{actor: actor} do
      assert delivered_with(actor, ["ml-dsa-44"]) == {"ml-dsa-44-key", "ml-dsa-44"}
    end

    # Ed25519 comes after RSA in the built-in order: 256-bit curves are the ones the NSA's December 2026 advisory expects to fall first, and every host verifies RSA
    test "a host that verifies only Ed25519 gets RSA, by default", %{actor: actor} do
      assert delivered_with(actor, ["ed25519"]) == {"main-key", nil}
    end

    test "with Ed25519 preferred, a host that verifies only Ed25519 gets Ed25519", %{actor: actor} do
      clear_config([:http_signature_algs], prefer: ["ed25519"], disabled: [])

      assert delivered_with(actor, ["ed25519"]) == {"ed25519-key", "ed25519"}
    end

    test "a preferred algorithm comes before the built-in order", %{actor: actor} do
      clear_config([:http_signature_algs], prefer: ["ml-dsa-65"], disabled: [])

      assert delivered_with(actor, ["ml-dsa-44", "ml-dsa-65"]) == {"ml-dsa-65-key", "ml-dsa-65"}
    end

    test "a disabled algorithm is not signed with", %{actor: actor} do
      clear_config([:http_signature_algs], prefer: [], disabled: ["ml-dsa-44"])

      assert delivered_with(actor, ["ml-dsa-44"]) == {"main-key", nil}
    end

    test "RSA disabled is still the last resort, as some hosts verify nothing else", %{
      actor: actor
    } do
      clear_config([:http_signature_algs], prefer: [], disabled: ["rsa-v1_5-sha256"])

      assert delivered_with(actor, []) == {"main-key", nil}
    end

    # the search stops at RSA only while it is on: off, what comes after it is signed with
    test "with RSA disabled, a host that verifies only Ed25519 gets Ed25519", %{actor: actor} do
      clear_config([:http_signature_algs], prefer: [], disabled: ["rsa-v1_5-sha256"])

      assert delivered_with(actor, ["ed25519"]) == {"ed25519-key", "ed25519"}
    end

    # the config holds changes to the built-in order, so an instance that set some still gets what a later release adds to it
    test "an algorithm a release adds to the built-in order is used on an instance that changed the order" do
      clear_config([:http_signature_algs], prefer: ["ml-dsa-65"], disabled: ["ml-dsa-87"])

      built_in = ["ml-dsa-44", "ml-dsa-65", "ml-dsa-87", "rsa-v1_5-sha256", "ed25519"]

      assert SignaturesAdapter.signature_algs(built_in ++ ["slh-dsa-future"]) ==
               ["ml-dsa-65", "ml-dsa-44", "rsa-v1_5-sha256", "ed25519", "slh-dsa-future"]

      assert SignaturesAdapter.signature_algs() ==
               ["ml-dsa-65", "ml-dsa-44", "rsa-v1_5-sha256", "ed25519"]
    end

    test "a host that verifies both gets ML-DSA", %{actor: actor} do
      assert delivered_with(actor, ["ed25519", "ml-dsa-44"]) == {"ml-dsa-44-key", "ml-dsa-44"}
    end

    test "a host that verifies only a higher level gets that level, with a key made for it, and the next delivery makes none",
         %{actor: actor} do
      assert delivered_with(actor, ["ml-dsa-65"]) == {"ml-dsa-65-key", "ml-dsa-65"}

      stored = stored_keys(actor)
      assert Map.has_key?(ActivityPub.Safety.Keys.mldsa_keys_from_pem(stored), "ml-dsa-65")

      assert delivered_with(actor, ["ml-dsa-65"]) == {"ml-dsa-65-key", "ml-dsa-65"}
      assert stored_keys(actor) == stored
    end

    test "of the higher levels a host verifies, the lowest", %{actor: actor} do
      assert delivered_with(actor, ["ml-dsa-87", "ml-dsa-65"]) == {"ml-dsa-65-key", "ml-dsa-65"}
    end

    test "a host that verifies only a level we don't sign with gets Ed25519 if preferred, else RSA",
         %{
           actor: actor
         } do
      clear_config([:http_signature_algs],
        prefer: ["ml-dsa-65", "ed25519"],
        disabled: ["ml-dsa-44"]
      )

      assert delivered_with(actor, ["ml-dsa-44"]) == {"main-key", nil}
      assert delivered_with(actor, ["ml-dsa-44", "ed25519"]) == {"ed25519-key", "ed25519"}

      refute Map.has_key?(
               ActivityPub.Safety.Keys.mldsa_keys_from_pem(stored_keys(actor)),
               "ml-dsa-44"
             )
    end

    # what it meant before the order was configurable: the actor's level, preferred first
    test "a set pq_signature_level is preferred first", %{actor: actor} do
      clear_config([:pq_signature_level], "ml-dsa-65")

      assert delivered_with(actor, ["ml-dsa-44", "ml-dsa-65"]) == {"ml-dsa-65-key", "ml-dsa-65"}
    end

    test "a key already made at the level a host verifies is used, with no write", %{actor: actor} do
      {:ok, _} = ActivityPub.Safety.Keys.mldsa_keypair(actor, "ml-dsa-87")
      {:ok, actor} = ActivityPub.Actor.get_cached(username: actor.username)
      stored = stored_keys(actor)

      assert delivered_with(actor, ["ml-dsa-87"]) == {"ml-dsa-87-key", "ml-dsa-87"}
      assert stored_keys(actor) == stored
    end

    # OTP 29.1.2 has ML-DSA but can't PEM-encode the private keys it generates (`{:asn1, {:invalid_choice_type, :expandedkey}}`, fixed in 29.1.3), so the key can't be stored
    test "a host that verifies ML-DSA gets RSA if the ML-DSA key can't be stored, and nothing is stored",
         %{actor: actor} do
      stored = stored_keys(actor)

      with_mock :public_key, [:passthrough, :unstick],
        pem_entry_encode: fn
          type, {:"ML-DSAPrivateKey", _, _, _} ->
            :erlang.error({:asn1, {{:invalid_choice_type, :expandedkey}, [{type, []}]}})

          type, key ->
            :meck.passthrough([type, key])
        end do
        assert delivered_with(actor, ["ml-dsa-44"]) == {"main-key", nil}
      end

      assert stored_keys(actor) == stored
    end

    test "a signed fetch makes the same choice", %{actor: actor} do
      host = "fetch-algs-#{System.unique_integer([:positive])}.example.com"
      SignaturesAdapter.maybe_put_signature_format(host, :rfc9421)
      SignaturesAdapter.maybe_put_signature_algs(host, ["ml-dsa-44"])

      headers =
        ActivityPub.Safety.Keys.maybe_add_fetch_signature_headers([], "https://#{host}/objects/1",
          current_actor: {:ok, actor}
        )
        |> Map.new()

      assert headers["signature-input"] =~
               ~s(keyid="#{actor.data["id"]}#ml-dsa-44-key";alg="ml-dsa-44")
    end
  end

  # an order an admin sets (eg. in the instance settings) is saved as the `prefer` that gives it back, as short as it can be, so what a later release adds to the built-in order still takes its place
  describe "prefer_for/1" do
    @rsa "rsa-v1_5-sha256"

    test "the built-in order needs no preference" do
      assert SignaturesAdapter.prefer_for([
               "ml-dsa-44",
               "ml-dsa-65",
               "ml-dsa-87",
               @rsa,
               "ed25519"
             ]) ==
               []
    end

    test "an algorithm moved to the top is the only preference" do
      assert SignaturesAdapter.prefer_for([
               "ed25519",
               "ml-dsa-44",
               "ml-dsa-65",
               "ml-dsa-87",
               @rsa
             ]) ==
               ["ed25519"]

      assert SignaturesAdapter.prefer_for([
               "ml-dsa-65",
               "ml-dsa-44",
               "ml-dsa-87",
               @rsa,
               "ed25519"
             ]) ==
               ["ml-dsa-65"]
    end

    test "an algorithm moved after RSA needs everything before RSA, and RSA" do
      assert SignaturesAdapter.prefer_for([
               "ml-dsa-65",
               "ml-dsa-87",
               @rsa,
               "ml-dsa-44",
               "ed25519"
             ]) ==
               ["ml-dsa-65", "ml-dsa-87", @rsa]
    end

    test "an order without some algorithms (disabled) is matched among the others" do
      assert SignaturesAdapter.prefer_for(["ml-dsa-65", "ml-dsa-87", @rsa, "ed25519"]) == []
    end

    test "the preference gives the order back, up to RSA" do
      clear_config([:pq_signature_level], nil)

      for order <- [
            ["ml-dsa-44", "ml-dsa-65", "ml-dsa-87", @rsa, "ed25519"],
            ["ed25519", "ml-dsa-87", "ml-dsa-44", "ml-dsa-65", @rsa],
            ["ml-dsa-87", @rsa, "ml-dsa-44", "ml-dsa-65", "ed25519"]
          ] do
        clear_config([:http_signature_algs],
          prefer: SignaturesAdapter.prefer_for(order),
          disabled: []
        )

        up_to_rsa = &Enum.take(&1, Enum.find_index(&1, fn alg -> alg == @rsa end) + 1)
        assert up_to_rsa.(SignaturesAdapter.signature_algs()) == up_to_rsa.(order)
      end
    end
  end
end
