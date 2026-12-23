defmodule ActivityPub.Safety.Keys do
  @moduledoc """
  Handles RSA keys for Actors & helpers for HTTP signatures
  """

  import Untangle
  use Arrows

  alias ActivityPub.Config
  alias ActivityPub.Actor
  alias ActivityPub.Utils
  alias ActivityPub.Safety.Keys
  # alias ActivityPub.Safety.HTTP.Signatures
  # alias ActivityPub.Federator.Fetcher
  alias ActivityPub.Federator.Adapter
  alias ActivityPub.Safety.HTTP.Signatures, as: SignaturesAdapter

  alias ActivityPub.Safety.HKDF
  alias ActivityPub.Safety.Multibase

  @known_suffixes ["/publickey", "/main-key"]

  # separates the Ed25519 key from anything else made from the same RSA key; `v1` leaves room to derive another later
  @ed25519_label "bonfire ed25519 assertion key v1"

  # ML-DSA level (the RFC 9421 `alg` name) => {OTP key type, multicodec}
  @mldsa_levels %{
    "ml-dsa-44" => {:mldsa44, 0x1210},
    "ml-dsa-65" => {:mldsa65, 0x1211},
    "ml-dsa-87" => {:mldsa87, 0x1212}
  }

  @doc """
  Get the public key for given actor AP ID.
  """
  def get_public_key_for_ap_id(ap_id) do
    with {:ok, actor} <- Actor.get_cached(ap_id: ap_id),
         {:ok, public_key} <- public_key_from_data(actor) do
      {:ok, public_key}
    else
      e ->
        error(e)
    end
  end

  @doc """
  Fetches the remote public key for given actor AP ID.
  """
  def fetch_public_key_for_ap_id(ap_id) do
    with {:ok, actor} <- Actor.get_cached_or_fetch(ap_id: ap_id),
         {:ok, public_key} <- public_key_from_data(actor) do
      {:ok, public_key}
    else
      e ->
        error(e)
    end
  end

  def public_key_from_data(actor, key_id \\ nil)

  # publicKey is a list — find the one matching key_id (if provided), else take first
  def public_key_from_data(%{data: %{"publicKey" => keys}}, key_id)
      when is_list(keys) do
    key_obj =
      if is_binary(key_id),
        do: Enum.find(keys, List.first(keys), &(&1["id"] == key_id)),
        else: List.first(keys)

    case key_obj do
      %{"publicKeyPem" => pem} when is_binary(pem) -> {:ok, pem}
      _ -> {:error, "No valid publicKeyPem found in key list"}
    end
  end

  def public_key_from_data(
        %{
          data: %{
            "publicKey" => %{"publicKeyPem" => public_key_pem}
          }
        },
        _key_id
      )
      when is_binary(public_key_pem) do
    {:ok, public_key_pem}
  end

  def public_key_from_data(%{keys: "-----BEGIN PUBLIC KEY-----" <> _ = key} = _actor, _key_id) do
    {:ok, key}
  end

  def public_key_from_data(%{keys: keys} = _actor, _key_id) when not is_nil(keys) do
    public_key_from_private_key(%{keys: keys})
  end

  def public_key_from_data(data, _key_id) do
    error(data, "Public key not found")
  end

  defp public_key_from_private_key(%{keys: keys} = _actor) do
    with {:ok, _, public_key} <- keypair_from_pem(keys) do
      public_key = :public_key.pem_entry_encode(:SubjectPublicKeyInfo, public_key)

      # `:public_key.pem_encode/1` ends with a BLANK line (`-----END PUBLIC KEY-----\n\n`), which strict PEM parsers read as residual data starting another block and reject with "PEM error in pre-encapsulation boundary". Lemmy refuses our actor with exactly that, so it cannot verify our signatures. Lemmy, PieFed and Mbin all publish a single trailing newline or none. OpenSSL accepts either.
      # Trimming alone leaves NO line ending, so put exactly one back: RFC 7468 terminates the post-encapsulation boundary with an EOL, and one newline is what the implementations we federate with emit.
      public_key =
        :public_key.pem_encode([public_key]) |> String.trim_trailing() |> Kernel.<>("\n")

      {:ok, public_key}
    end
  end

  def add_public_key(actor, generate_if_missing \\ true)

  def add_public_key(%Actor{local: true, data: _} = actor, generate_if_missing) do
    with {:ok, actor} <-
           if(generate_if_missing, do: ensure_keys_present(actor), else: {:ok, actor}),
         {:ok, public_key} <- public_key_from_private_key(actor) do
      data =
        Map.merge(
          actor.data,
          %{
            "publicKey" => %{
              "id" => "#{actor.data["id"]}#main-key",
              "owner" => actor.data["id"],
              "publicKeyPem" => public_key
            }
          }
        )

      Map.put(actor, :data, put_verification_methods(data, actor))
    else
      e ->
        error(actor, "Could not add public key to actor: #{inspect(e)}")
        actor
    end
  end

  def add_public_key(actor, _) do
    e = "Skip adding public key on non-local or non-actor"
    warn(actor, e)
    # raise e
    actor
  end

  # FEP-521a: our derived Ed25519 key and stored ML-DSA keys as `Multikey`s in `assertionMethod`, where a verifier of an integrity proof (FEP-8b32) looks for them. The same keys sign our HTTP requests (RFC 9421), so `authentication` (CID 1.0) names them too, by id: a reference to the entry in `assertionMethod` (CID 1.0 §2.2.4), rather than a second copy of each key. The RSA key is a security/v1 `publicKey`, not a Multikey, and is not listed.
  # Merged into the entries the data already holds, by `id`: other keys (a client's, FEP-ae97) stay, and an entry under OUR key id is always our key, whatever the data held there (FEP-fe34: a server must not let a client set or change key objects).
  defp put_verification_methods(data, actor) do
    with {:ok, {public, _private}} <- ed25519_keypair(actor),
         id when is_binary(id) <- data["id"] do
      entry = %{
        "id" => id <> "#ed25519-key",
        "type" => "Multikey",
        "controller" => id,
        "publicKeyMultibase" =>
          Multibase.encode(Multibase.encode_varint(0xED) <> public, :base58btc)
      }

      ours = [entry | mldsa_assertion_methods(actor, id)]
      our_ids = Enum.map(ours, & &1["id"])

      others = fn key ->
        data[key]
        |> List.wrap()
        |> Enum.reject(&((is_map(&1) and &1["id"] in our_ids) or &1 in our_ids))
      end

      data
      |> Map.put("assertionMethod", others.("assertionMethod") ++ ours)
      |> Map.put("authentication", others.("authentication") ++ our_ids)
    else
      e ->
        warn(e, "Could not add our keys to the actor's assertionMethod and authentication")
        data
    end
  end

  # The ML-DSA keys the actor has stored, every level, as Multikeys (`#ml-dsa-44-key` and so on, the ids Pixelfed uses), so that signatures made with an older level still verify. None is made here: showing an actor, which anyone can ask for, never writes a key. `u` (base64url: the W3C quantum-resistant draft and FEP-521b; it seems every ML-DSA reader takes `z` too) unless configured otherwise.
  # Only the public blocks are decoded: this runs on every actor render, and the private ones are several KB each.
  defp mldsa_assertion_methods(%{keys: pem}, id) when is_binary(pem) do
    encoding = Config.get([:mldsa_multikey_encoding], :base64url)

    public_keys =
      pem
      |> :public_key.pem_decode()
      |> Enum.filter(&(elem(&1, 0) == :SubjectPublicKeyInfo))
      |> Enum.map(&:public_key.pem_entry_decode/1)

    for {level, {type, code}} <- Enum.sort(@mldsa_levels),
        {:"ML-DSAPublicKey", ^type, raw} <- [
          Enum.find(public_keys, &match?({:"ML-DSAPublicKey", ^type, _}, &1))
        ] do
      %{
        "id" => "#{id}##{level}-key",
        "type" => "Multikey",
        "controller" => id,
        "publicKeyMultibase" => Multibase.encode(Multibase.encode_varint(code) <> raw, encoding)
      }
    end
  end

  defp mldsa_assertion_methods(_actor, _id), do: []

  @doc """
  Checks if an actor struct has a non-nil keys field and generates a PEM if it doesn't.
  """
  def ensure_keys_present(%{keys: keys} = object) when is_binary(keys) do
    {:ok, object}
  end

  def ensure_keys_present(%{local: false} = object) do
    {:ok, object}
  end

  def ensure_keys_present(%Actor{data: %{"type" => type}} = actor) when type != "Tombstone" do
    # The struct we were given may be older than the actor's key: it stays keyless after a key is made and saved, so a caller that still holds it would make another and replace the saved one. So what is stored is asked first, around the cache, which can be as stale as the struct.
    case stored_keys(actor) do
      {:ok, stored} ->
        {:ok, stored}

      :none ->
        warn(actor, "actor has no keys and is local, generate new ones")

        with {:ok, pem} <- generate_rsa_pem(),
             {:ok, actor} <- save_new_keys(actor, pem),
             {:ok, actor} <- Actor.set_cache(actor) do
          {:ok, actor}
        else
          e -> error(e, "Could not generate or save keys")
        end
    end
  end

  def ensure_keys_present(object) do
    warn(object, "not an actor, so keys are not applicable")
    {:ok, object}
  end

  # Several requests can make a key for the same actor at once (the first signed requests of a new instance, all needing our service actor's key), and making one takes long enough that another request saves its key meanwhile. A key that replaced the saved one would leave the requests that use the other signing with a key no one can check. So the adapter is asked to save ours only if the actor has no key yet (`keep_stored_keys`), in one statement, and to return the actor with the key then stored: ours, or the one another request saved first. An adapter that doesn't know `keep_stored_keys` saves ours as any update would, and returns it.
  defp save_new_keys(actor, pem) do
    case Adapter.update_local_actor(actor, %{keys: pem, keep_stored_keys: true}) do
      {:ok, %{keys: keys} = saved} when is_binary(keys) -> {:ok, saved}
      {:ok, other} -> error(other, "the actor was returned without a key after saving one")
      e -> e
    end
  end

  # the actor as the host app has it now, if that one has a key
  defp stored_keys(%{username: username}) when is_binary(username) do
    case Adapter.get_actor_by_username(username) do
      {:ok, %{keys: keys} = stored} when is_binary(keys) -> {:ok, stored}
      _ -> :none
    end
  end

  defp stored_keys(_actor), do: :none

  def generate_rsa_pem() do
    key = :public_key.generate_key({:rsa, 2048, 65_537})
    entry = :public_key.pem_entry_encode(:RSAPrivateKey, key)
    pem = :public_key.pem_encode([entry]) |> String.trim_trailing()
    {:ok, pem}
  end

  @doc """
  The Ed25519 key of a local actor, for FEP-8b32 integrity proofs, as `{:ok, {public, private}}` (32 bytes each).

  It is derived, not stored: HKDF-SHA256 over the DER of the actor's RSA private key (the DER, not the PEM text, so line wrapping cannot change it), with no salt and a label, gives the seed. So it is the same every time, needs no migration, and changes if the RSA key does. The actor's id is not an input, so a move to another domain keeps the key. A local actor with no RSA key yet gets one first.

  `{:error, _}` for an actor that is not ours, or has no key.
  """
  def ed25519_keypair(%{local: true} = actor) do
    with {:ok, %{keys: pem}} when is_binary(pem) <- ensure_keys_present(actor),
         {:ok, private_key, _public_key} when not is_nil(private_key) <- keypair_from_pem(pem) do
      seed =
        HKDF.derive(
          :sha256,
          :public_key.der_encode(:RSAPrivateKey, private_key),
          32,
          "",
          @ed25519_label
        )

      {:ok, :crypto.generate_key(:eddsa, :ed25519, seed)}
    else
      other -> error(other, "no Ed25519 key for this actor")
    end
  end

  def ed25519_keypair(_actor), do: {:error, :not_a_local_actor}

  @doc "The ML-DSA level this instance makes keys at, as the RFC 9421 `alg` name (`\"ml-dsa-44\"` unless configured)."
  def mldsa_level,
    do:
      Enum.find(
        SignaturesAdapter.signature_algs(),
        "ml-dsa-44",
        &String.starts_with?(&1, "ml-dsa-")
      )

  @doc """
  The ML-DSA key of a local actor at a level (default: `mldsa_level/0`), as `{:ok, %{level: "ml-dsa-44", private: private, public: public}}` with the `:public_key` records, for RFC 9421 HTTP signatures.

  It can't be derived from the RSA key, as the Ed25519 key is: OTP can't compute an ML-DSA public key from a seed. So it is made the first time it is asked for, and stored as two more PEM blocks (PKCS#8 private, SubjectPublicKeyInfo public) after the RSA key, in the same text. A key at another level is kept, so a level change doesn't make signatures already sent unverifiable.

  `{:error, _}` for an actor that is not ours, a level other than the three, or an OTP without ML-DSA or that can't store its keys (29.1.2).
  """
  def mldsa_keypair(actor, level \\ mldsa_level())

  def mldsa_keypair(%{local: true} = actor, level) do
    with {:ok, type} <- mldsa_type(level) do
      # the key the struct holds, if it has it: this runs for every delivery signed with ML-DSA, so the stored keys are only asked for when it hasn't
      case mldsa_keys_from_pem(Map.get(actor, :keys)) do
        %{^level => key} -> {:ok, key}
        _ -> stored_mldsa_keypair(actor, level, type)
      end
    end
  end

  def mldsa_keypair(_actor, _level), do: {:error, :not_a_local_actor}

  # what is stored is asked, not the struct we were given: that can be older than a key another request has added since
  defp stored_mldsa_keypair(actor, level, type) do
    with {:ok, %{keys: pem} = stored} when is_binary(pem) <- stored_or_new_keys(actor) do
      case mldsa_keys_from_pem(pem) do
        %{^level => key} -> {:ok, key}
        _ -> add_mldsa_key(stored, pem, level, type)
      end
    else
      {:error, _} = e -> e
      other -> error(other, "no ML-DSA key for this actor")
    end
  end

  defp mldsa_type(level) do
    case @mldsa_levels[level] do
      {type, _} ->
        if type in :crypto.supports(:public_keys),
          do: {:ok, type},
          else: {:error, :mldsa_not_supported}

      nil ->
        {:error, :unsupported_level}
    end
  end

  defp stored_or_new_keys(actor) do
    case stored_keys(actor) do
      {:ok, stored} -> {:ok, stored}
      :none -> ensure_keys_present(actor)
    end
  end

  # Saved only if the stored keys are still `pem` (`expect_stored_keys`), so that requests adding a key at once don't replace each other's. The one that loses reads the key the winner stored; if the winner added another level instead, ours is added after it.
  defp add_mldsa_key(actor, pem, level, type, attempts \\ 3) do
    with {:ok, key_pem} <- new_mldsa_pem(type),
         new_pem = String.trim_trailing(pem) <> "\n" <> key_pem,
         {:ok, %{keys: saved_pem} = saved} when is_binary(saved_pem) <-
           Adapter.update_local_actor(actor, %{keys: new_pem, expect_stored_keys: pem}) do
      Actor.set_cache(saved)

      case mldsa_keys_from_pem(saved_pem) do
        %{^level => key} ->
          {:ok, key}

        _ when attempts > 1 ->
          add_mldsa_key(saved, saved_pem, level, type, attempts - 1)

        other ->
          error(other, "the ML-DSA key could not be stored")
      end
    end
  end

  # OTP 29.1.2 generates ML-DSA keys but can't PEM-encode the private key (`{:asn1, {:invalid_choice_type, :expandedkey}}`, fixed in 29.1.3); there, as with an OTP without ML-DSA, deliveries are signed with RSA
  defp new_mldsa_pem(type) do
    {public, private} = :public_key.generate_key(type)

    {:ok,
     :public_key.pem_encode([
       :public_key.pem_entry_encode(:PrivateKeyInfo, private),
       :public_key.pem_entry_encode(:SubjectPublicKeyInfo, public)
     ])}
  rescue
    e ->
      error(
        e,
        "This OTP can't store an ML-DSA key (OTP 29.1.2 can't; upgrade to 29.1.3 or later)"
      )

      {:error, :mldsa_not_supported}
  end

  @doc "The ML-DSA keys stored in a key text, by level: `%{\"ml-dsa-44\" => %{level:, private:, public:}}`. A level's private key is paired with the public key of the same level; the first of each is taken."
  def mldsa_keys_from_pem(pem) when is_binary(pem) do
    decoded =
      pem
      |> :public_key.pem_decode()
      |> Enum.filter(&(elem(&1, 0) in [:PrivateKeyInfo, :SubjectPublicKeyInfo]))
      |> Enum.map(&:public_key.pem_entry_decode/1)

    @mldsa_levels
    |> Enum.flat_map(fn {level, {type, _}} ->
      with {:"ML-DSAPrivateKey", ^type, _, _} = private <-
             Enum.find(decoded, &match?({:"ML-DSAPrivateKey", ^type, _, _}, &1)),
           {:"ML-DSAPublicKey", ^type, _} = public <-
             Enum.find(decoded, &match?({:"ML-DSAPublicKey", ^type, _}, &1)) do
        [{level, %{level: level, private: private, public: public}}]
      else
        _ -> []
      end
    end)
    |> Map.new()
  end

  def mldsa_keys_from_pem(_), do: %{}

  # A local actor's text can hold more than its RSA key (its ML-DSA keys are stored after it), so the RSA entry is picked by its PEM type, and an `RSA PRIVATE KEY` entry (what we generate) is found without decoding the others: the ML-DSA ones are several KB each, and signing a delivery doesn't need them. A PKCS#8 `PRIVATE KEY` entry can be RSA or ML-DSA, so those are decoded until one is RSA.
  def keypair_from_pem(pem) when is_binary(pem) do
    entries = :public_key.pem_decode(pem)

    (rsa_private_key(List.keyfind(entries, :RSAPrivateKey, 0) |> List.wrap()) ||
       rsa_private_key(Enum.filter(entries, &(elem(&1, 0) == :PrivateKeyInfo))) ||
       rsa_public_key(entries))
    |> case do
      {:ok, _, _} = keypair -> keypair
      _ -> error(entries, "No RSA key found in the PEM")
    end
  end

  def keypair_from_pem(pem) do
    error(pem, "Could not get keys for actor (expected a PEM)")
  end

  # the first of these entries that decodes to an RSA private key, with its public key
  defp rsa_private_key(entries) do
    Enum.find_value(entries, fn entry ->
      case :public_key.pem_entry_decode(entry) do
        {:RSAPrivateKey, _, modulus, exponent, _, _, _, _, _, _, _} = private_key ->
          {:ok, private_key, {:RSAPublicKey, modulus, exponent}}

        _ ->
          nil
      end
    end)
  end

  # a PEM with only a public key (a remote actor's): the first entry that decodes to an RSA public key
  defp rsa_public_key(entries) do
    entries
    |> Enum.filter(&(elem(&1, 0) in [:RSAPublicKey, :SubjectPublicKeyInfo]))
    |> Enum.find_value(fn entry ->
      case :public_key.pem_entry_decode(entry) do
        {:RSAPublicKey, _, _} = public_key -> {:ok, nil, public_key}
        _ -> nil
      end
    end)
  end

  def key_id_to_actor_id(key_id) do
    maybe_ap_id =
      key_id
      |> URI.parse()
      |> Map.put(:fragment, nil)
      |> remove_suffix(@known_suffixes)
      |> URI.to_string()

    case cast_uri(maybe_ap_id) do
      {:ok, ap_id} ->
        {:ok, ap_id}

      _ ->
        case ActivityPub.Federator.WebFinger.finger(maybe_ap_id) do
          {:ok, %{"ap_id" => ap_id}} -> {:ok, ap_id}
          _ -> {:error, maybe_ap_id}
        end
    end
  end

  defp remove_suffix(uri, [test | rest]) do
    if not is_nil(uri.path) and String.ends_with?(uri.path, test) do
      Map.put(uri, :path, String.replace(uri.path, test, ""))
    else
      remove_suffix(uri, rest)
    end
  end

  defp remove_suffix(uri, []), do: uri

  def cast_uri(object) when is_binary(object) do
    # Host has to be present and scheme has to be an http scheme (for now)
    case URI.parse(object) do
      %URI{host: nil} -> :error
      %URI{host: ""} -> :error
      %URI{scheme: scheme} when scheme in ["https", "http"] -> {:ok, object}
      _ -> :error
    end
  end

  def public_key_decode(public_key_pem) do
    case :public_key.pem_decode(public_key_pem) do
      [public_key_entry] ->
        {:ok, :public_key.pem_entry_decode(public_key_entry)}

      e ->
        error(e)
        {:error, :pem_decode_error}
    end
  end

  @doc """
  Signs a request as the actor: with its RSA key (`#main-key`), or, given `alg: "ed25519"` or an ML-DSA level (`"ml-dsa-44"` …) and `format: :rfc9421`, with that key (`#ed25519-key`, `#ml-dsa-44-key` …, made first if it's an ML-DSA level the actor has no key for). If that key can't be had (eg. an OTP without ML-DSA), it signs with RSA instead.
  """
  def sign(actor, headers, opts \\ [])

  def sign(%{keys: _} = actor, headers, opts) do
    case Keyword.get(opts, :alg) do
      alg when is_binary(alg) ->
        case alg_signing_key(actor, alg) do
          {:ok, private_key, fragment} ->
            {:ok, HTTPSignatures.sign(private_key, actor.data["id"] <> fragment, headers, opts)}

          e ->
            warn(e, "Could not sign with #{alg}, signing with RSA")
            sign_rsa(actor, headers, Keyword.delete(opts, :alg))
        end

      _ ->
        sign_rsa(actor, headers, Keyword.delete(opts, :alg))
    end
  end

  defp sign_rsa(actor, headers, opts) do
    with {:ok, actor} <- ensure_keys_present(actor),
         {:ok, private_key, public_key} when not is_nil(private_key) <-
           Keys.keypair_from_pem(actor.keys) do
      key_id = actor.data["id"] <> "#main-key"

      :crypto.hash(:sha256, :erlang.term_to_binary(public_key))
      |> Base.encode16(case: :lower)
      |> binary_part(0, 16)
      |> debug("TEMP: signing as #{key_id} with pub_key fingerprint")

      {:ok, HTTPSignatures.sign(private_key, key_id, headers, opts)}
    end
  end

  # the private key for an `alg`, in the form `HTTPSignatures` signs with, and the keyId fragment it is published under
  defp alg_signing_key(actor, "ed25519") do
    with {:ok, {public, private}} <- ed25519_keypair(actor) do
      {:ok, {:ed_pri, :ed25519, public, private}, "#ed25519-key"}
    end
  end

  defp alg_signing_key(actor, "ml-dsa-" <> _ = level) do
    with {:ok, %{private: private}} <- mldsa_keypair(actor, level) do
      {:ok, private, "##{level}-key"}
    end
  end

  defp alg_signing_key(_actor, alg), do: {:error, {:unsupported_alg, alg}}

  def maybe_add_fetch_signature_headers(headers, id, options \\ []) do
    # enabled by default :-)
    if Config.get([:sign_object_fetches], true) do
      format =
        options[:signature_format] || SignaturesAdapter.get_signature_format(id_host(id)) ||
          :cavage

      make_fetch_signature(id, format, options) ++ headers
    else
      headers
    end
  end

  defp id_host(%URI{} = uri), do: ActivityPub.Utils.authority(uri)
  defp id_host(url) when is_binary(url), do: ActivityPub.Utils.authority(url)
  defp id_host(_), do: nil

  defp make_fetch_signature(%URI{} = uri, :rfc9421, options) do
    with {:ok, request_actor} <- options[:current_actor] || Utils.service_actor(),
         {:ok, {sig_input, sig}} <-
           Keys.sign(
             request_actor,
             %{
               "@method" => "GET",
               "@scheme" => uri.scheme || "https",
               "@authority" => http_host(uri),
               "@path" => uri.path || "/",
               "@query" => uri.query
             },
             format: :rfc9421,
             components: ["@method", "@target-uri"],
             alg: SignaturesAdapter.choose_signature_alg(http_host(uri))
           ) do
      [{"signature-input", sig_input}, {"signature", sig}]
    else
      other ->
        error(other, "Could not sign the fetch with RFC 9421")
        []
    end
  end

  defp make_fetch_signature(%URI{} = uri, _cavage, options) do
    with {:ok, request_actor} <- options[:current_actor] || Utils.service_actor(),
         date = options[:date] || Utils.format_date(),
         {:ok, signature} <-
           Keys.sign(request_actor, %{
             "(request-target)": "get #{fetch_request_target(uri, options)}",
             host: http_host(uri),
             date: date
           }) do
      [{"signature", signature}, {"date", date}]
    else
      other ->
        error(other, "Could not sign the fetch")
        []
    end
  end

  defp make_fetch_signature(id, format, options) do
    make_fetch_signature(URI.parse(id), format, options)
  end

  # The request target a draft-cavage signature names: the path with the query, as the draft says and most servers check it. `sign_query: false` leaves the query out, for a server that checks the path alone (the fetcher asks again that way when the first is refused).
  defp fetch_request_target(%URI{path: path, query: query}, options) do
    if is_binary(query) and query != "" and options[:sign_query] != false,
      do: "#{path || "/"}?#{query}",
      else: path || "/"
  end

  def http_host(uri), do: ActivityPub.Utils.authority(uri)
end
