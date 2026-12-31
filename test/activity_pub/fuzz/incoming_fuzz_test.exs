defmodule ActivityPub.IncomingFuzzTest do
  @moduledoc """
  Feeds a folder of ActivityStreams documents (`*.jsonld`, named `<type>-<n>.jsonld`) through `Transformer.handle_incoming/2`, and so through the adapter, and reports which ones crash or lose data. Made for https://github.com/social-web-foundation/activitypub-fuzz-data

  In an ordinary run it takes the documents that once exposed a bug (`test/fixtures/fuzz`). `just test-fuzz-incoming` runs it on a clone of the whole dataset instead (`AP_FUZZ_DIR`). `AP_FUZZ_PER_TYPE` is how many files of each type to take, lowest number first, or `all`. With `AP_FUZZ_BUGS_FILE`, each crash or loss is also added to that file as it happens.

  Each document gets one outcome:

  - crashed: raised, exited or threw, which is always a bug
  - lost: accepted, but what was stored has fewer `to`, `cc`, `tag` or `attachment` entries than were sent
  - refused: an error was returned, which may be right (eg. an actor that can't be fetched), so it is only reported
  - ok: accepted, or skipped as a type we don't model

  `Untangle.err` usually raises in tests. Here it carries on as in production, and what it was called with is listed at the end, whatever the outcome was.

  No request leaves the machine: a document's own embedded objects are served by their id, the actors it names are made up, and anything else is a 404.
  """
  use ActivityPub.DataCase, async: false

  alias ActivityPub.Federator.Transformer
  alias Ecto.Adapters.SQL.Sandbox

  @fixtures Path.expand("../../fixtures/fuzz", __DIR__)

  @moduletag :fuzz
  @moduletag timeout: :infinity

  @author_keys ["actor", "attributedTo"]

  test "no document crashes or loses data" do
    dir = System.get_env("AP_FUZZ_DIR", @fixtures)
    files = files(dir, System.get_env("AP_FUZZ_PER_TYPE", "all"))
    assert files != [], "no .jsonld files in #{dir}"

    Process.put(:untangle_err, :flag)

    # megabytes otherwise. For the logs of one document, copy it to a folder of its own and run with `AP_FUZZ_LOG=yes`
    if System.get_env("AP_FUZZ_LOG") != "yes", do: Logger.put_process_level(self(), :none)

    started = System.monotonic_time(:millisecond)

    {results, flagged} =
      files
      |> Enum.map(fn path ->
        Process.delete(:untangle_flagged)
        file = Path.basename(path)
        outcome = outcome(path)
        write_bug(file, outcome)
        messages = :untangle_flagged |> Process.get([]) |> Enum.map(&reason/1) |> Enum.uniq()
        {{file, outcome}, Enum.map(messages, &{&1, file})}
      end)
      |> Enum.unzip()

    took = System.monotonic_time(:millisecond) - started

    report(results, List.flatten(flagged), took)

    bugs = Enum.filter(results, fn {_, {kind, _}} -> kind in [:crashed, :lost] end)
    assert bugs == [], "#{length(bugs)} of #{length(files)} documents crashed or lost data"
  end

  # as it happens, since the report only comes once every document is done
  defp write_bug(file, {kind, reason}) when kind in [:crashed, :lost] do
    if path = System.get_env("AP_FUZZ_BUGS_FILE"),
      do: File.write!(path, "#{kind}\t#{file}\t#{reason}\n", [:append])
  end

  defp write_bug(_file, _outcome), do: :ok

  defp files(dir, per_type) do
    by_type =
      Path.join(dir, "*.jsonld")
      |> Path.wildcard()
      |> Enum.group_by(&type_of/1)

    by_type
    |> Enum.sort()
    |> Enum.flat_map(fn {_type, files} ->
      files |> Enum.sort_by(&number_of/1) |> take(per_type)
    end)
  end

  defp take(files, "all"), do: files
  defp take(files, count), do: Enum.take(files, String.to_integer(count))

  defp type_of(path), do: path |> Path.basename(".jsonld") |> String.replace(~r/-\d+$/, "")

  defp number_of(path),
    do:
      path |> Path.basename(".jsonld") |> String.split("-") |> List.last() |> String.to_integer()

  defp outcome(path) do
    fresh_database()
    ActivityPub.Utils.cache_clear()

    doc = path |> File.read!() |> Jason.decode!()
    served = served(doc)
    Tesla.Mock.mock_global(&respond(&1, served))

    try do
      doc
      |> Transformer.handle_incoming(
        from_inbox: true,
        authenticated: :http_signature,
        signed_by:
          Enum.find_value(
            @author_keys,
            &(doc[&1] |> List.wrap() |> Enum.find_value(fn e -> ref(e) end))
          )
      )
      |> judge(doc)
    rescue
      e ->
        if System.get_env("AP_FUZZ_LOG") == "yes",
          do: IO.puts(Exception.format(:error, e, __STACKTRACE__))

        {:crashed, "#{inspect(e.__struct__)} #{message(e)} at #{our_line(__STACKTRACE__)}"}
    catch
      kind, reason ->
        {:crashed,
         "#{kind} #{reason |> inspect() |> String.slice(0, 80)} at #{our_line(__STACKTRACE__)}"}
    end
  end

  # only of an exception raised by hand: the message of another may quote the document, which would put each in a group of its own
  defp message(%RuntimeError{message: message}), do: inspect(reason(message))

  # of a document only what kind of value it is, so that each doesn't get a group of its own
  defp message(%Protocol.UndefinedError{protocol: protocol, value: value}),
    do: "#{inspect(protocol)} of #{shape(value)}"

  defp message(%WithClauseError{term: term}), do: "of #{reason(term)}"

  defp message(_), do: ""

  # what one document stored must not change how the next is handled
  defp fresh_database do
    Sandbox.checkin(repo())
    :ok = Sandbox.checkout(repo())
    Sandbox.mode(repo(), {:shared, self()})
  end

  defp judge({:ok, %{data: %{}} = stored}, doc) do
    case lost(stored_copy(stored, doc), doc) do
      [] -> {:ok, "stored"}
      lost -> {:lost, Enum.join(lost, ", ")}
    end
  end

  defp judge({:ok, other}, _doc), do: {:ok, "not stored as an object: #{shape(other)}"}
  defp judge({:error, reason}, _doc), do: {:refused, reason(reason)}
  defp judge({kind, reason}, _doc) when is_atom(kind), do: {:refused, "#{kind} #{reason(reason)}"}
  defp judge(other, _doc), do: {:refused, reason(other)}

  # a document that isn't an activity comes back as the object of the `Create` made for it
  defp stored_copy(
         %{data: %{"type" => "Create"} = create, object: %{data: %{} = object}},
         %{"type" => type}
       ),
       do: if("Create" in List.wrap(type), do: create, else: object)

  defp stored_copy(%{data: data}, _doc), do: data

  defp lost(stored, doc) do
    addressing =
      for field <- ["to", "cc"],
          kept = stored[field] |> List.wrap() |> Enum.map(&ref/1),
          entry <- List.wrap(doc[field]),
          id = ref(entry),
          # the short forms of Public are stored as the full URI
          id not in ["as:Public", "Public"],
          id not in kept,
          uniq: true,
          do: "#{field} (#{shape(entry)})"

    counted =
      for field <- ["tag", "attachment"],
          length(List.wrap(stored[field])) < length(List.wrap(doc[field])),
          do: field

    if System.get_env("AP_FUZZ_LOG") == "yes" do
      for field <- counted,
          do: IO.inspect(%{sent: doc[field], stored: stored[field]}, label: "lost from #{field}")
    end

    addressing ++ counted
  end

  defp ref(id) when is_binary(id), do: id
  defp ref(%{"id" => id}) when is_binary(id), do: id
  defp ref(%{"href" => href}) when is_binary(href), do: href
  defp ref(_), do: nil

  defp shape(%{"type" => "Link"}), do: "Link"
  defp shape(%struct{}), do: inspect(struct)
  defp shape(%{}), do: "object"
  defp shape(value) when is_binary(value), do: "string"
  defp shape(value), do: value |> inspect() |> String.slice(0, 40)

  # ids and URLs are taken out, so that refusals with one cause are counted together
  defp reason(reason) when is_binary(reason),
    do:
      reason |> String.replace(~r/(https?|did|urn|tag):[^\s"']+/, "<id>") |> String.slice(0, 160)

  defp reason(%struct{}), do: inspect(struct)
  defp reason(reason), do: reason |> inspect(limit: 5) |> reason()

  defp our_line(stacktrace) do
    lines =
      for {module, fun, _arity, location} <- stacktrace,
          name = inspect(module),
          module != __MODULE__ and String.starts_with?(name, ["ActivityPub", "Bonfire"]),
          do: "#{name}.#{fun} #{location[:file]}:#{location[:line]}"

    # with who called it, as the line that raised is often a shared lookup
    if lines == [],
      do: "a line outside our code",
      else: lines |> Enum.take(3) |> Enum.join("\n        from ")
  end

  defp served(doc) do
    embedded = doc |> embedded() |> Map.new(&{&1["id"], &1})

    doc
    |> authors()
    |> Enum.reduce(embedded, fn id, served ->
      Map.update(served, id, person(id), &Map.merge(person(id), &1))
    end)
  end

  defp embedded(%{} = map) do
    nested = map |> Map.values() |> Enum.flat_map(&embedded/1)
    if is_binary(map["id"]) and map["type"], do: [map | nested], else: nested
  end

  defp embedded(list) when is_list(list), do: Enum.flat_map(list, &embedded/1)
  defp embedded(_), do: []

  defp authors(%{} = map) do
    named = for key <- @author_keys, entry <- List.wrap(map[key]), id = ref(entry), do: id
    named ++ (map |> Map.values() |> Enum.flat_map(&authors/1))
  end

  defp authors(list) when is_list(list), do: Enum.flat_map(list, &authors/1)
  defp authors(_), do: []

  defp person(id) do
    %{
      "@context" => "https://www.w3.org/ns/activitystreams",
      "type" => "Person",
      "id" => id,
      "preferredUsername" => "fuzz#{:erlang.phash2(id)}",
      "name" => "Fuzz",
      "inbox" => "#{id}/inbox",
      "outbox" => "#{id}/outbox",
      "followers" => "#{id}/followers"
    }
  end

  defp respond(%{method: :get, url: url}, served) when is_map_key(served, url) do
    %Tesla.Env{
      status: 200,
      url: url,
      headers: [{"content-type", "application/activity+json"}],
      body: Jason.encode!(served[url])
    }
  end

  defp respond(%{url: url}, _served), do: %Tesla.Env{status: 404, url: url, body: ""}

  defp report(results, flagged, took) do
    IO.puts("\n── #{length(results)} documents in #{took} ms ──")

    for kind <- [:crashed, :lost, :refused, :ok] do
      print_groups(kind, for({file, {^kind, cause}} <- results, do: {cause, file}))
    end

    print_groups("calls of `Untangle.err`, by message and document", flagged)
  end

  defp print_groups(title, causes_and_files) do
    IO.puts("\n#{title}: #{length(causes_and_files)}")

    causes_and_files
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.sort_by(fn {_, files} -> -length(files) end)
    |> Enum.each(fn {cause, files} ->
      IO.puts("  #{length(files)} × #{cause}\n      #{files |> Enum.take(3) |> Enum.join(", ")}")
    end)
  end
end
