defmodule ActivityPub.Safety.LinkedDataSignatures do
  @moduledoc """
  Verify incoming Linked Data Signatures (RsaSignature2017) on ActivityPub activities.

  LD signatures attach a cryptographic signature to the JSON-LD activity body itself, unlike HTTP signatures which sign the HTTP request. This allows verification of activities forwarded via relays or from servers that have shut down.

  This module implements verify-only — we verify incoming LD signatures but do not sign outgoing activities with them (HTTP signatures cover that).

  The verification algorithm matches Mastodon's implementation:
  1. Extract the `signature` field and validate it's RsaSignature2017
  2. Build an options hash from the signature metadata + identity context
  3. Build a document hash from the activity without the signature
  4. Concatenate both SHA-256 hex digests
  5. RSA-verify against the signer's public key
  """

  import Untangle

  alias ActivityPub.Safety.LinkedDataSignatures.Canonicalizer
  alias ActivityPub.Safety.Keys

  @identity_context "https://w3id.org/identity/v1"
  @signature_type "RsaSignature2017"
  # These keywords can be used to substitute or re-order objects in JSON-LD
  # expansion while leaving the RDF-level signature intact (may-2026 vuln).
  @forbidden_keywords ~w(@graph @included @reverse)

  @doc """
  Verify a Linked Data Signature on an activity.

  Returns `{:ok, creator_ap_id}` if the signature is valid and over all of `json`. Returns `{:error, :partially_unsigned}` if it is valid but `json` has keys no term definition covers, which the signature isn't over (`verify_document/1` gives the part it is over), and `{:error, reason}` if verification fails.

  With `config :activity_pub, :incoming_signatures, ld_signatures: :ignore` (the default) an LD signature is handled as absent: `{:error, :no_signature}`.
  """
  @spec verify(map()) :: {:ok, String.t()} | {:error, term()}
  def verify(json) do
    case check(json) do
      {:ok, creator_ap_id, []} -> {:ok, creator_ap_id}
      {:ok, _creator_ap_id, [_ | _]} -> {:error, :partially_unsigned}
      error -> error
    end
  end

  @doc """
  Verify a Linked Data Signature on an activity, as `verify/1` does, and return what it is over: `{:ok, creator_ap_id, signed}`, where `signed` is `json` without the keys no term definition covers (the signature isn't over them). Act on `signed`, not on `json`.
  """
  @spec verify_document(map()) :: {:ok, String.t(), map()} | {:error, term()}
  def verify_document(json) do
    with {:ok, creator_ap_id, unsigned} <- check(json),
         do: {:ok, creator_ap_id, without_unsigned(json, unsigned)}
  end

  # `{:ok, creator_ap_id, unsigned}`, where `unsigned` has the paths in `json` of the keys the signature isn't over
  defp check(json) when is_map(json) do
    cond do
      not enabled?() -> {:error, :no_signature}
      contains_forbidden_keywords?(json) -> {:error, :forbidden_jsonld_keyword}
      true -> do_verify(json)
    end
  end

  defp check(_), do: {:error, :no_signature}

  defp do_verify(%{"signature" => %{"type" => @signature_type} = signature} = json) do
    creator_uri = signature["creator"]
    signature_value = signature["signatureValue"]

    with true <- is_binary(creator_uri) and is_binary(signature_value),
         {:ok, options_hash} <- build_options_hash(signature),
         {:ok, %{hash: document_hash} = document} <- build_document(json),
         :ok <- check_signed_root(json, document),
         to_be_verified = options_hash <> document_hash,
         {:ok, creator_ap_id} <- resolve_creator(creator_uri),
         {:ok, public_key_pem} <- fetch_public_key(creator_ap_id),
         {:ok, public_key} <- Keys.public_key_decode(public_key_pem),
         {:ok, decoded_sig} <- decode_signature(signature_value),
         true <- :public_key.verify(to_be_verified, :sha256, decoded_sig, public_key) do
      debug(creator_ap_id, "Linked Data Signature verified")
      {:ok, creator_ap_id, document.unsigned}
    else
      false ->
        {:error, :invalid_signature}

      {:error, _} = error ->
        error

      other ->
        error(other, "LD Signature verification failed")
        {:error, :verification_failed}
    end
  end

  defp do_verify(%{"signature" => %{"type" => type}}) do
    debug(type, "Unsupported LD Signature type")
    {:error, :unsupported_signature_type}
  end

  defp do_verify(%{"signature" => _}), do: {:error, :malformed_signature}
  defp do_verify(_), do: {:error, :no_signature}

  defp contains_forbidden_keywords?(map) when is_map(map) do
    Enum.any?(@forbidden_keywords, &Map.has_key?(map, &1)) or
      Enum.any?(Map.values(map), &contains_forbidden_keywords?/1)
  end

  defp contains_forbidden_keywords?(list) when is_list(list) do
    Enum.any?(list, &contains_forbidden_keywords?/1)
  end

  defp contains_forbidden_keywords?(_), do: false

  @doc """
  Check whether an activity JSON contains an LD signature that we can verify.
  """
  @spec has_verifiable_signature?(map()) :: boolean()
  def has_verifiable_signature?(%{"signature" => %{"type" => @signature_type}}), do: enabled?()
  def has_verifiable_signature?(_), do: false

  @doc """
  Whether LD signatures are checked at all: `config :activity_pub, :incoming_signatures, ld_signatures: :verify`. With `:ignore` (the default) a document is handled as if it carried none.
  """
  def enabled?,
    do: ActivityPub.Config.get([:incoming_signatures, :ld_signatures], :ignore) == :verify

  # Build the options hash: take signature metadata, strip type/id/signatureValue,
  # add @context, then canonicalize and SHA-256 hash.
  defp build_options_hash(signature) do
    options =
      signature
      |> Map.drop(["type", "id", "signatureValue"])
      |> Map.put("@context", @identity_context)

    Canonicalizer.hash(options)
  end

  # Build the document hash: remove the signature field, then canonicalize
  # and SHA-256 hash.
  defp build_document(json) do
    json
    |> Map.delete("signature")
    |> Canonicalizer.document()
  end

  # The document without its keys that no term definition covers, each taken out where it is: they aren't in the signed RDF, so the signature says nothing about them. Taking out keys of objects doesn't move the items of any list, so the paths stay right.
  defp without_unsigned(json, []), do: json

  defp without_unsigned(json, paths) do
    Enum.reduce(paths, json, fn path, json ->
      {_, json} = pop_in(json, Enum.map(path, &if(is_integer(&1), do: Access.at(&1), else: &1)))
      json
    end)
  end

  # What is acted on is the JSON's top-level node, so the signature only stands for it when it is the root of the signed graph: every node in the graph is reached from it, and it is the `id` the JSON names. A node merely linked to it (e.g. another activity naming it as its object, via an alias of `@reverse` or `@included`) would be signed without the top-level node standing for it.
  defp check_signed_root(json, %{dataset: dataset, root: root}) do
    if is_binary(root) and root == (json["id"] || json["@id"]) and
         all_reached_from?(dataset, RDF.iri(root)),
       do: :ok,
       else: {:error, :not_signed_root}
  end

  defp all_reached_from?(dataset, root) do
    triples = RDF.Dataset.statements(dataset)
    subjects = triples |> Enum.map(&elem(&1, 0)) |> MapSet.new()

    links =
      Enum.group_by(triples, &elem(&1, 0), &elem(&1, 2))

    reached = reach([root], links, MapSet.new())

    MapSet.subset?(subjects, reached)
  end

  defp reach([], _links, reached), do: reached

  defp reach([node | rest], links, reached) do
    if MapSet.member?(reached, node) do
      reach(rest, links, reached)
    else
      reach(Map.get(links, node, []) ++ rest, links, MapSet.put(reached, node))
    end
  end

  # Resolve a key URI like "https://example.com/users/alice#main-key" to an actor AP ID.
  defp resolve_creator(creator_uri) do
    Keys.key_id_to_actor_id(creator_uri)
  end

  # Fetch the public key for an actor, trying cache first then remote.
  defp fetch_public_key(ap_id) do
    case Keys.get_public_key_for_ap_id(ap_id) do
      {:ok, _} = ok -> ok
      _ -> Keys.fetch_public_key_for_ap_id(ap_id)
    end
  end

  defp decode_signature(signature_value) do
    case Base.decode64(signature_value) do
      {:ok, decoded} -> {:ok, decoded}
      :error -> {:error, :invalid_base64}
    end
  end
end
