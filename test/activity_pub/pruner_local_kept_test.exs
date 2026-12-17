defmodule ActivityPub.PrunerLocalKeptTest do
  @moduledoc """
  The pruner removes old remote data only: our own (local) Tombstones and Deletes are kept, so a post of ours that was deleted keeps answering with its Tombstone rather than as unknown.
  """
  use ActivityPub.Web.ConnCase, async: false
  @moduletag :pruner

  import ActivityPub.Factory
  import Ecto.Query
  import Plug.Conn
  import Phoenix.ConnTest

  alias ActivityPub.Object
  alias ActivityPub.Pruner

  # these tests check what is served, not who may fetch it, so they fetch unsigned
  setup do
    clear_config([:reject_unsigned], false)
  end

  defp old(days \\ 60),
    do:
      NaiveDateTime.utc_now()
      |> NaiveDateTime.add(-days * 86_400)
      |> NaiveDateTime.truncate(:second)

  defp insert_row!(data, updated_at, attrs) do
    {:ok, object} =
      %{data: data}
      |> Map.merge(%{is_object: false})
      |> Map.merge(attrs)
      |> Object.changeset()
      |> repo().insert()

    from(o in Object, where: o.id == ^object.id)
    |> repo().update_all(set: [updated_at: updated_at])

    object.id
  end

  defp exists?(id), do: repo().exists?(from(o in Object, where: o.id == ^id))

  # an old Tombstone and an old Delete each, one of ours and one of a remote instance
  defp old_rows! do
    n = System.unique_integer([:positive])
    host = ActivityPub.Utils.ap_base_url()

    tombstone = fn id, local ->
      insert_row!(
        %{"id" => id, "type" => "Tombstone", "formerType" => "Note", "deleted" => "2020-01-01"},
        old(),
        %{local: local, is_object: true}
      )
    end

    delete = fn id, actor, local ->
      insert_row!(
        %{"id" => id, "type" => "Delete", "actor" => actor, "object" => "#{id}/gone"},
        old(),
        %{local: local}
      )
    end

    %{
      local_tombstone: tombstone.("#{host}/pub/objects/lt-#{n}", true),
      remote_tombstone: tombstone.("https://remote-#{n}.local/notes/rt", false),
      local_delete: delete.("#{host}/pub/activities/ld-#{n}", "#{host}/pub/actors/me", true),
      remote_delete:
        delete.(
          "https://remote-#{n}.local/activities/rd",
          "https://remote-#{n}.local/users/alice",
          false
        )
    }
  end

  test "prune_tombstones keeps an old local Tombstone and prunes an old remote one" do
    rows = old_rows!()
    assert exists?(rows.local_tombstone) and exists?(rows.remote_tombstone)

    assert Pruner.prune_tombstones(30) >= 1

    refute exists?(rows.remote_tombstone)
    assert exists?(rows.local_tombstone)
  end

  test "prune_deletes keeps an old local Delete and prunes an old remote one" do
    rows = old_rows!()
    assert exists?(rows.local_delete) and exists?(rows.remote_delete)

    assert Pruner.prune_deletes(30) >= 1

    refute exists?(rows.remote_delete)
    assert exists?(rows.local_delete)
  end

  test "prune_all keeps the local Tombstone and Delete and prunes the remote ones" do
    rows = old_rows!()
    assert Enum.all?(Map.values(rows), &exists?/1)

    Pruner.prune_all(30)

    refute exists?(rows.remote_tombstone)
    refute exists?(rows.remote_delete)
    assert exists?(rows.local_tombstone)
    assert exists?(rows.local_delete)
  end

  defp get_it(pointer_id) do
    build_conn()
    |> put_req_header("accept", "application/activity+json")
    |> get("/pub/objects/#{pointer_id}")
  end

  # the route finds an object by the pointer its adapter gave it, as `deleted_object_served_test.exs` does
  defp with_pointer(object_id) do
    pointer_id = local_actor().user.id
    {:ok, row} = Object.get_uncached(ap_id: object_id)

    {:ok, _} =
      repo().get(Object, row.id)
      |> Ecto.Changeset.change(%{pointer_id: pointer_id})
      |> repo().update()

    pointer_id
  end

  test "a deleted local post still answers with its Tombstone, not as unknown, after prune_all" do
    note = local_note()
    assert note.local
    object_id = note.data["id"]

    {:ok, live} = Object.get_uncached(ap_id: object_id)
    assert {:ok, _delete} = ActivityPub.delete(live, true)

    assert {:ok, %Object{data: %{"type" => "Tombstone"}, local: true} = tombstone} =
             Object.get_uncached(ap_id: object_id)

    pointer_id = with_pointer(object_id)

    # age the whole deletion (the Tombstone and our Delete) past the cutoff, after the pointer update that touches `updated_at`
    from(o in Object,
      where: o.id == ^tombstone.id or fragment("?->>'object' = ?", o.data, ^object_id)
    )
    |> repo().update_all(set: [updated_at: old()])
    |> then(fn {count, _} -> assert count >= 1, "control: the deletion was aged" end)

    assert NaiveDateTime.compare(repo().get(Object, tombstone.id).updated_at, old(30)) == :lt,
           "control: the Tombstone is older than the cutoff"

    before_prune = get_it(pointer_id)

    assert before_prune.status == 410 and
             Jason.decode!(before_prune.resp_body)["type"] == "Tombstone",
           "control: the deleted post is served as a Tombstone before the prune, got #{before_prune.status}: #{before_prune.resp_body}"

    Pruner.prune_all(30)

    # the cache would answer for a while: drop it, as when its entry expires
    Object.invalidate_cache(tombstone)
    assert exists?(tombstone.id), "the Tombstone row itself is kept"

    after_prune = get_it(pointer_id)
    assert after_prune.status == before_prune.status
    assert Jason.decode!(after_prune.resp_body)["type"] == "Tombstone"
  end
end
