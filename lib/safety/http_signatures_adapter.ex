defmodule ActivityPub.Safety.HTTP.Signatures do
  @moduledoc """
  Implementation for behaviour from `HTTPSignatures` library.

  Also provides signature format discovery helpers for adaptive signing
  (RFC 9421 vs draft-cavage), using the per-host cache (`ActivityPub.Instances.get_host_cache/2`) for the format
  and FEP-844e for capability detection.
  """
  @behaviour HTTPSignatures.Adapter

  import Untangle
  use Arrows

  alias ActivityPub.Safety.Keys
  alias ActivityPub.Safety.IntegrityProofs.Resolver
  alias ActivityPub.Federator.Fetcher
  alias ActivityPub.Instances

  # TODO: unused, `rfc9421_implement?/1` accepts any `implements` URI containing "rfc9421" so servers listing the spec under another URI are detected too; use this if an exact match is ever needed
  # @rfc9421_uri "https://datatracker.ietf.org/doc/html/rfc9421"

  @doc "Get public key from local cache/DB"
  def get_public_key(%Plug.Conn{} = conn) do
    with %{"keyId" => key_id} <- HTTPSignatures.extract_signature(conn) do
      get_public_key(key_id)
    end
  end

  def get_public_key(key_id) do
    with {:ok, actor_id} <- Keys.key_id_to_actor_id(key_id),
         {:ok, %{data: data}} <- ActivityPub.Actor.get_cached(ap_id: actor_id),
         {:ok, _} = found <- multikey_public_key(key_id, data) do
      found
    else
      _ -> get_pem_public_key(key_id)
    end
  end

  # A keyId naming one of the actor's `assertionMethod` Multikeys (FEP-521a), as Pixelfed signs RFC 9421 with Ed25519 or ML-DSA: the key, read by `IntegrityProofs.Resolver`, which also checks the entry's controller, revocation and expiry. Only when the actor document we hold lists that keyId, so a request signed with `#main-key` costs no lookup beyond it; a key the actor added since we stored it is found by `fetch_fresh_public_key/1`, which HTTPSignatures calls when the first key fails.
  defp multikey_public_key(key_id, data) do
    listed? =
      data["assertionMethod"]
      |> List.wrap()
      |> Enum.any?(&(is_map(&1) and &1["id"] == key_id))

    with true <- listed?,
         {:ok, %{key: key}} <- Resolver.resolve(key_id) do
      {:ok, multikey_to_public_key(key)}
    else
      false -> :not_listed
      e -> error(e, "Could not read the Multikey named by the signature")
    end
  end

  # the key terms `HTTPSignatures.RFC9421.verify/3` takes
  defp multikey_to_public_key({:ed25519, raw}), do: {:ed_pub, :ed25519, raw}
  defp multikey_to_public_key({mldsa, raw}), do: {:"ML-DSAPublicKey", mldsa, raw}

  defp get_pem_public_key(key_id) do
    with {:ok, actor_id} <- Keys.key_id_to_actor_id(key_id) |> debug("actor_id"),
         {:ok, public_key} <-
           Keys.get_public_key_for_ap_id(actor_id)
           |> debug("public_key after get_public_key_for_ap_id"),
         {:ok, decoded} <- Keys.public_key_decode(public_key) do
      :crypto.hash(:sha256, :erlang.term_to_binary(decoded))
      |> Base.encode16(case: :lower)
      |> binary_part(0, 16)
      |> debug("TEMP: verifying with pub_key fingerprint for #{key_id}")

      {:ok, decoded}
    else
      e ->
        error(e)
        # return ok so that HTTPSignatures calls `fetch_fresh_public_key/1`
        {:ok, nil}
    end
  end

  @doc "Get or fetch public key from local cache/DB"
  def fetch_public_key(%Plug.Conn{} = conn) do
    with %{"keyId" => key_id} <- HTTPSignatures.extract_signature(conn) do
      fetch_public_key(key_id)
    end
  end

  def fetch_public_key(key_id) do
    with {:ok, actor_id} <- Keys.key_id_to_actor_id(key_id),
         {:ok, public_key} <-
           Keys.fetch_public_key_for_ap_id(actor_id)
           |> debug("public_key after get_public_key_for_ap_id"),
         {:ok, decoded} <- Keys.public_key_decode(public_key) do
      {:ok, decoded}
    else
      e ->
        error(e)
        # return ok so that HTTPSignatures calls `fetch_fresh_public_key/1`
        {:ok, nil}
    end
  end

  @doc "Fetch public key from remote actor"
  def fetch_fresh_public_key(%Plug.Conn{} = conn) do
    with %{"keyId" => key_id} <- HTTPSignatures.extract_signature(conn) do
      fetch_fresh_public_key(key_id)
    end
  end

  def fetch_fresh_public_key(key_id) do
    with {:ok, actor_id} <- Keys.key_id_to_actor_id(key_id),
         # Ensure the remote actor is freshly fetched before updating
         {:ok, actor} <- Fetcher.fetch_fresh_object_from_id(actor_id) do
      case multikey_public_key(key_id, actor.data) do
        {:ok, _} = found ->
          found

        _ ->
          with {:ok, public_key} <- Keys.fetch_public_key_for_ap_id(actor),
               {:ok, decoded} <- Keys.public_key_decode(public_key) do
            {:ok, decoded}
          end
      end
    end
    |> case do
      {:ok, _} = found -> found
      e -> error(e)
    end
  end

  # --- Signature format discovery helpers ---

  @doc """
  Gets the cached signature format for a host.

  Returns `:rfc9421`, `:cavage`, or `nil` if unknown.
  """
  def get_signature_format(host) when is_binary(host) do
    case Instances.get_host_cache(host, :signature_format) do
      format when format in [:rfc9421, :cavage] -> format
      _ -> nil
    end
  end

  def get_signature_format(_), do: nil

  @doc """
  Caches the signature format for a host.
  """
  def maybe_put_signature_format(host, format)
      when is_binary(host) and format in [:rfc9421, :cavage] do
    Instances.put_host_cache(host, :signature_format, format)
  end

  def maybe_put_signature_format(_, _), do: :ok

  # the algorithms, other than RSA, that we sign RFC 9421 with for a host that verifies them, from most to least preferred among ML-DSA
  @mldsa_algs ["ml-dsa-44", "ml-dsa-65", "ml-dsa-87"]
  @signing_algs ["ed25519" | @mldsa_algs]

  @doc """
  The algorithms other than RSA (`"ed25519"`, `"ml-dsa-44"`, `"ml-dsa-65"`, `"ml-dsa-87"`) a host is known to verify RFC 9421 signatures with: learned from the `alg`s of its `Accept-Signature` responses, from the `alg` of requests it signs to us, and (ML-DSA only) from the Multikeys its actors publish (see `maybe_note_multikey_algs/1`). `[]` when none is known, and then it gets RSA.
  """
  def get_signature_algs(host) when is_binary(host) do
    case Instances.get_host_cache(host, :signature_algs) do
      algs when is_list(algs) -> algs
      _ -> []
    end
  end

  def get_signature_algs(_), do: []

  @doc "Adds to the algorithms a host is known to verify (see `get_signature_algs/1`); any but those we sign with is left out."
  def maybe_put_signature_algs(host, algs) when is_binary(host) do
    case algs |> List.wrap() |> Enum.filter(&(&1 in @signing_algs)) do
      [] ->
        :ok

      new ->
        Instances.put_host_cache(
          host,
          :signature_algs,
          Enum.uniq(get_signature_algs(host) ++ new)
        )
    end
  end

  def maybe_put_signature_algs(_, _), do: :ok

  @doc """
  The algorithm to sign an RFC 9421 request to a host with, for an actor whose ML-DSA level is `level`, or nil for RSA: ML-DSA at `level` if the host verifies it, else at the lowest higher level it verifies (never a lower one), else Ed25519 if it verifies that.
  """
  def choose_signature_alg(host, level) do
    algs = get_signature_algs(host)

    @mldsa_algs
    |> Enum.drop_while(&(&1 != level))
    |> Enum.find(&(&1 in algs)) ||
      if("ed25519" in algs, do: "ed25519")
  end

  @doc """
  Notes the ML-DSA levels of an actor's published Multikeys (FEP-521a, in `assertionMethod`) as ones its host verifies. Only keys the actor itself controls count.

  Not Ed25519: servers publish an Ed25519 key for object integrity proofs (FEP-8b32) without verifying Ed25519 HTTP signatures, so a request signed with it gets a 401. A host gets Ed25519 once it signs a request to us with it or names it in `Accept-Signature`.
  """
  def maybe_note_multikey_algs(%{"id" => id, "assertionMethod" => methods}) when is_binary(id) do
    algs =
      methods
      |> List.wrap()
      |> Enum.filter(
        &(is_map(&1) and &1["controller"] == id and "Multikey" in List.wrap(&1["type"]))
      )
      |> Enum.flat_map(fn method ->
        case ActivityPub.Safety.Multibase.decode_multikey(method["publicKeyMultibase"]) do
          {:ok, {:mldsa44, _}} -> ["ml-dsa-44"]
          {:ok, {:mldsa65, _}} -> ["ml-dsa-65"]
          {:ok, {:mldsa87, _}} -> ["ml-dsa-87"]
          _ -> []
        end
      end)

    maybe_put_signature_algs(ActivityPub.Utils.authority(id), algs)
  end

  def maybe_note_multikey_algs(_), do: :ok

  @doc """
  Checks if actor data advertises RFC 9421 support via FEP-844e.

  Looks for an entry whose URI contains `rfc9421` in `actor.generator.implements` (user actors),
  or directly in `actor.implements` (Application/service actors which are
  themselves the generator).
  """
  def supports_rfc9421?(%{"generator" => generator}) when is_map(generator) do
    has_rfc9421_implements?(generator)
  end

  # Application/service actors have `implements` directly (they are the generator)
  def supports_rfc9421?(%{"implements" => _} = data) do
    has_rfc9421_implements?(data)
  end

  def supports_rfc9421?(_), do: false

  defp has_rfc9421_implements?(data) when is_map(data) do
    case data["implements"] do
      implements when is_list(implements) ->
        Enum.any?(implements, &rfc9421_implement?/1)

      implement when is_map(implement) ->
        rfc9421_implement?(implement)

      _ ->
        false
    end
  end

  defp rfc9421_implement?(%{"href" => href}) when is_binary(href) do
    String.contains?(href, "rfc9421")
  end

  defp rfc9421_implement?(%{"id" => id}) when is_binary(id) do
    String.contains?(id, "rfc9421")
  end

  defp rfc9421_implement?(uri) when is_binary(uri) do
    String.contains?(uri, "rfc9421")
  end

  defp rfc9421_implement?(_), do: false

  @doc """
  Extracts service_actor_uri and RFC 9421 support from actor data.

  Handles two cases:
  - User actors with a `generator` field (FEP-844e) pointing to the Application
  - Application/service actors with `implements` directly on themselves
  """
  def maybe_extract_generator_info(host, %{"generator" => generator} = _data)
      when is_binary(host) and is_map(generator) do
    # Store service_actor_uri if present
    service_actor_uri = generator["id"]

    if is_binary(service_actor_uri) do
      ActivityPub.Instances.Instance.set_service_actor_uri(host, service_actor_uri)
    end

    # Check FEP-844e implements for RFC 9421
    if has_rfc9421_implements?(generator) do
      maybe_put_signature_format(host, :rfc9421)
    end
  end

  # Application/service actors have `implements` directly
  def maybe_extract_generator_info(host, %{"implements" => _} = data)
      when is_binary(host) do
    if has_rfc9421_implements?(data) do
      maybe_put_signature_format(host, :rfc9421)
    end
  end

  def maybe_extract_generator_info(_, _), do: :ok

  @doc """
  Determines the signature format to use for a given host.

  Checks (in order):
  1. Cachex cache
  2. FEP-844e on recipient actor data (if provided)
  3. Stored service actor in DB
  4. Default to `:cavage`
  """
  def determine_signature_format(host, recipient_actor_data \\ nil) do
    with nil <- get_signature_format(host),
         false <- check_fep844e(host, recipient_actor_data),
         false <- check_stored_service_actor(host) do
      :cavage
    end
  end

  defp check_fep844e(host, %{"generator" => _} = actor_data) do
    if supports_rfc9421?(actor_data) do
      maybe_put_signature_format(host, :rfc9421)
      :rfc9421
    else
      false
    end
  end

  defp check_fep844e(_host, _), do: false

  defp check_stored_service_actor(host) do
    with %{service_actor_uri: uri} when is_binary(uri) <-
           ActivityPub.Instances.Instance.get_by_host(host),
         {:ok, %{data: actor_data}} <- ActivityPub.Actor.get_cached(ap_id: uri) do
      # Check both generator.implements (user actors pointing to the app)
      # and implements directly (the service/Application actor itself)
      if supports_rfc9421?(actor_data) do
        maybe_put_signature_format(host, :rfc9421)
        :rfc9421
      else
        false
      end
    else
      _ -> false
    end
  end

  @doc """
  Checks response headers for `Accept-Signature` (RFC 9421 §5.1) and caches the format if present. Works with both GET and POST responses.

  Accepts either a `%{headers: list}` response struct or a plain headers list, plus a host string or URI/URL to extract the host from.
  """
  def maybe_cache_accept_signature(host_or_uri, %{headers: headers}) when is_list(headers) do
    maybe_cache_accept_signature(host_or_uri, headers)
  end

  def maybe_cache_accept_signature(host_or_uri, headers) when is_list(headers) do
    case Enum.find(headers, fn {k, _v} -> String.downcase(k) == "accept-signature" end) do
      {_, value} ->
        host = extract_host(host_or_uri)

        if is_binary(host) do
          maybe_put_signature_format(host, :rfc9421)
          maybe_put_signature_algs(host, accept_signature_algs(value))
        else
          :ok
        end

      nil ->
        :ok
    end
  end

  def maybe_cache_accept_signature(_, _), do: :ok

  # the `alg` parameters of an Accept-Signature value, one per member (RFC 9421 §5.1: `sig1=("@method" …);alg="ml-dsa-44", sig2=…`)
  defp accept_signature_algs(value) when is_binary(value) do
    ~r/;\s*alg="([^"]+)"/
    |> Regex.scan(value, capture: :all_but_first)
    |> List.flatten()
  end

  defp accept_signature_algs(_), do: []

  defp extract_host(%URI{} = uri), do: ActivityPub.Utils.authority(uri)

  defp extract_host(url) when is_binary(url), do: ActivityPub.Utils.authority(url)

  defp extract_host(_), do: nil
end
