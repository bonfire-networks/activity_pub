defmodule ActivityPub.Safety.LdSignaturesConfigTest do
  @moduledoc """
  Whether a Linked Data signature (`RsaSignature2017`) in a document is checked is `config :activity_pub, :incoming_signatures, ld_signatures:`

  - with `:ignore` the document is handled as if it carried none, so a delivery not signed by its actor is fetched from its origin instead. 
  - with `:verify` the signature is checked, and one by the document's actor vouches for it.
  """
  use ActivityPub.DataCase, async: false

  import ActivityPub.Test.IntegrityProofHelpers, only: [create_note: 1]
  import ActivityPub.Test.LinkedDataSignatureHelpers

  alias ActivityPub.Federator.Worker.ReceiverHelpers
  alias ActivityPub.Object
  alias ActivityPub.Safety

  setup do
    test_pid = self()

    # the origin serves nothing, and every request to it is reported
    Tesla.Mock.mock(fn %{method: :get, url: url} ->
      send(test_pid, {:fetched, url})
      %Tesla.Env{status: 404, body: ""}
    end)

    previous = Application.get_env(:activity_pub, :incoming_signatures)
    on_exit(fn -> Application.put_env(:activity_pub, :incoming_signatures, previous) end)

    n = System.unique_integer([:positive])
    %{alice: rsa_signer!("https://ld-config-alice-#{n}.local/users/alice")}
  end

  defp set_ld_signatures(value) do
    previous = Application.get_env(:activity_pub, :incoming_signatures) || []

    Application.put_env(
      :activity_pub,
      :incoming_signatures,
      Keyword.put(previous, :ld_signatures, value)
    )
  end

  defp unset_ld_signatures do
    previous = Application.get_env(:activity_pub, :incoming_signatures) || []

    Application.put_env(
      :activity_pub,
      :incoming_signatures,
      Keyword.delete(previous, :ld_signatures)
    )
  end

  defp signed_create(%{ap_id: author_id} = alice) do
    author_id
    |> create_note()
    |> Map.put("@context", [
      "https://www.w3.org/ns/activitystreams",
      "https://w3id.org/security/v1"
    ])
    |> ld_sign(alice)
  end

  # the delivery's HTTP signature is a relay's, not the activity's actor's
  @relay_headers %{"signature" => ~s(keyId="https://relay.local/actor#main-key",signature="x")}

  defp fetched_urls do
    Stream.repeatedly(fn ->
      receive do
        {:fetched, url} -> url
      after
        0 -> :none
      end
    end)
    |> Enum.take_while(&(&1 != :none))
  end

  describe "with `ld_signatures: :verify`" do
    setup do
      set_ld_signatures(:verify)
      :ok
    end

    test "a forwarded activity signed by its actor is accepted on that signature", %{
      alice: alice
    } do
      create = signed_create(alice)

      assert {:ok, _} = ReceiverHelpers.maybe_process_unsigned(@relay_headers, create)

      assert {:ok, %Object{authenticated: :ld_signature}} =
               Object.get_cached(ap_id: create["id"])
    end

    test "the signature counts as the author's own", %{alice: alice} do
      assert {:ok, :ld_signature} = Safety.author_signature(signed_create(alice))
    end
  end

  describe "by default" do
    setup do
      unset_ld_signatures()
      :ok
    end

    test "a forwarded activity is not accepted on its signature, but fetched from its origin", %{
      alice: alice
    } do
      create = signed_create(alice)

      ReceiverHelpers.maybe_process_unsigned(@relay_headers, create)

      refute match?(
               {:ok, %Object{authenticated: :ld_signature}},
               Object.get_cached(ap_id: create["id"])
             ),
             "the activity was accepted on its LD signature"

      assert Enum.any?(
               fetched_urls(),
               &String.starts_with?(
                 &1,
                 alice.ap_id |> URI.parse() |> Map.put(:path, nil) |> URI.to_string()
               )
             ),
             "the activity's origin was not asked for it"
    end

    test "the signature counts as none", %{alice: alice} do
      assert {:none, :no_signature} = Safety.author_signature(signed_create(alice))
    end
  end
end
