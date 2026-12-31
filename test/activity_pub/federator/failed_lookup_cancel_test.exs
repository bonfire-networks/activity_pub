defmodule ActivityPub.Federator.FailedLookupCancelTest do
  @moduledoc """
  An activity about something that does not exist (its actor is gone from its origin, or it answers a follow we never sent) is not retried: the job is cancelled, saying what the activity was looking for. A lookup that may succeed later stays an error, so the job is retried.
  """
  use ActivityPub.DataCase, async: false

  import ActivityPub.Factory
  import Tesla.Mock

  alias ActivityPub.Federator.Workers.ReceiverWorker

  @gone "https://gone.local/users/gone"
  @failing "https://failing.local/users/failing"

  setup do
    mock_global(fn
      %{url: "https://failing.local" <> _} -> %Tesla.Env{status: 500, body: ""}
      _ -> %Tesla.Env{status: 404, body: ""}
    end)

    :ok
  end

  defp receive_activity(activity) do
    n = System.unique_integer([:positive])

    received =
      Map.merge(
        %{
          "@context" => "https://www.w3.org/ns/activitystreams",
          "id" => "#{activity["actor"]}/activities/#{n}"
        },
        activity
      )

    ReceiverWorker.perform(%Oban.Job{
      attempt: 1,
      args: %{
        "op" => "incoming_ap_doc",
        "params" => received,
        "repo" => ActivityPub.Utils.repo(),
        "signed_by" => received["actor"]
      }
    })
  end

  defp remote_actor,
    do: actor(ap_id: "https://remote.local/users/#{System.unique_integer([:positive])}")

  test "a Flag by an actor that is gone is cancelled" do
    assert {:cancel, {:not_found, "the Flag " <> _}} =
             receive_activity(%{
               "type" => "Flag",
               "actor" => @gone,
               "object" => [ap_id(local_actor())]
             })
  end

  test "a Flag by an actor whose server fails to answer is retried" do
    assert {:error, _} =
             receive_activity(%{
               "type" => "Flag",
               "actor" => @failing,
               "object" => [ap_id(local_actor())]
             })
  end

  defp update_of_itself(actor_id) do
    %{
      "type" => "Update",
      "actor" => actor_id,
      "object" => %{
        "id" => actor_id,
        "type" => "Person",
        "preferredUsername" => "updated",
        "inbox" => actor_id <> "/inbox"
      }
    }
  end

  test "an Update of an actor we do not hold is cancelled" do
    assert {:cancel, {:not_found, "the Update " <> _}} =
             receive_activity(update_of_itself(@gone))
  end

  test "an Update of an actor we hold, whose server fails to answer, is retried, with the reason the fetch gave" do
    actor(ap_id: @failing)

    assert {:error, reason} = receive_activity(update_of_itself(@failing))
    assert {:error, ^reason} = ActivityPub.Federator.Fetcher.fetch_fresh_object_from_id(@failing)
  end

  defp unheld_id, do: "#{ActivityPub.Web.base_url()}/pub/objects/#{Ecto.UUID.generate()}"

  test "an Accept of a follow we do not hold is cancelled" do
    assert {:cancel, {:not_found, "the Accept " <> _}} =
             receive_activity(%{
               "type" => "Accept",
               "actor" => remote_actor().ap_id,
               "object" => unheld_id()
             })
  end

  # one of a follow we do not hold is cancelled too, with a reason of its own (`follow_from_copy/2`)
  test "a Reject by an actor we do not know is cancelled" do
    assert {:cancel, {:not_found, "the Reject " <> _}} =
             receive_activity(%{
               "type" => "Reject",
               "actor" => @gone,
               "object" => unheld_id()
             })
  end

  test "a Block by an actor that is gone is cancelled" do
    assert {:cancel, {:not_found, "the Block " <> _}} =
             receive_activity(%{
               "type" => "Block",
               "actor" => @gone,
               "object" => ap_id(local_actor())
             })
  end

  test "a Block on behalf of a group, of an actor that is gone, is cancelled" do
    assert {:cancel, {:not_found, "the Block " <> _}} =
             receive_activity(%{
               "type" => "Block",
               "actor" => remote_actor().ap_id,
               "object" => @gone,
               "target" => "https://remote.local/c/group"
             })
  end
end
