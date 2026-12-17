defmodule ActivityPub.Pruner do
  @moduledoc """
  Prunes old remote data from the database. Our own (local) Tombstones and Deletes are kept, so an object of ours that was deleted still answers with its Tombstone.

  `prune_all/1` runs, in order: `prune_objects/1` (old remote objects, then the activities left pointing at nothing), `prune_deletes/2`, `prune_stale_follow_requests/2`, `prune_undos/2`, `prune_removes/2` and `prune_tombstones/2`. `PruneDatabaseWorker` runs it.

  Every delete runs in batches: each statement removes at most `batch_size` rows and commits on its own, and the loop stops when a batch comes back short. The size is the `batch_size:` option, else `config :activity_pub, :instance, prune_batch_size: n` (default #{10_000}). One statement over a big table can run longer than the database's `statement_timeout`, which cancels it and rolls back all of it, so the table would only keep growing.

  Limitations:
  - A run that stops part way (an error, a restart, a timeout of one batch) keeps what its earlier batches pruned, and the next run continues from there.
  - Rows are not locked between batches: one stored or updated meanwhile is judged by the next batch, or the next run.
  - Each function logs how many rows it pruned. Pick a `batch_size` small enough that one batch finishes well within `statement_timeout`.
  """
  @remote_misc_retention_days 10
  @remote_post_retention_days 30
  @default_prune_batch_size 10_000
  @default_prune_objects [
    prune_orphaned_activities: true,
    keep_threads: false,
    keep_non_public: false
  ]

  alias ActivityPub.Object
  alias ActivityPub.Config
  alias ActivityPub.Utils
  import Utils
  import Ecto.Query
  import ActivityPub.Queries.Fragments
  import Untangle
  require Logger

  @doc """
  Runs all the prunes with `cutoff_days` as the retention of posts (and of the other kinds of rows when given), or the configured retentions when `nil`.

  See `prune_objects/1`, `prune_deletes/2`, `prune_stale_follow_requests/2`, `prune_undos/2`, `prune_removes/2` and `prune_tombstones/2`. Each deletes in batches, and a failure in one stops the run: what earlier batches and earlier prunes deleted stays deleted.
  """
  def prune_all(cutoff_days \\ nil) do
    Logger.info("Pruning old data from the database")
    prune_objects(@default_prune_objects ++ [remote_post_retention_days: cutoff_days])

    prune_deletes(cutoff_days)

    prune_stale_follow_requests(cutoff_days)

    prune_undos(cutoff_days)

    prune_removes(cutoff_days)

    prune_tombstones(cutoff_days)
  end

  @doc """
  Deletes the remote objects that were last stored more than `:remote_post_retention_days` ago (option, else `[:instance, :remote_post_retention_days]`, default #{@remote_post_retention_days}), in batches. Local objects, and those whose actor is on this instance, are kept. Returns the number of objects deleted.

  Options:
  - `:keep_threads`: delete a thread (the rows sharing a `context`) only when its newest row is old and none of its rows is local.
  - `:keep_non_public`: keep non-public posts. Without `:keep_threads` only rows addressed (`to` or `cc`) to the public collection are deleted. With it, a thread holding a non-public Create is kept whole.
  - `:prune_orphaned_activities`: afterwards also run `prune_orphaned_activities/1`.
  - `:batch_size`: rows per statement, see the module doc.

  A run interrupted part way keeps what earlier batches deleted. Limitation: with `:keep_threads`, each batch re-evaluates the thread grouping over the table, so it is slower per batch than the plain path.
  """
  def prune_objects(options \\ @default_prune_objects) do
    # TODO: do not keep threads by default after we're sure reply_to still works for pruned posts

    deadline =
      options[:remote_post_retention_days] ||
        Config.get([:instance, :remote_post_retention_days], @remote_post_retention_days)

    time_deadline = NaiveDateTime.utc_now(Calendar.ISO) |> NaiveDateTime.add(-(deadline * 86_400))

    log_message = "Pruning objects older than #{deadline} days"

    log_message =
      if Keyword.get(options, :keep_non_public) do
        log_message <> ", keeping non public posts"
      else
        log_message
      end

    log_message =
      if Keyword.get(options, :keep_threads) do
        log_message <> ", keeping threads intact"
      else
        log_message
      end

    log_message =
      if Keyword.get(options, :prune_orphaned_activities) do
        log_message <> ", pruning orphaned activities"
      else
        log_message
      end

    Logger.info(log_message)

    pruned =
      if Keyword.get(options, :keep_threads) do
        # Filter objects from threads where:
        # 1. the newest post is still old
        # 2. none of the activities is local
        # 3. optionally none of the posts is non-public
        deletable_context =
          if Keyword.get(options, :keep_non_public) do
            Object
            |> group_by([a], context_of(a))
            |> having(
              [a],
              not fragment(
                # Posts (checked on Create Activity) is non-public
                "bool_or((not(?->'to' \\? ? OR ?->'cc' \\? ?)) and ? ->> 'type' = 'Create')",
                a.data,
                ^Config.public_uri(),
                a.data,
                ^Config.public_uri(),
                a.data
              )
            )
          else
            Object
            |> group_by([a], context_of(a))
          end
          |> having([a], max(a.updated_at) < ^time_deadline)
          |> having([a], not fragment("bool_or(?)", a.local))
          |> select([a], context_of(a))

        Object
        |> where([o], context_of(o) in subquery(deletable_context))
      else
        if Keyword.get(options, :keep_non_public) do
          Object
          |> where(
            [o],
            fragment(
              "?->'to' \\? ? OR ?->'cc' \\? ?",
              o.data,
              ^Config.public_uri(),
              o.data,
              ^Config.public_uri()
            )
          )
        else
          Object
        end
        |> where([o], o.updated_at < ^time_deadline)
        |> where([o], not o.local)
        |> where(
          [o],
          fragment("split_part(?->>'actor', '/', 3) != ?", o.data, ^Utils.ap_base_url())
        )
      end
      |> delete_in_batches("objects", options)

    if Keyword.get(options, :prune_orphaned_activities) do
      prune_orphaned_activities(options)
    end

    pruned
  end

  @doc """
  Deletes, in batches, the remote activities whose `object` (a single id, or a list of ids) is neither stored as an object nor as an activity any more, ie. what `prune_objects/1` left pointing at nothing. Returns the number of activities deleted.

  Option `:batch_size`: rows per statement. Limitation: the two shapes of `object` (a string, a list) are two passes, so a run interrupted between them leaves the second for the next run. Each batch runs the joins again, so it is slow on a big table.
  """
  def prune_orphaned_activities(opts \\ []) do
    batch_size = batch_size(opts)

    # Prune activities who were linked to a single pruned object
    part_1 =
      """
      delete from ap_object
      where id in (
        select a.id from ap_object a
        left join ap_object o on a.data ->> 'object' = o.data ->> 'id'
        left join ap_object a2 on a.data ->> 'object' = a2.data ->> 'id'
        where a.is_object != true 
        and not a.local
        and jsonb_typeof(a."data" -> 'object') = 'string'
        and o.id is null
        and a2.id is null
        limit $1
      )
      """
      |> delete_sql_in_batches("orphaned activities - part 1", batch_size)

    # Prune activities who were linked to an array of pruned objects
    part_2 =
      """
      delete from ap_object
      where id in (
        select a.id from  ap_object a
        join json_array_elements_text((a."data" -> 'object')::json) as j on jsonb_typeof(a."data" -> 'object') = 'array'
        left join ap_object o on j.value = o.data ->> 'id'
        left join ap_object a2 on j.value = a2.data ->> 'id'
        where a.is_object != true 
        group by a.id
        having max(o.data ->> 'id') is null
        and max(a2.data ->> 'id') is null
        limit $1
      )
      """
      |> delete_sql_in_batches("orphaned activities - part 2", batch_size)

    part_1 + part_2
  end

  @doc """
  Deletes, in batches, the remote Delete activities stored more than `cutoff_days` ago (default `[:instance, :remote_misc_retention_days]`, #{@remote_misc_retention_days}). Our own (local) Deletes are kept, as the record of what we deleted. Returns the number deleted. Option `:batch_size`: see the module doc.
  """
  def prune_deletes(cutoff_days, opts \\ []) do
    before_time = cutoff(cutoff_days)

    # `updated_at`: when we stored it (`inserted_at` is when it happened, see `ActivityPub.Utils.published_at/2`)
    from(a in Object,
      where:
        fragment("?->>'type' = ?", a.data, "Delete") and a.updated_at < ^before_time and
          not a.local
    )
    |> delete_in_batches("Delete activities", opts)
  end

  @doc "Deletes, in batches, the Undo activities stored more than `cutoff_days` ago (as `prune_deletes/2`). Returns the number deleted."
  def prune_undos(cutoff_days, opts \\ []) do
    before_time = cutoff(cutoff_days)

    from(a in Object,
      where: fragment("?->>'type' = ?", a.data, "Undo") and a.updated_at < ^before_time
    )
    |> delete_in_batches("Undo activities", opts)
  end

  @doc "Deletes, in batches, the Remove activities stored more than `cutoff_days` ago (as `prune_deletes/2`). Returns the number deleted."
  def prune_removes(cutoff_days, opts \\ []) do
    before_time = cutoff(cutoff_days)

    from(a in Object,
      where: fragment("?->>'type' = ?", a.data, "Remove") and a.updated_at < ^before_time
    )
    |> delete_in_batches("Remove activities", opts)
  end

  @doc "Deletes, in batches, the rejected Follow requests stored more than `cutoff_days` ago (as `prune_deletes/2`). Returns the number deleted."
  def prune_stale_follow_requests(cutoff_days, opts \\ []) do
    before_time = cutoff(cutoff_days)

    from(a in Object,
      where:
        fragment("?->>'type' = ?", a.data, "Follow") and a.updated_at < ^before_time and
          fragment("?->>'state' = ?", a.data, "reject")
    )
    |> delete_in_batches("stale Follow requests", opts)
  end

  @doc "Deletes, in batches, the remote Tombstones stored more than `cutoff_days` ago (as `prune_deletes/2`). Our own (local) Tombstones are kept, so an object of ours that was deleted keeps answering with its Tombstone rather than as unknown. Returns the number deleted."
  def prune_tombstones(cutoff_days, opts \\ []) do
    before_time = cutoff(cutoff_days)

    from(o in Object,
      where:
        fragment("?->>'type' = ?", o.data, "Tombstone") and o.updated_at < ^before_time and
          not o.local
    )
    |> delete_in_batches("old Tombstone activities", opts)
  end

  def remove_embedded_objects do
    Logger.info("Removing embedded objects")

    repo().query!(
      "update ap_object set data = safe_jsonb_set(data, '{object}'::text[], data->'object'->'id') where data->'object'->>'id' is not null;",
      [],
      timeout: :infinity
    )
    |> debug("removed embedded objects")
  end

  defp batch_size(opts) do
    opts[:batch_size] || Config.get([:instance, :prune_batch_size], @default_prune_batch_size)
  end

  # Deletes what `query` selects, `batch_size` rows per statement (each commits on its own), until a batch comes back short. Selecting the ids first keeps the WHERE of `query` as is, so the indexes it uses still apply.
  defp delete_in_batches(query, label, opts) do
    batch_size = batch_size(opts)
    ids = from(o in query, select: o.id, limit: ^batch_size)

    run_batches(label, batch_size, fn ->
      {count, _} =
        from(o in Object, where: o.id in subquery(ids))
        |> repo().delete_all(timeout: :infinity)

      count
    end)
  end

  # `sql` takes the batch size as `$1`
  defp delete_sql_in_batches(sql, label, batch_size) do
    run_batches(label, batch_size, fn ->
      repo().query!(sql, [batch_size], timeout: :infinity).num_rows
    end)
  end

  defp run_batches(label, batch_size, delete_batch, total \\ 0) do
    count = delete_batch.()
    total = total + count

    if count >= batch_size do
      run_batches(label, batch_size, delete_batch, total)
    else
      Logger.info("Pruned #{total} #{label}")
      total
    end
  end

  defp cutoff(cutoff_days) do
    cutoff =
      cutoff_days ||
        Config.get([:instance, :remote_misc_retention_days], @remote_misc_retention_days)

    # Note: Replaced Timex.shift with DateTime.add
    DateTime.utc_now() |> DateTime.add(-cutoff, :day)
  end

  defmodule PruneDatabaseWorker do
    @moduledoc """
    The worker to prune old data from the database.
    """
    require Logger
    use Oban.Worker, queue: :database_prune
    # TODO: schedule this worker to run automatically

    @impl Oban.Worker
    def perform(_job) do
      ActivityPub.Pruner.prune_all()

      :ok
    end
  end
end
