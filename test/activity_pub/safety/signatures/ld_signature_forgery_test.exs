defmodule ActivityPub.Safety.LdSignatureForgeryTest do
  @moduledoc """
  An LD signature vouches only for the document it was made over. A document whose JSON-LD expansion silently loses part of it (a node whose id is not a valid absolute IRI, a property with no term definition) can still give the signed RDF graph, while its JSON says something else: so a signature verifies only when nothing was lost, and what is acted on is what was signed.

  The shapes: the signer's genuine activity hidden under a node that expansion drops, next to a different activity (by the same actor) at the top level.
  """
  use ActivityPub.DataCase, async: false

  import ActivityPub.Factory
  import ActivityPub.Test.LinkedDataSignatureHelpers

  alias ActivityPub.Federator.Worker.ReceiverHelpers
  alias ActivityPub.Object
  alias ActivityPub.Safety.LinkedDataSignatures

  @context ["https://www.w3.org/ns/activitystreams", "https://w3id.org/security/v1"]
  @public "https://www.w3.org/ns/activitystreams#Public"

  setup do
    verify_ld_signatures!()
    Tesla.Mock.mock(fn %{method: :get} -> %Tesla.Env{status: 404, body: ""} end)

    n = System.unique_integer([:positive])
    alice = rsa_signer!("https://ld-forge-#{n}.local/users/alice")
    # a note we hold, so a boost of it can be stored
    bob_note = insert(:note).data["id"]

    %{alice: alice, bob_note: bob_note}
  end

  defp announce(%{ap_id: alice_id}, note_id) do
    %{
      "id" => alice_id <> "/statuses/1/activity",
      "type" => "Announce",
      "actor" => alice_id,
      "published" => "2026-11-21T06:43:24Z",
      "to" => [@public],
      "cc" => [alice_id <> "/followers"],
      "object" => note_id
    }
  end

  # what Alice really sent and signed: taking her boost back
  defp signed_undo(%{ap_id: alice_id} = alice, note_id) do
    %{
      "@context" => @context,
      "id" => alice_id <> "#announces/1/undo",
      "type" => "Undo",
      "actor" => alice_id,
      "to" => [@public],
      "object" => announce(alice, note_id)
    }
    |> ld_sign(alice)
  end

  # her boost at the top level, the signed Undo (now pointing at it by id) hidden under a node expansion drops, her signature kept: the RDF graph is the signed one
  defp undo_replay(alice, note_id, hide) do
    undo = signed_undo(alice, note_id)
    boost = announce(alice, note_id)
    hidden_undo = undo |> Map.drop(["@context", "signature"]) |> Map.put("object", boost["id"])

    @context
    |> then(&Map.put(boost, "@context", &1))
    |> Map.merge(hide.(boost["id"], hidden_undo))
    |> Map.put("signature", undo["signature"])
  end

  defp hidden_under_id(suffix) do
    fn boost_id, hidden ->
      %{"instrument" => %{"id" => boost_id <> "#hidden" <> suffix, "generator" => hidden}}
    end
  end

  defp hidden_under_undefined_term, do: fn _boost_id, hidden -> %{"zz" => hidden} end

  # a Create she never sent at the top level, under an id expansion drops, with her signed Create hidden beside it
  defp create_replay(%{ap_id: alice_id} = alice) do
    signed =
      %{
        "@context" => @context,
        "id" => alice_id <> "/statuses/2/activity",
        "type" => "Create",
        "actor" => alice_id,
        "to" => [@public],
        "object" => %{
          "id" => alice_id <> "/statuses/2",
          "type" => "Note",
          "attributedTo" => alice_id,
          "to" => [@public],
          "content" => "<p>what alice wrote</p>"
        }
      }
      |> ld_sign(alice)

    %{
      "@context" => @context,
      "id" => alice_id <> "/statuses/3/activity^",
      "type" => "Create",
      "actor" => alice_id,
      "to" => [@public],
      "object" => %{
        "id" => alice_id <> "/statuses/3^",
        "type" => "Note",
        "attributedTo" => alice_id,
        "to" => [@public],
        "content" => "<p>what alice never wrote</p>"
      },
      "generator" => Map.drop(signed, ["@context", "signature"]),
      "signature" => signed["signature"]
    }
  end

  # her boost at the top level, the signed Undo attached to it under an alias of a keyword that links nodes without nesting them (`@reverse`, `@included`), so nothing is dropped and the RDF graph is still the signed one
  defp undo_under_alias(alice, note_id, keyword) do
    undo = signed_undo(alice, note_id)
    boost = announce(alice, note_id)
    hidden_undo = undo |> Map.drop(["@context", "signature"]) |> Map.put("object", boost["id"])

    linked =
      case keyword do
        "@reverse" -> %{"object" => Map.delete(hidden_undo, "object")}
        "@included" -> [hidden_undo]
      end

    boost
    |> Map.put("@context", @context ++ [%{"linked" => keyword}])
    |> Map.put("linked", linked)
    |> Map.put("signature", undo["signature"])
  end

  @relay_headers %{"signature" => ~s(keyId="https://relay.local/actor#main-key",signature="x")}

  describe "controls" do
    test "the genuine signed Undo verifies", %{alice: alice, bob_note: note} do
      alice_id = alice.ap_id
      undo = signed_undo(alice, note)
      assert {:ok, ^alice_id} = LinkedDataSignatures.verify(undo)
    end

    test "the boost with a valid id for the hiding node does not verify", %{
      alice: alice,
      bob_note: note
    } do
      assert {:error, _} =
               LinkedDataSignatures.verify(undo_replay(alice, note, hidden_under_id("")))
    end
  end

  describe "a value the RDF conversion drops" do
    # a language-tagged value whose tag isn't valid BCP47 doesn't become RDF, so it isn't covered by the signature: text added under such a tag after signing would pass as signed
    test "content added after signing under a language tag that isn't valid BCP47", %{
      alice: alice
    } do
      alice_id = alice.ap_id

      signed =
        %{
          "@context" => @context,
          "id" => alice_id <> "/statuses/4",
          "type" => "Note",
          "attributedTo" => alice_id,
          "content" => "<p>what alice wrote</p>"
        }
        |> ld_sign(alice)

      assert {:ok, ^alice_id} = LinkedDataSignatures.verify(signed)

      assert {:error, _} =
               signed
               |> Map.put("contentMap", %{"en_US" => "<p>what alice never wrote</p>"})
               |> LinkedDataSignatures.verify()
    end
  end

  # Alice's genuine signed Create of a note
  defp signed_create(%{ap_id: alice_id} = alice, n) do
    %{
      "@context" => @context,
      "id" => alice_id <> "/statuses/#{n}/activity",
      "type" => "Create",
      "actor" => alice_id,
      "to" => [@public],
      "object" => %{
        "id" => alice_id <> "/statuses/#{n}",
        "type" => "Note",
        "attributedTo" => alice_id,
        "to" => [@public],
        "content" => "<p>what alice wrote</p>"
      }
    }
    |> ld_sign(alice)
  end

  # `sensitive` isn't in the contexts above (Mastodon defines it inline), so under the ActivityStreams context's `"@vocab": "_:"` it becomes a blank node as property, which the RDF conversion drops: it isn't covered by the signature
  describe "a key the signer's context doesn't define" do
    test "is taken out where it is, and the rest verifies", %{alice: alice} do
      alice_id = alice.ap_id

      altered =
        signed_create(alice, 5)
        |> Map.put("sensitive", true)
        |> put_in(["object", "sensitive"], true)

      assert {:error, :partially_unsigned} = LinkedDataSignatures.verify(altered)
      assert {:ok, ^alice_id, verified} = LinkedDataSignatures.verify_document(altered)

      refute Map.has_key?(verified, "sensitive")
      refute Map.has_key?(verified["object"], "sensitive")
      assert verified["object"]["content"] == "<p>what alice wrote</p>"
    end

    test "delivered by someone else, the note is stored as Alice's without it", %{alice: alice} do
      altered = signed_create(alice, 6) |> put_in(["object", "sensitive"], true)

      assert {:ok, _} = ReceiverHelpers.maybe_process_unsigned(@relay_headers, altered)

      assert {:ok, %Object{data: note}} = Object.get_cached(ap_id: altered["object"]["id"])
      refute note["sensitive"], "a key added after signing was stored as signed"
    end

    test "control: defined in the context it changes what was signed, and is refused", %{
      alice: alice
    } do
      altered =
        signed_create(alice, 7)
        |> Map.put("@context", @context ++ [%{"sensitive" => "as:sensitive"}])
        |> put_in(["object", "sensitive"], true)

      assert {:error, _} = LinkedDataSignatures.verify(altered)
    end
  end

  describe "a signed activity hidden under a dropped node does not verify the activity beside it" do
    for {name, suffix} <- [caret: "^", brace: "{", space: " "] do
      test "a hiding node id ending in #{inspect(suffix)} (#{name})", %{
        alice: alice,
        bob_note: note
      } do
        assert {:error, _} =
                 LinkedDataSignatures.verify(
                   undo_replay(alice, note, hidden_under_id(unquote(suffix)))
                 )
      end
    end

    test "a hiding property with no term definition", %{alice: alice, bob_note: note} do
      assert {:error, _} =
               LinkedDataSignatures.verify(
                 undo_replay(alice, note, hidden_under_undefined_term())
               )
    end

    test "a Create under ids that are not valid IRIs", %{alice: alice} do
      assert {:error, _} = LinkedDataSignatures.verify(create_replay(alice))
    end
  end

  describe "the signed activity linked to the one at the top level, with nothing dropped" do
    for keyword <- ["@reverse", "@included"] do
      test "under an alias of #{keyword}", %{alice: alice, bob_note: note} do
        assert {:error, _} =
                 LinkedDataSignatures.verify(undo_under_alias(alice, note, unquote(keyword)))
      end
    end
  end

  describe "a signature made by another server" do
    # https://mastodon.social/users/mayel's key, for the Create it signed in test/fixtures/ld_signed/mastodon.social-create.json
    @mastodon_social_key """
    -----BEGIN PUBLIC KEY-----
    MIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEAqzvQ+h3XZw1KPZ/WOmV0
    sp5c4ovGRr15v02tMehkyNgx72SLezFjboz6Ny48DJxQ9pRVMj0bABzYGLiiVyIs
    A39WFrG0LwsUh75yaM8BkjK4+p75eTrS9PhKO85ZWrVX1AjbGb9gm8bLSMlN8Rmy
    rf//Kblp3hoYjPmudTVdIlHUItveqGHYvSEfe010c2fCIfYV6mO5zS5z1BHWfVP0
    d7fzRP/5TglVk/XsoipDSOvqgXJVrDRYcTJbXOiIm01stK11uoDFFtzZDTwU+cjt
    A4z/54O5wziqMR8W6Zimu9Ud7adre8rFtbEjX5nITm96drtJajBtJk51vzq3RAfs
    9QIDAQAB
    -----END PUBLIC KEY-----
    """

    test "a Create signed by Mastodon verifies" do
      ap_id = "https://mastodon.social/users/mayel"

      actor(
        ap_id: ap_id,
        data: %{
          "publicKey" => %{
            "id" => ap_id <> "#main-key",
            "owner" => ap_id,
            "publicKeyPem" => @mastodon_social_key
          }
        }
      )

      create =
        Path.join(
          :code.priv_dir(:activity_pub),
          "../test/fixtures/ld_signed/mastodon.social-create.json"
        )
        |> File.read!()
        |> Jason.decode!()

      assert {:ok, ^ap_id, _signed} = LinkedDataSignatures.verify_document(create)
    end
  end

  describe "delivered by someone else" do
    test "control: a boost Alice signed herself is stored as hers", %{
      alice: alice,
      bob_note: note
    } do
      boost = alice |> announce(note) |> Map.put("@context", @context) |> ld_sign(alice)

      assert {:ok, _} = ReceiverHelpers.maybe_process_unsigned(@relay_headers, boost)

      assert {:ok, %Object{authenticated: :ld_signature}} =
               Object.get_cached(ap_id: boost["id"])
    end

    test "the boost is not stored as Alice's", %{alice: alice, bob_note: note} do
      forged = undo_replay(alice, note, hidden_under_id("^"))

      ReceiverHelpers.maybe_process_unsigned(@relay_headers, forged)

      refute match?(
               {:ok, %Object{authenticated: :ld_signature}},
               Object.get_cached(ap_id: forged["id"])
             ),
             "a boost Alice never sent was stored on the strength of her signed Undo"
    end

    test "the Create is not stored as Alice's", %{alice: alice} do
      forged = create_replay(alice)

      ReceiverHelpers.maybe_process_unsigned(@relay_headers, forged)

      refute match?(
               {:ok, %Object{authenticated: :ld_signature}},
               Object.get_cached(ap_id: forged["object"]["id"])
             )

      refute match?(
               {:ok, %Object{authenticated: :ld_signature}},
               Object.get_cached(ap_id: forged["id"])
             )
    end
  end
end
