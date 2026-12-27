defmodule ActivityPub.Federator.WrappedCancelTest do
  @moduledoc """
  A job's work that ends in a `{:cancel, reason}` is cancelled even when a caller on the way wrapped it in `{:error, _}` (as `Untangle.error/1` does): retrying would get the same refusal.
  """
  use ExUnit.Case, async: true

  defmodule ReturnsGivenWorker do
    use ActivityPub.Federator.Worker, queue: "federator_incoming"

    @impl ActivityPub.Federator.Worker
    def perform_job(%Oban.Job{args: %{"return" => return}}), do: :erlang.binary_to_term(return)
  end

  defp perform(return),
    do:
      ReturnsGivenWorker.perform(%Oban.Job{
        args: %{"return" => :erlang.term_to_binary(return)},
        attempt: 1
      })

  test "a cancel is cancelled" do
    assert {:cancel, "You do not have permission "} =
             perform({:cancel, "You do not have permission "})
  end

  test "a cancel wrapped in an error is cancelled" do
    assert {:cancel, "You do not have permission "} =
             perform({:error, {:cancel, "You do not have permission "}})
  end

  test "an error that is not a cancel stays an error, so the job is retried" do
    assert {:error, :timeout} = perform({:error, :timeout})
  end

  test "a not found is cancelled with its code, which Federation Status writes out" do
    assert {:cancel, :not_found} = perform({:error, :not_found})
  end

  test "a fetch error that was remembered is read as the fetch gave it: not found is cancelled" do
    assert {:cancel, _} = perform({:error, {:remote_error, :not_found}})
  end

  test "a fetch error that was remembered is read as the fetch gave it: no answer stays an error" do
    assert {:error, :network_error} = perform({:error, {:remote_error, :network_error}})
  end

  for code <- [
        :wrong_id_host,
        :local_id_claimed,
        :owner_change_not_allowed,
        :not_in_also_known_as,
        :not_contained,
        :not_deleted,
        :nothing_to_undo,
        :not_public,
        :not_allowed,
        :not_permitted,
        :already_exists
      ] do
    test "the permanent refusal #{code} is cancelled with its code" do
      assert {:cancel, unquote(code)} = perform({:error, unquote(code)})
    end
  end

  test "a fetch refused because the host has a private address is cancelled with that code" do
    assert {:cancel, :reserved_address} = perform({:error, {:ssrf, :reserved_address}})
  end

  test "a host that did not resolve stays an error, so the job is retried" do
    for reason <- [:unresolvable_host, :resolution_failed] do
      assert {:error, {:ssrf, ^reason}} = perform({:error, {:ssrf, reason}})
    end
  end

  for result <- [{:ok, :skip}, {:error, :skip}, :skip] do
    test "#{inspect(result)} is cancelled as skipped" do
      assert {:cancel, :skip} = perform(unquote(Macro.escape(result)))
    end
  end

  for result <- [{:ok, :ignore}, {:error, :ignore}, :ignore] do
    test "#{inspect(result)} is cancelled as ignored" do
      assert {:cancel, :ignore} = perform(unquote(Macro.escape(result)))
    end
  end

  test "a skip with a reason keeps the reason as the detail" do
    assert {:cancel, {:skip, "the actor is blocked"}} = perform({:skip, "the actor is blocked"})
  end

  test "an unexpected return value is reported with the value in the message" do
    assert {:error, error} = perform(:weird)
    assert inspect(error) =~ ":weird"
  end
end
