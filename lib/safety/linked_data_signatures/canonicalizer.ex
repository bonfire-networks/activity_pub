defmodule ActivityPub.Safety.LinkedDataSignatures.Canonicalizer do
  @moduledoc """
  JSON-LD canonicalization (URDNA2015/RDFC-1.0) for Linked Data Signature verification.

  Expands a JSON-LD map, converts to RDF, canonicalizes the dataset, serializes to N-Quads, and returns a SHA-256 hex digest. This matches Mastodon's approach for RsaSignature2017.
  """

  alias ActivityPub.Safety.LinkedDataSignatures.DocumentLoader

  @doc """
  Canonicalize a JSON-LD map and return its SHA-256 hex digest.

  Returns `{:ok, hex_string}` where `hex_string` is a 64-char lowercase hex
  SHA-256 digest of the URDNA2015-canonicalized N-Quads representation.
  """
  @spec hash(map()) :: {:ok, String.t()} | {:error, term()}
  def hash(json_map) do
    with {:ok, %{hash: digest}} <- document(json_map), do: {:ok, digest}
  end

  @doc """
  Canonicalize a JSON-LD map to an N-Quads string using RDFC-1.0 (URDNA2015).
  """
  @spec canonicalize(map()) :: {:ok, String.t()} | {:error, term()}
  def canonicalize(json_map) do
    with {:ok, %{dataset: dataset}} <- to_rdf(json_map), do: {:ok, nquads(dataset)}
  end

  @doc """
  What a signature over `json_map` is checked against: the SHA-256 hex `hash` of its canonical N-Quads, its RDF `dataset`, the `root`, the id its top-level node expands to (`nil` for a blank node), and `unsigned`, the paths (keys and list indexes) to the keys of `json_map` that have no term definition, so aren't in the RDF and aren't covered by a signature.
  """
  @spec document(map()) :: {:ok, map()} | {:error, term()}
  def document(json_map) do
    with {:ok, %{dataset: dataset} = document} <- to_rdf(json_map) do
      {:ok,
       Map.put(
         document,
         :hash,
         :crypto.hash(:sha256, nquads(dataset)) |> Base.encode16(case: :lower)
       )}
    end
  end

  defp to_rdf(json_map) do
    # in safe mode anything the expansion or the RDF conversion would drop (an id that is not a valid IRI, a value under a malformed language tag, …) raises: a signature is over the RDF graph, so a document that loses part of itself on the way can say something else than what was signed. Except a key with no term definition: the ActivityStreams context maps those to blank nodes (`"@vocab": "_:"`), which the RDF conversion drops, and most documents carry some, so they are collected with where they are, for the caller to take out of what it acts on
    unsigned = make_ref()

    options =
      JSON.LD.Options.new(
        document_loader: DocumentLoader,
        safe: fn
          :blank_node_predicate, %{path: path} ->
            Process.put(unsigned, [path | Process.get(unsigned, [])])

          code, details ->
            JSON.LD.SafeMode.fail(code, details)
        end
      )

    try do
      root =
        with [%{"@id" => id} | _] <- JSON.LD.expand(json_map, options), do: id, else: (_ -> nil)

      # given the document itself, not its expansion, so the paths lead into it
      dataset = JSON.LD.to_rdf(json_map, options)

      {:ok, %{dataset: dataset, root: root, unsigned: Process.get(unsigned, [])}}
    rescue
      e -> {:error, e}
    after
      Process.delete(unsigned)
    end
  end

  defp nquads(dataset) do
    {canonical_dataset, _state} = RDF.Canonicalization.canonicalize(dataset)
    # canonical N-Quads are in code point order (RDFC-1.0), as the signer hashed them
    RDF.NQuads.Encoder.encode!(canonical_dataset, sort: true)
  end
end
