defmodule ActivityPub.Federator.ProofAtReceiptTest do
  @moduledoc """
  A proof (FEP-8b32) or LD signature on a delivery is checked when it arrives, so what we store says how it was vouched for: "Recipients of an object SHOULD perform proof verification if it contains integrity proofs."

  One that holds marks the activity `:integrity_proof`, though an HTTP signature came with it. One we cannot check (a key we cannot find, a cryptosuite we do not support) counts as none, as the FEP says. One that fails is evidence against the document, and what is done then is `config :activity_pub, :incoming_signatures`:

    * with a valid HTTP signature, `partly_invalid:` `:accept` (the default, on the HTTP signature), `:refetch` (the origin's copy instead) or `:reject`
    * without one, once its origin serves nothing either, it is accepted anyway only with `invalid: :accept`, never with `unsigned: :accept`, which is for what nobody signed

  Why is kept where an admin sees it (Federation Status): a refusal names the reason in the job's cancel message, and an activity accepted with something worth a look (a proof or signature that does not hold or cannot be checked, a signature over part of it only, accepted anyway by config) gets a `signature:` note on the job (`ActivityPub.Federator.Worker.note/3`). Plainly unsigned or fully signed, nothing is noted.
  """
  use ActivityPub.DataCase, async: false

  import ActivityPub.Factory
  import ActivityPub.Test.IntegrityProofHelpers
  import ActivityPub.Test.LinkedDataSignatureHelpers
  import Tesla.Mock

  alias ActivityPub.Object
  alias ActivityPub.Federator.Worker.ReceiverHelpers

  setup do
    key = new_key(:ed25519)
    actor_id = "https://signer-#{System.unique_integer([:positive])}.example/users/alice"
    actor(ap_id: actor_id, data: %{"assertionMethod" => [multikey(actor_id, key)]})

    %{key: key, actor_id: actor_id}
  end

  defp signed_create(%{key: key, actor_id: actor_id}, opts \\ []),
    do: actor_id |> create_note() |> sign(key, opts)

  # the content changed after it was signed, so its proof does not hold
  defp broken_create(context),
    do: context |> signed_create() |> put_in(["object", "content"], "<p>changed</p>")

  # over its actor's verified HTTP signature, as the receiver worker gets it
  defp delivered(document) do
    run_job(
      %{
        "op" => "incoming_ap_doc",
        "params" => document,
        "signed_by" => document["actor"],
        "repo" => ActivityPub.Utils.repo()
      },
      :verified
    )
  end

  # with no HTTP signature that holds (`headers`: one by somebody else, e.g. a relay passing it on)
  defp delivered_unsigned(document, headers \\ %{}) do
    run_job(
      %{
        "op" => "incoming_unverified_ap_doc",
        "params" => document,
        "headers" => headers,
        "repo" => ActivityPub.Utils.repo()
      },
      :unverified
    )
  end

  # a job row, as Oban runs it, so what the handling notes on it can be read back (`signature_notes/0`)
  defp run_job(args, type) do
    {:ok, job} =
      args
      |> Oban.Job.new(worker: ActivityPub.Federator.Workers.ReceiverWorker)
      |> ActivityPub.Utils.repo().insert()

    send(self(), {:ran_job, job.id})
    ReceiverHelpers.perform(job, type)
  end

  # what the last job run noted about the signatures of what it accepted
  defp signature_notes do
    assert_received {:ran_job, id}

    case ActivityPub.Utils.repo().get!(Oban.Job, id).meta["notes"] do
      nil -> nil
      notes -> Enum.filter(notes, &String.starts_with?(&1, "signature: "))
    end
  end

  defp cancelled_because({:cancel, message}), do: message

  defp stored(document) do
    case Object.get_cached(ap_id: document["id"]) do
      {:ok, %Object{authenticated: authenticated}} -> authenticated
      _ -> :not_stored
    end
  end

  # `config :activity_pub, :incoming_signatures`, with `set` merged over it while `fun` runs
  defp with_incoming_signatures(set, fun) do
    previous = Application.get_env(:activity_pub, :incoming_signatures)
    Application.put_env(:activity_pub, :incoming_signatures, Keyword.merge(previous || [], set))

    try do
      fun.()
    after
      if previous,
        do: Application.put_env(:activity_pub, :incoming_signatures, previous),
        else: Application.delete_env(:activity_pub, :incoming_signatures)
    end
  end

  defp with_partly_invalid(value, fun),
    do: with_incoming_signatures([partly_invalid: value], fun)

  # the origin serves nothing: no copy of its own to trust instead
  defp origin_answers_404, do: mock(fn _ -> %Tesla.Env{status: 404, body: ""} end)

  describe "over an HTTP signature" do
    test "a proof that holds marks the activity as vouched for by it", context do
      create = signed_create(context)
      assert {:ok, _} = delivered(create)

      assert stored(create) == :integrity_proof
      assert signature_notes() == nil, "a proof that holds is nothing to look at"
    end

    test "with no proof, it is the HTTP signature's", context do
      create = context.actor_id |> create_note()
      assert {:ok, _} = delivered(create)

      assert stored(create) == :http_signature
      assert signature_notes() == nil, "plainly unsigned is nothing to look at"
    end

    test "a proof we cannot check counts as none", context do
      origin_answers_404()
      create = signed_create(context, verification_method: context.actor_id <> "#no-such-key")
      assert {:ok, _} = delivered(create)

      assert stored(create) == :http_signature
      assert [note] = signature_notes()
      assert note =~ "unverifiable"
    end

    test "a proof that fails is accepted on the HTTP signature by default", context do
      origin_answers_404()
      create = broken_create(context)
      assert {:ok, _} = delivered(create)

      assert stored(create) == :http_signature
      assert [note] = signature_notes()
      assert note =~ "bad_signature"
      assert note =~ "accepted_on_http_signature"
    end

    test "a proof that fails, with `partly_invalid: :refetch`, is not taken on the HTTP signature: nothing is stored when the origin serves nothing",
         context do
      origin_answers_404()
      create = broken_create(context)

      result = with_partly_invalid(:refetch, fn -> delivered(create) end)

      assert cancelled_because(result) =~ "bad_signature"
      assert stored(create) == :not_stored
    end

    test "a proof that fails, with `partly_invalid: :reject`, is refused", context do
      origin_answers_404()
      create = broken_create(context)

      result = with_partly_invalid(:reject, fn -> delivered(create) end)

      assert cancelled_because(result) =~ "bad_signature"
      assert stored(create) == :not_stored
    end

    test "an LD signature over part of it only (a key its context doesn't define, added after signing) is noted",
         context do
      verify_ld_signatures!()
      signer = rsa_signer!(context.actor_id <> "-ld")
      create = signer |> ld_create() |> ld_sign(signer) |> put_in(["object", "sensitive"], true)

      assert {:ok, _} = delivered(create)

      assert [note] = signature_notes()
      assert note =~ "partially_unsigned"
    end
  end

  # the contexts Mastodon's LD signatures are made over, which don't define `sensitive`
  defp ld_create(%{ap_id: actor_id}) do
    actor_id
    |> create_note()
    |> Map.put("@context", [
      "https://www.w3.org/ns/activitystreams",
      "https://w3id.org/security/v1"
    ])
  end

  describe "with no HTTP signature, and an origin that serves nothing" do
    setup do
      origin_answers_404()
      :ok
    end

    test "a proof that fails is not accepted anyway with `unsigned: :accept`, which is for what nobody signed",
         context do
      create = broken_create(context)

      result = with_incoming_signatures([unsigned: :accept], fn -> delivered_unsigned(create) end)

      assert cancelled_because(result) =~ "bad_signature"
      assert stored(create) == :not_stored
    end

    test "a proof that fails is accepted anyway with `invalid: :accept`", context do
      create = broken_create(context)

      with_incoming_signatures([invalid: :accept], fn ->
        assert {:ok, _} = delivered_unsigned(create)
      end)

      refute stored(create) == :not_stored
      notes = signature_notes()
      assert Enum.any?(notes, &(&1 =~ "bad_signature"))
      assert Enum.any?(notes, &(&1 =~ "accepted_anyway")), inspect(notes)
    end

    test "a proof we cannot check counts as none, so `unsigned: :accept` accepts it anyway",
         context do
      create = signed_create(context, verification_method: context.actor_id <> "#no-such-key")

      with_incoming_signatures([unsigned: :accept], fn ->
        assert {:ok, _} = delivered_unsigned(create)
      end)

      refute stored(create) == :not_stored
      notes = signature_notes()
      assert Enum.any?(notes, &(&1 =~ "unverifiable"))
      assert Enum.any?(notes, &(&1 =~ "accepted_anyway")), inspect(notes)
    end

    test "an LD signature over part of it only, passed on by somebody else, is noted", context do
      verify_ld_signatures!()
      signer = rsa_signer!(context.actor_id <> "-ld")
      create = signer |> ld_create() |> ld_sign(signer) |> put_in(["object", "sensitive"], true)
      relay = %{"signature" => ~s(keyId="https://relay.example/actor#main-key",signature="x")}

      assert {:ok, _} = delivered_unsigned(create, relay)

      assert [note] = signature_notes()
      assert note =~ "partially_unsigned"
    end

    # FEP-8b32 allows the proof on the object alone, and then it stands for the Create around it: but only for an envelope that adds nothing to what was signed, or anyone could wrap someone's signed post in an envelope of their own, addressed as they please
    defp envelope_of_signed_object(%{key: key, actor_id: actor_id}, envelope_changes) do
      followers = "#{actor_id}/followers"
      %{"object" => note} = create = create_note(actor_id)
      signed_note = note |> Map.put("to", [followers]) |> sign(key)

      create
      |> Map.put("to", [followers])
      |> Map.put("object", signed_note)
      |> Map.merge(envelope_changes.(create))
    end

    test "an envelope adding nothing to the signed object it carries is vouched for by the object's proof",
         context do
      create = envelope_of_signed_object(context, fn _ -> %{} end)

      assert {:ok, _} = delivered_unsigned(create)
      assert stored(create) == :integrity_proof
    end

    test "an envelope addressed wider than the signed object it carries is not vouched for by it",
         context do
      create =
        envelope_of_signed_object(context, fn _ ->
          %{"to" => ["https://www.w3.org/ns/activitystreams#Public"]}
        end)

      assert cancelled_because(delivered_unsigned(create)) =~ "envelope_adds_to_object"
      assert stored(create) == :not_stored
    end

    test "an envelope with an id on another host than the object's owner is not vouched for by it",
         context do
      create =
        envelope_of_signed_object(context, fn create ->
          %{"id" => "https://elsewhere.example/activities/#{System.unique_integer([:positive])}"}
          |> Map.put("cc", create["cc"] || [])
        end)

      refute match?({:ok, _}, delivered_unsigned(create))
      assert stored(create) == :not_stored
    end

    test "nothing signed it: refused by default", context do
      create = context.actor_id |> create_note()
      refute match?({:ok, _}, delivered_unsigned(create))

      assert stored(create) == :not_stored
    end

    # `unsigned: :accept` (ACCEPT_UNSIGNED_ACTIVITIES=1) takes anyone's word for who sent what: what it allows, and what other checks still refuse
    test "nothing signed it: accepted with `unsigned: :accept`, and stored as vouched for by nobody",
         context do
      create = context.actor_id |> create_note()

      with_incoming_signatures([unsigned: :accept], fn ->
        assert {:ok, _} = delivered_unsigned(create)
      end)

      assert stored(create) == :unverified
      assert [note] = signature_notes()
      assert note =~ "accepted_anyway"
    end

    test "nothing signed it: with `unsigned: :accept`, an Update naming an object on another host than its actor is still refused",
         context do
      n = System.unique_integer([:positive])

      update =
        context.actor_id
        |> create_note()
        |> Map.put("type", "Update")
        |> put_in(["object", "id"], "https://victim-#{n}.example/objects/#{n}")

      with_incoming_signatures([unsigned: :accept], fn ->
        refute match?({:ok, _}, delivered_unsigned(update))
      end)

      assert stored(update["object"]) == :not_stored
    end

    test "nothing signed it: with `unsigned: :accept`, an Update naming an object on its actor's host is accepted",
         context do
      update =
        context.actor_id
        |> create_note()
        |> Map.put("type", "Update")

      with_incoming_signatures([unsigned: :accept], fn ->
        assert {:ok, _} = delivered_unsigned(update)
      end)
    end
  end
end
