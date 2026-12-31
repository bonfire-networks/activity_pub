defmodule ActivityPub.Federator.Transformer.SeveralActorsTest do
  @moduledoc """
  ActivityStreams allows `actor` to be a list, or a `Link`. An activity is handled as ONE actor's: its signer when they are listed, else the one `Object.actor_id_from_data/1` gives, which is who the signature checks before this compare the signer with. If the two differed, someone could be verified as themself and handled as somebody else.
  """
  use ActivityPub.DataCase, async: false

  import ActivityPub.Factory
  import Tesla.Mock

  alias ActivityPub.Object
  alias ActivityPub.Federator.Transformer

  setup do
    mock(fn %{method: :get} -> %Tesla.Env{status: 404, body: ""} end)

    n = System.unique_integer([:positive])
    signer = "https://signer-#{n}.example/users/s"
    other = "https://other-#{n}.example/users/o"
    actor(ap_id: signer)
    actor(ap_id: other)

    %{n: n, signer: signer, other: other}
  end

  defp activity(actor, n) do
    %{
      "id" => "https://signer-#{n}.example/activities/#{System.unique_integer([:positive])}",
      "type" => "Read",
      "actor" => actor,
      "object" => "https://signer-#{n}.example/objects/1"
    }
  end

  # who the activity was stored as being by, whatever the adapter then made of it
  defp stored_actor(doc, opts) do
    Transformer.handle_incoming(doc, [from_inbox: true] ++ opts)
    {:ok, %{data: %{"actor" => actor}}} = Object.get_uncached(ap_id: doc["id"])
    actor
  end

  defp signed_by(signer), do: [authenticated: :http_signature, signed_by: signer]
  defp link(href), do: %{"type" => "Link", "href" => href}

  test "a listed signer is the actor, wherever they are in the list", c do
    assert stored_actor(activity([c.other, c.signer], c.n), signed_by(c.signer)) == c.signer
    assert stored_actor(activity([c.signer, c.other], c.n), signed_by(c.signer)) == c.signer
    assert stored_actor(activity([link(c.other), c.signer], c.n), signed_by(c.signer)) == c.signer
  end

  test "a `Link` stands for the actor it links to", c do
    assert stored_actor(activity(link(c.signer), c.n), signed_by(c.signer)) == c.signer
  end

  test "with no signer known, the actor is the one the signature checks went by", c do
    for actor <- [
          [c.signer, c.other],
          [link(c.other), c.signer],
          [%{"type" => "Person", "id" => c.other}, c.signer],
          link(c.other)
        ] do
      doc = activity(actor, c.n)
      assert stored_actor(doc, []) == Object.actor_id_from_data(doc)
    end
  end

  test "a `Link` in the list isn't passed over when naming the actor", c do
    assert Object.actor_id_from_data(activity([link(c.other), c.signer], c.n)) == c.other
  end

  test "an `id` or author that a `Link` also carries doesn't stand for who it links to", c do
    sly = Map.merge(link(c.other), %{"id" => c.signer, "attributedTo" => c.signer})

    assert Object.get_ap_id(sly) == c.other
    assert Object.actor_id_from_data(activity(sly, c.n)) == c.other
  end

  test "a list naming nobody we can identify is refused, not credited to the signer", c do
    doc = activity([%{"type" => "Person", "name" => "Nobody"}], c.n)

    assert {:error, _} =
             Transformer.handle_incoming(doc, [from_inbox: true] ++ signed_by(c.signer))

    assert {:error, :not_found} = Object.get_uncached(ap_id: doc["id"])
  end

  test "control: a single actor is stored as it was", c do
    assert stored_actor(activity(c.signer, c.n), signed_by(c.signer)) == c.signer
  end
end
