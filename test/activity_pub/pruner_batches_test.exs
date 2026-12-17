defmodule ActivityPub.PrunerBatchesTest do
  @moduledoc """
  The pruner deletes in batches of at most `batch_size` rows per statement, so no statement runs long enough to hit the database's `statement_timeout` (which would roll back the whole prune). The tests count the DELETE statements the repo runs. A `keep_non_public` option keeps non-public posts on both the default and the `keep_threads` path.
  """
  use ActivityPub.DataCase, async: false
  @moduletag :pruner

  alias ActivityPub.Object
  alias ActivityPub.Config

  defp old(days \\ 60),
    do:
      NaiveDateTime.utc_now()
      |> NaiveDateTime.add(-days * 86_400)
      |> NaiveDateTime.truncate(:second)

  defp insert_row!(data, updated_at, attrs \\ %{}) do
    {:ok, object} =
      %{data: data}
      |> Map.merge(%{local: false, is_object: true})
      |> Map.merge(attrs)
      |> Object.changeset()
      |> repo().insert()

    from(o in Object, where: o.id == ^object.id)
    |> repo().update_all(set: [updated_at: updated_at])

    object.id
  end

  defp remote_note!(n, i, updated_at, extra \\ %{}) do
    insert_row!(
      Map.merge(
        %{
          "id" => "https://remote-#{n}.local/notes/#{i}",
          "type" => "Note",
          "actor" => "https://remote-#{n}.local/users/alice"
        },
        extra
      ),
      updated_at
    )
  end

  defp exists?(id), do: repo().exists?(from(o in Object, where: o.id == ^id))

  # the number of DELETE statements on `ap_object` that `fun` makes
  defp count_deletes(fun) do
    test = self()
    handler = "pruner-batches-#{System.unique_integer([:positive])}"
    prefix = repo().config()[:telemetry_prefix]

    :telemetry.attach(
      handler,
      prefix ++ [:query],
      fn _event, _measurements, %{query: query}, _config ->
        if String.match?(query, ~r/^\s*delete\s+from\s+"?ap_object"?/i),
          do: send(test, {:delete_statement, self()})
      end,
      nil
    )

    try do
      fun.()
    after
      :telemetry.detach(handler)
    end

    drain_deletes(test, 0)
  end

  defp drain_deletes(test, count) do
    receive do
      {:delete_statement, ^test} -> drain_deletes(test, count + 1)
    after
      0 -> count
    end
  end

  test "prune_objects deletes old remote objects in batches, and keeps local and recent ones" do
    n = System.unique_integer([:positive])
    olds = for i <- 1..5, do: remote_note!(n, i, old())
    recent = remote_note!(n, 6, NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second))

    local =
      insert_row!(
        %{
          "id" => "https://local-#{n}.local/notes/1",
          "type" => "Note",
          "actor" => "https://local-#{n}.local/users/alice"
        },
        old(),
        %{local: true}
      )

    statements =
      count_deletes(fn ->
        ActivityPub.Pruner.prune_objects(
          keep_threads: false,
          prune_orphaned_activities: false,
          remote_post_retention_days: 30,
          batch_size: 2
        )
      end)

    refute Enum.any?(olds, &exists?/1)
    assert exists?(recent)
    assert exists?(local)
    # 2 + 2 + 1 rows
    assert statements == 3
  end

  test "prune_objects with keep_threads deletes in batches too" do
    n = System.unique_integer([:positive])
    context = "https://remote-#{n}.local/contexts/1"
    olds = for i <- 1..5, do: remote_note!(n, i, old(), %{"context" => context})

    statements =
      count_deletes(fn ->
        ActivityPub.Pruner.prune_objects(
          keep_threads: true,
          remote_post_retention_days: 30,
          batch_size: 2
        )
      end)

    refute Enum.any?(olds, &exists?/1)
    assert statements == 3
  end

  test "prune_orphaned_activities deletes both kinds of orphan in batches" do
    n = System.unique_integer([:positive])

    single =
      for i <- 1..3 do
        insert_row!(
          %{
            "id" => "https://remote-#{n}.local/activities/s#{i}",
            "type" => "Like",
            "actor" => "https://remote-#{n}.local/users/alice",
            "object" => "https://remote-#{n}.local/gone/#{i}"
          },
          old(),
          %{is_object: false}
        )
      end

    multi =
      for i <- 1..3 do
        insert_row!(
          %{
            "id" => "https://remote-#{n}.local/activities/m#{i}",
            "type" => "Announce",
            "actor" => "https://remote-#{n}.local/users/alice",
            "object" => [
              "https://remote-#{n}.local/gone/a#{i}",
              "https://remote-#{n}.local/gone/b#{i}"
            ]
          },
          old(),
          %{is_object: false}
        )
      end

    statements =
      count_deletes(fn -> ActivityPub.Pruner.prune_orphaned_activities(batch_size: 2) end)

    refute Enum.any?(single ++ multi, &exists?/1)
    # 2 + 1 rows for each of the two statements
    assert statements == 4
  end

  test "prune_undos deletes old Undo rows in batches" do
    n = System.unique_integer([:positive])

    undos =
      for i <- 1..3 do
        insert_row!(
          %{
            "id" => "https://remote-#{n}.local/undos/#{i}",
            "type" => "Undo",
            "actor" => "https://remote-#{n}.local/users/alice"
          },
          old(),
          %{is_object: false}
        )
      end

    recent =
      insert_row!(
        %{
          "id" => "https://remote-#{n}.local/undos/recent",
          "type" => "Undo",
          "actor" => "https://remote-#{n}.local/users/alice"
        },
        NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second),
        %{is_object: false}
      )

    statements = count_deletes(fn -> ActivityPub.Pruner.prune_undos(10, batch_size: 2) end)

    refute Enum.any?(undos, &exists?/1)
    assert exists?(recent)
    assert statements == 2
  end

  test "the batch size comes from the instance config when not given" do
    n = System.unique_integer([:positive])
    olds = for i <- 1..5, do: remote_note!(n, i, old())

    previous = Application.get_env(:activity_pub, :instance)

    Application.put_env(
      :activity_pub,
      :instance,
      Keyword.put(previous || [], :prune_batch_size, 2)
    )

    on_exit(fn -> Application.put_env(:activity_pub, :instance, previous) end)

    statements =
      count_deletes(fn ->
        ActivityPub.Pruner.prune_objects(
          keep_threads: false,
          prune_orphaned_activities: false,
          remote_post_retention_days: 30
        )
      end)

    refute Enum.any?(olds, &exists?/1)
    assert statements == 3
  end

  describe "an interrupted run" do
    setup do
      repo().query!("select set_config('bf.deletes', '0', true)")

      repo().query!("""
      create function bf_fail_second_delete() returns trigger as $$
      begin
        perform set_config('bf.deletes', (current_setting('bf.deletes')::int + 1)::text, true);
        if current_setting('bf.deletes')::int >= 2 then
          raise exception 'second batch fails';
        end if;
        return null;
      end $$ language plpgsql
      """)

      repo().query!(
        "create trigger bf_fail_second_delete before delete on ap_object for each statement execute function bf_fail_second_delete()"
      )

      :ok
    end

    test "keeps what earlier batches deleted, and the next run continues" do
      n = System.unique_integer([:positive])
      olds = for i <- 1..5, do: remote_note!(n, i, old())

      opts = [
        keep_threads: false,
        prune_orphaned_activities: false,
        remote_post_retention_days: 30,
        batch_size: 2
      ]

      assert_raise Postgrex.Error, ~r/second batch fails/, fn ->
        ActivityPub.Pruner.prune_objects(opts)
      end

      assert Enum.count(olds, &exists?/1) == 3

      repo().query!("drop trigger bf_fail_second_delete on ap_object")
      ActivityPub.Pruner.prune_objects(opts)

      refute Enum.any?(olds, &exists?/1)
    end
  end

  describe "keep_non_public" do
    defp public_and_private(n, extra \\ %{}) do
      public =
        remote_note!(
          n,
          1,
          old(),
          Map.merge(%{"type" => "Create", "to" => [Config.public_uri()], "cc" => []}, extra)
        )

      private =
        remote_note!(
          n,
          2,
          old(),
          Map.merge(
            %{"type" => "Create", "to" => ["https://remote-#{n}.local/users/bob"], "cc" => []},
            extra
          )
        )

      {public, private}
    end

    test "without keep_threads, prunes old public posts and keeps non-public ones" do
      n = System.unique_integer([:positive])
      {public, private} = public_and_private(n)

      ActivityPub.Pruner.prune_objects(
        keep_non_public: true,
        keep_threads: false,
        remote_post_retention_days: 30
      )

      refute exists?(public)
      assert exists?(private)
    end

    test "with keep_threads, prunes old public threads and keeps those with a non-public post" do
      n = System.unique_integer([:positive])

      public =
        remote_note!(n, 1, old(), %{
          "type" => "Create",
          "to" => [Config.public_uri()],
          "cc" => [],
          "context" => "https://remote-#{n}.local/contexts/public"
        })

      private =
        remote_note!(n, 2, old(), %{
          "type" => "Create",
          "to" => ["https://remote-#{n}.local/users/bob"],
          "cc" => [],
          "context" => "https://remote-#{n}.local/contexts/private"
        })

      ActivityPub.Pruner.prune_objects(
        keep_non_public: true,
        keep_threads: true,
        remote_post_retention_days: 30
      )

      refute exists?(public)
      assert exists?(private)
    end
  end
end
