defmodule ActivityPub.Federator.IncomingErrorReasonsTest do
  @moduledoc """
  What an incoming-federation job reports names what happened: a failure that a retry would not change is cancelled, with a reason an admin can read in Federation Status, and only a transient one (no answer, a 5xx) stays an error to retry.
  """
  use ActivityPub.DataCase, async: false

  import ActivityPub.Factory

  alias ActivityPub.Federator.Transformer
  alias ActivityPub.Federator.Workers.ReceiverWorker

  @public "https://www.w3.org/ns/activitystreams#Public"

  setup do
    n = System.unique_integer([:positive])
    owner_id = "https://owner-#{n}.example/users/owner"
    actor(ap_id: owner_id)
    note_id = "#{owner_id}/notes/#{n}"

    Tesla.Mock.mock(fn %{method: :get} -> %Tesla.Env{status: 404, body: ""} end)

    assert {:ok, _} =
             Transformer.handle_incoming(
               %{
                 "@context" => "https://www.w3.org/ns/activitystreams",
                 "id" => "#{owner_id}/activities/#{n}",
                 "type" => "Create",
                 "actor" => owner_id,
                 "to" => [@public],
                 "object" => %{
                   "id" => note_id,
                   "type" => "Note",
                   "attributedTo" => owner_id,
                   "content" => "<p>to be deleted</p>",
                   "to" => [@public]
                 }
               },
               from_inbox: true,
               authenticated: :http_signature,
               signed_by: owner_id
             )

    %{n: n, owner_id: owner_id, note_id: note_id}
  end

  defp job(received, signed_by) do
    %Oban.Job{
      attempt: 1,
      args: %{
        "op" => "incoming_ap_doc",
        "params" => received,
        "repo" => ActivityPub.Utils.repo(),
        "signed_by" => signed_by
      }
    }
  end

  # signed by somebody else than the owner, so the origin is asked
  defp delete_job(%{n: n, owner_id: owner_id, note_id: note_id}) do
    job(
      %{
        "@context" => "https://www.w3.org/ns/activitystreams",
        "id" => "#{owner_id}/activities/delete-#{n}",
        "type" => "Delete",
        "actor" => owner_id,
        "to" => [@public],
        "object" => note_id
      },
      "https://admin-#{n}.example/users/admin"
    )
  end

  describe "a Delete of a post we hold, whose origin is asked whether it is gone" do
    test "stays an error to retry when the origin fails (5xx)", context do
      note_id = context.note_id
      Tesla.Mock.mock(fn %{method: :get, url: ^note_id} -> %Tesla.Env{status: 503, body: ""} end)

      assert {:error, reason} = ReceiverWorker.perform(delete_job(context))
      refute inspect(reason) =~ "still has"
      refute reason == :not_deleted
    end

    for failure <- [:timeout, :nxdomain, :econnrefused] do
      test "stays an error to retry when the origin cannot be reached (#{failure})", context do
        note_id = context.note_id
        Tesla.Mock.mock(fn %{method: :get, url: ^note_id} -> {:error, unquote(failure)} end)

        assert {:error, reason} = ReceiverWorker.perform(delete_job(context))
        refute reason == :not_deleted
      end
    end

    test "control: is cancelled, saying so, when the origin still serves it", context do
      note_id = context.note_id

      Tesla.Mock.mock(fn %{method: :get, url: ^note_id} ->
        Tesla.Mock.json(%{
          "@context" => "https://www.w3.org/ns/activitystreams",
          "id" => note_id,
          "type" => "Note",
          "attributedTo" => context.owner_id,
          "content" => "still here"
        })
      end)

      assert {:cancel, :not_deleted} = ReceiverWorker.perform(delete_job(context))
    end
  end

  defp like(n, remote_id, object) do
    %{
      "@context" => "https://www.w3.org/ns/activitystreams",
      "id" => "#{remote_id}/likes/#{n}",
      "type" => "Like",
      "actor" => remote_id,
      "object" => object,
      "to" => [@public]
    }
  end

  describe "an activity that refers to something we do not hold and its origin does not serve" do
    setup %{n: n} do
      remote_id = "https://liker-#{n}.example/users/liker"
      actor(ap_id: remote_id)
      gone = "https://gone-#{n}.example/statuses/#{n}"
      Tesla.Mock.mock(fn %{method: :get} -> %Tesla.Env{status: 404, body: ""} end)
      %{remote_id: remote_id, gone: gone}
    end

    test "is cancelled with a reason that names what was looked for", %{
      n: n,
      remote_id: remote_id,
      gone: gone
    } do
      like = %{
        "@context" => "https://www.w3.org/ns/activitystreams",
        "id" => "#{remote_id}/likes/#{n}",
        "type" => "Like",
        "actor" => remote_id,
        "object" => gone,
        "to" => [@public]
      }

      assert {:cancel, {:not_found, reason}} = ReceiverWorker.perform(job(like, remote_id))
      assert reason =~ gone
      assert reason =~ "Like"
    end

    for {label, failure} <- [
          timeout: {:error, :timeout},
          nxdomain: {:error, :nxdomain},
          server_error: {:ok, 503}
        ] do
      test "a Like whose object its origin could not answer for (#{label}) stays an error to retry",
           %{n: n, remote_id: remote_id, gone: gone} do
        failure =
          case unquote(Macro.escape(failure)) do
            {:ok, status} -> %Tesla.Env{status: status, body: ""}
            error -> error
          end

        Tesla.Mock.mock(fn %{method: :get, url: ^gone} -> failure end)

        assert {:error, reason} = ReceiverWorker.perform(job(like(n, remote_id, gone), remote_id))
        refute reason == :not_found
      end
    end

    test "is cancelled, saying so, when its origin serves a document of another host", %{
      n: n,
      remote_id: remote_id,
      gone: gone
    } do
      Tesla.Mock.mock(fn
        %{method: :get, url: ^gone} ->
          Tesla.Mock.json(%{
            "@context" => "https://www.w3.org/ns/activitystreams",
            "id" => "https://elsewhere-#{n}.example/statuses/1",
            "type" => "Note",
            "attributedTo" => remote_id,
            "content" => "not from here"
          })

        %{method: :get} ->
          %Tesla.Env{status: 404, body: ""}
      end)

      assert {:cancel, :wrong_id_host} =
               ReceiverWorker.perform(job(like(n, remote_id, gone), remote_id))
    end
  end
end
