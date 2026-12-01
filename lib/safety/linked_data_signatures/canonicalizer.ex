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
  What a signature over `json_map` is checked against: the SHA-256 hex `hash` of its canonical N-Quads, its RDF `dataset`, and the `root`, the id its top-level node expands to (`nil` for a blank node).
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
    # in safe mode anything the expansion or the RDF conversion would drop (a property with no term definition, an id that is not a valid IRI, …) raises: a signature is over the RDF graph, so a document that loses part of itself on the way can say something else than what was signed
    options = JSON.LD.Options.new(document_loader: DocumentLoader, safe: true)

    expanded = JSON.LD.expand(json_map, options)
    root = with [%{"@id" => id} | _] <- expanded, do: id, else: (_ -> nil)

    {:ok, %{dataset: JSON.LD.Decoder.to_rdf(expanded, options), root: root}}
  rescue
    e -> {:error, e}
  end

  defp nquads(dataset) do
    {canonical_dataset, _state} = RDF.Canonicalization.canonicalize(dataset)
    # canonical N-Quads are in code point order (RDFC-1.0), as the signer hashed them
    RDF.NQuads.Encoder.encode!(canonical_dataset, sort: true)
  end
end
