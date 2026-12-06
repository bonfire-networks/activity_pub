defmodule ActivityPub.Safety.MLDSAKeyTest do
  @moduledoc """
  A local actor's ML-DSA key, for RFC 9421 HTTP signatures to servers that verify ML-DSA. Unlike the Ed25519 key it can't be derived from the RSA key (OTP can't compute an ML-DSA public key from a seed), so it is generated once, on first use, and stored as more PEM blocks after the RSA key in the same text. The level (ML-DSA-44, 65 or 87) is an instance setting; a key made at another level is kept, and stays published, so signatures made with it still verify.
  """
  use ActivityPub.DataCase, async: false

  import ActivityPub.Factory

  alias ActivityPub.Actor
  alias ActivityPub.Safety.Keys
  alias ActivityPub.Safety.Multibase

  # OTP has ML-DSA only when the OpenSSL it was built against does (3.5 or later). The tag only when it lacks it: `--exclude skip` excludes on the tag being there, whatever its value.
  if :mldsa44 not in :crypto.supports(:public_keys), do: @moduletag(:skip)

  # a local actor that has its RSA key, loaded fresh
  defp actor! do
    %{username: username} = local_actor()
    {:ok, actor} = Actor.get_cached(username: username)
    {:ok, actor} = Keys.ensure_keys_present(actor)
    actor
  end

  # the actor's key text as stored now, past any cache
  defp stored_keys(%{username: username}) do
    {:ok, %{keys: keys}} = ActivityPub.Federator.Adapter.get_actor_by_username(username)
    keys
  end

  defp pem_types(keys), do: keys |> :public_key.pem_decode() |> Enum.map(&elem(&1, 0))

  defp assertion_ids(actor),
    do:
      Keys.add_public_key(actor, false).data["assertionMethod"]
      |> List.wrap()
      |> Enum.map(& &1["id"])

  describe "mldsa_keypair/1" do
    test "makes an ML-DSA-44 key by default, stores it after the RSA key, and leaves the RSA key as it was" do
      actor = actor!()
      before = stored_keys(actor)
      assert pem_types(before) == [:RSAPrivateKey]

      assert {:ok, %{level: "ml-dsa-44", public: {:"ML-DSAPublicKey", :mldsa44, _} = public}} =
               Keys.mldsa_keypair(actor)

      stored = stored_keys(actor)
      assert pem_types(stored) == [:RSAPrivateKey, :PrivateKeyInfo, :SubjectPublicKeyInfo]
      assert Keys.keypair_from_pem(stored) == Keys.keypair_from_pem(before)

      assert {:ok, %{public: ^public}} = Keys.mldsa_keypair(actor)
    end

    test "asking again gives the same key and writes nothing" do
      actor = actor!()
      {:ok, first} = Keys.mldsa_keypair(actor)
      stored = stored_keys(actor)

      # the struct we hold still has the RSA key only: what is stored is asked, not the struct
      assert {:ok, ^first} = Keys.mldsa_keypair(actor)
      assert stored_keys(actor) == stored
    end

    test "the key signs, and its public key verifies what it signed" do
      {:ok, %{private: private, public: public}} = Keys.mldsa_keypair(actor!())

      signature = :public_key.sign("what is signed", :none, private)
      assert :public_key.verify("what is signed", :none, signature, public)
      refute :public_key.verify("what is signed!", :none, signature, public)
    end

    test "makes a key at the instance's level" do
      clear_config([:pq_signature_level], "ml-dsa-65")

      assert {:ok, %{level: "ml-dsa-65", public: {:"ML-DSAPublicKey", :mldsa65, _}}} =
               Keys.mldsa_keypair(actor!())
    end

    test "a key at another level is kept, and asking for the first level again gives it back without a write" do
      actor = actor!()
      {:ok, %{public: public44}} = Keys.mldsa_keypair(actor, "ml-dsa-44")
      {:ok, %{public: public65}} = Keys.mldsa_keypair(actor, "ml-dsa-65")

      stored = stored_keys(actor)
      assert length(pem_types(stored)) == 5

      assert {:ok, %{public: ^public44}} = Keys.mldsa_keypair(actor, "ml-dsa-44")
      assert {:ok, %{public: ^public65}} = Keys.mldsa_keypair(actor, "ml-dsa-65")
      assert stored_keys(actor) == stored
    end

    test "several requests making the key at once all get the one that was stored" do
      actor = actor!()

      results =
        1..4
        |> Enum.map(fn _ -> Task.async(fn -> Keys.mldsa_keypair(actor) end) end)
        |> Enum.map(&Task.await(&1, 30_000))

      publics = Enum.map(results, fn {:ok, %{public: public}} -> public end)
      assert length(Enum.uniq(publics)) == 1

      stored = stored_keys(actor)
      assert Enum.count(pem_types(stored), &(&1 == :PrivateKeyInfo)) == 1
      assert {:ok, %{public: public}} = Keys.mldsa_keypair(actor)
      assert [public] == Enum.uniq(publics)
    end

    test "the actor's level is the first ML-DSA level of the signing order" do
      assert Keys.mldsa_level() == "ml-dsa-44"

      clear_config([:http_signature_algs], prefer: ["ed25519", "ml-dsa-87"], disabled: [])
      assert Keys.mldsa_level() == "ml-dsa-87"

      clear_config([:http_signature_algs], prefer: [], disabled: ["ml-dsa-44"])
      assert Keys.mldsa_level() == "ml-dsa-65"
    end

    test "a level that isn't one of the three is refused" do
      assert {:error, :unsupported_level} = Keys.mldsa_keypair(actor!(), "ml-dsa-1024")
    end

    test "a remote actor has none" do
      assert {:error, :not_a_local_actor} =
               Keys.mldsa_keypair(%Actor{local: false, keys: nil, data: %{}})
    end
  end

  describe "the actor document" do
    test "lists no ML-DSA key before one is made, and showing it makes none" do
      actor = actor!()
      stored = stored_keys(actor)

      refute Enum.any?(assertion_ids(actor), &(&1 =~ "#ml-dsa"))
      assert stored_keys(actor) == stored
    end

    # ML-DSA keys base64url, as the W3C quantum-resistant draft and FEP-521b say and as tootik and Pixelfed publish them (every ML-DSA reader takes both); the Ed25519 key stays base58btc, the only one Friendica, Hubzilla, streams and forte read
    test "lists each stored ML-DSA key as a Multikey next to the Ed25519 key, ML-DSA base64url and Ed25519 base58btc by default" do
      actor = actor!()
      {:ok, %{public: {_, _, raw44}}} = Keys.mldsa_keypair(actor, "ml-dsa-44")
      {:ok, %{public: {_, _, raw65}}} = Keys.mldsa_keypair(actor, "ml-dsa-65")
      {:ok, actor} = Actor.get_cached(username: actor.username)

      id = actor.data["id"]
      data = Keys.add_public_key(actor, false).data
      entries = data["assertionMethod"]

      assert Enum.map(entries, & &1["id"]) |> Enum.sort() ==
               Enum.sort([id <> "#ed25519-key", id <> "#ml-dsa-44-key", id <> "#ml-dsa-65-key"])

      # the same keys sign HTTP requests, so `authentication` names each of them (CID 1.0), by reference to its entry above
      assert Enum.sort(List.wrap(data["authentication"])) ==
               Enum.map(entries, & &1["id"]) |> Enum.sort()

      for {fragment, level, raw} <- [
            {"#ml-dsa-44-key", :mldsa44, raw44},
            {"#ml-dsa-65-key", :mldsa65, raw65}
          ] do
        entry = Enum.find(entries, &(&1["id"] == id <> fragment))

        assert entry["type"] == "Multikey"
        assert entry["controller"] == id
        assert "u" <> _ = entry["publicKeyMultibase"]
        assert Multibase.decode_multikey(entry["publicKeyMultibase"]) == {:ok, {level, raw}}
      end

      assert "z6Mk" <> _ =
               Enum.find(entries, &(&1["id"] == id <> "#ed25519-key"))["publicKeyMultibase"]
    end

    test "writes ML-DSA keys base58btc when configured" do
      clear_config([:mldsa_multikey_encoding], :base58btc)

      actor = actor!()
      {:ok, %{public: {_, _, raw}}} = Keys.mldsa_keypair(actor)
      {:ok, actor} = Actor.get_cached(username: actor.username)

      entry =
        Keys.add_public_key(actor, false).data["assertionMethod"]
        |> Enum.find(&(&1["id"] =~ "#ml-dsa-44-key"))

      assert "z" <> _ = entry["publicKeyMultibase"]
      assert Multibase.decode_multikey(entry["publicKeyMultibase"]) == {:ok, {:mldsa44, raw}}
    end
  end
end
