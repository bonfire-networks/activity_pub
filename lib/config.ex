defmodule ActivityPub.Config do
  defmodule Error do
    defexception [:message]
  end

  import Untangle

  @public_uri "https://www.w3.org/ns/activitystreams#Public"

  def public_uri, do: @public_uri

  def public_uris,
    do: [
      public_uri(),
      "as:Public",
      "Public",
      as_local_public()
    ]

  def as_local_public, do: ActivityPub.Web.base_url() <> "/#Public"

  def supported_actor_types,
    do:
      get([:instance, :supported_actor_types]) ||
        [
          "Person",
          "Application",
          "Service",
          "Organization",
          "Group"
        ]

  def supported_activity_types,
    do:
      get([:instance, :supported_activity_types]) ||
        [
          "Create",
          "Update",
          "Delete",
          "Follow",
          "Accept",
          "Reject",
          "Add",
          "Remove",
          "Like",
          "Announce",
          "Undo",
          "Block",
          "Flag",
          "Dislike",
          "Ignore",
          "Invite",
          "Join",
          "Leave",
          "Listen",
          "Move",
          "Offer",
          "Read",
          "TentativeReject",
          "TentativeAccept",
          "View",
          "EmojiReact",
          # a moderator closing a thread to further replies, sent by Lemmy (and announced by the community) with the reason in `summary`
          "Lock"
        ]

  # TODO: support PeerTube's stat activities (`View` pings at `/accounts/peertube/views/videos/<id>/<uuid>`, carrying the video's view count) instead of skipping them, eg. to show a view count on the video
  @doc "Incoming activity types we receive but never store or hand to the adapter, because nothing models them (eg. PeerTube `View` pings, which arrive again and again). They are skipped before `Object.insert`. Read at compile time, since the guards in `Transformer.handle_incoming/2` and the adapter's `Incoming.receive_activity/1` match on it."
  def skip_activity_types,
    do: get([:instance, :skip_activity_types]) || ["View", "Listen", "WatchAction"]

  def all_supported_activity_types,
    do: supported_activity_types() ++ supported_intransitive_types()

  def supported_intransitive_types,
    do:
      get([:instance, :supported_intransitive_types]) ||
        [
          "IntransitiveActivity",
          "Arrive",
          "Travel",
          "Question"
        ]

  def known_object_fetchable_types,
    do:
      get([:instance, :known_object_fetchable_types]) ||
        [
          # standard AS objects:
          "Article",
          # "Audio",
          "Document",
          "Event",
          # "Image",
          "Note",
          "Page",
          "Place",
          "Profile",
          # "Relationship",
          "Tombstone"
          # "Video",
          # "Link",
          # "Mention",
        ]

  # ^ Note: should avoid using this since we want to support any object types, including ones not in ActivityStreams

  def known_object_extra_types,
    do:
      get([:instance, :known_object_extra_types]) ||
        [
          # standard AS objects:
          # "Article",
          "Audio",
          # "Document",
          # "Event",
          # "Image",
          # "Note",
          # "Page",
          # "Place",
          # "Profile",
          "Relationship",
          # "Tombstone",
          "Video",
          "Link",
          "Mention",
          # extras:
          "ChatMessage",
          "Location",
          "geojson:Feature"
        ]

  # ^ Note: should avoid using 

  def collection_types,
    do:
      get([:instance, :supported_collection_types]) ||
        [
          "Collection",
          "OrderedCollection",
          "CollectionPage",
          "OrderedCollectionPage"
        ]

  def actors_and_collections, do: supported_actor_types() ++ collection_types()

  # Collection-type properties (orthogonal lists, overridable via `config :activity_pub, :instance, …`):

  @doc "Collection types that are singleton-per-actor — addressed by the owner actor's id (uuid). e.g. keyPackages, featured."
  def singleton_collection_types,
    do:
      get([:instance, :singleton_collection_types]) ||
        ["keyPackages", "featured", "moderators", "members", "narrower"]

  @doc "Collection types served as `OrderedCollection` rather than `Collection` (order is significant — e.g. MLS keyPackages, Mastodon featured)."
  def ordered_collection_types,
    do: get([:instance, :ordered_collection_types]) || ["keyPackages", "featured", "moderators"]

  @doc "Activity types whose `object` always goes out as a bare id, because implementations type it as a link and fail on an embedded copy: the actor of a Follow, Block, Join or Leave (eg. Lemmy's `ObjectId<ApubCommunity>`, Mastodon's URI). A Like is not in the list: its liked object goes out as a bare id only when a recipient is a Group (see `Transformer.prepare_outgoing/2`), since Lemmy's `Vote.object` is an `ObjectId<PostOrComment>`, so a vote with the whole post or comment in it matches no `AnnouncableActivities` variant and the inbox answers HTTP 400. Read at compile time, since `Transformer.prepare_outgoing/2` matches on it in a guard."
  def bare_object_activity_types,
    # Follow, Block, Join and Leave name an actor, and always keep it as a bare id
    # ["Follow", "Block", "Join", "Leave", "Like"] # the list including Like makes every Like bare, whoever it goes to
    do:
      get([:instance, :bare_object_activity_types]) ||
        ["Follow", "Block", "Join", "Leave"]

  @doc "Activity types delivered to the actors they address only, never fanned out to the sender's followers: the answer to a request, a follow, a like, an invitation, and the `Undo` of any of them. Read when an activity is published, so it can be changed at runtime."
  def addressed_only_activity_types,
    do:
      get([:instance, :addressed_only_activity_types]) ||
        ["Accept", "Reject", "Follow", "Like", "Invite"]

  @doc "Collections served whole, items inline and no `first`, because the implementations that read them do not follow pages (see `ObjectView.render(\"collection.json\", …)`). Only suitable for collections that stay small."
  def inline_collection_types,
    do: get([:instance, :inline_collection_types]) || ["moderators"]

  # whether a collection is store-backed (vs adapter/extension-provided) is *inferred* —
  # store-backed iff no adapter owns it (see `ActivityPub.Federator.Adapter.adapter_handles?/1`)

  @doc """
  For matching against the above list in guards 

  e.g.: `def handle_incoming(%{"type" => type} = data, opts) when is_in(type, :supported_actor_types)`

  or: `def handle_incoming(%{"type" => ["Object", "Video"]} = data, opts) when is_in(type, :known_object_extra_types)`

  TODO: use runtime config
  """
  defmacro is_in(types, fun_or_list) when is_list(types) do
    # handles a compile-time literal list as the first arg, e.g. is_in(["Create", "Update"], :supported_activity_types)
    in_list =
      if is_atom(fun_or_list), do: apply(ActivityPub.Config, fun_or_list, []), else: fun_or_list

    types
    |> Enum.map(fn type -> quote do: unquote(type) in unquote(in_list) end)
    |> Enum.reduce(fn check, acc -> quote do: unquote(acc) or unquote(check) end)
  end

  defmacro is_in(type, fun) when is_atom(fun) do
    list = apply(ActivityPub.Config, fun, [])
    is_in_guard(type, list)
  end

  defmacro is_in(type, list) when is_list(list) do
    is_in_guard(type, list)
  end

  # a non-literal expression as the list, e.g. a module attribute holding a list (`is_in(type, @types_to_translate)`): its value isn't visible at macro-expansion time, but a list-valued expression is valid inside the generated guard (module attributes expand to their value in guard context)
  defmacro is_in(type, list_expr) do
    is_in_guard(type, list_expr)
  end

  defp is_in_guard(type, list) do
    # handles list of types provided at runtime (only looks at the first 3, as a guard can't loop: use `type_in?/2` elsewhere)
    quote do
      unquote(type) in unquote(list) or
        (is_list(unquote(type)) and
           (hd(unquote(type)) in unquote(list) or
              (length(unquote(type)) > 1 and hd(tl(unquote(type))) in unquote(list)) or
              (length(unquote(type)) > 2 and hd(tl(tl(unquote(type)))) in unquote(list))))
    end
  end

  @doc "For matching a type or list of types against configured types (atom fun name) or an explicit list"
  def type_in?(types, fun) when is_list(types) and is_atom(fun) do
    config_list = apply(ActivityPub.Config, fun, [])
    Enum.any?(types, &(&1 in config_list))
  end

  def type_in?(types, list) when is_list(types) and is_list(list),
    do: Enum.any?(types, &(&1 in list))

  def type_in?(type, fun) when is_atom(fun),
    do: type in apply(ActivityPub.Config, fun, [])

  def type_in?(type, list) when is_list(list),
    do: type in list

  @doc """
  Checks if the given type (or any of list of types) is known, i.e. supported by the instance. Does not include collections.
  """
  def known_fetchable_type?(types) do
    config_types =
      supported_actor_types() ++ all_supported_activity_types() ++ known_object_fetchable_types()

    Enum.any?(List.wrap(types), fn type -> type_in?(type, config_types) end)
  end

  @compile_env Mix.env()
  def env, do: Application.get_env(:activity_pub, :env) || @compile_env

  def federating? do
    case (Application.get_env(:activity_pub, :instance) || %{})
         |> Map.new()
         |> Map.get(:federating, :not_set) do
      :not_set ->
        # this should be handled in test.exs or dev.exs and only here as a fallback
        (System.get_env("FEDERATE") == "yes" or
           (env() == :test and
              (Application.get_env(:tesla, :adapter) == Tesla.Mock or
                 System.get_env("TEST_INSTANCE") == "yes")))
        |> debug("auto-setting because not set")

      "true" ->
        true

      "false" ->
        false

      "manual" ->
        nil

      :manual ->
        nil

      val ->
        val
    end

    # |> debug()
  end

  def get(key), do: get(key, nil)

  def get([key], default), do: get(key, default)

  def get([parent_key | keys], default) do
    case :activity_pub
         |> Application.get_env(parent_key)
         |> get_in(keys) do
      nil -> default
      any -> any
    end
  end

  def get(key, default) do
    Application.get_env(:activity_pub, key, default)
  end

  @doc "Whether our objects may only be fetched with a valid signature, at least in part (see `signed_fetch_required/0`)."
  def reject_unsigned?, do: signed_fetch_required() != false

  @doc """
  Which fetches of our objects need a valid signature, from `:reject_unsigned`:

  - `false`: none.
  - `true`: all of them, except an actor's own document when the adapter would serve that actor to anyone (see `ActivityPub.Federator.Adapter.federate_actor?/3`). Answered as `:except_public_actors`. Servers that don't sign their fetches (eg. Lemmy before 1.0) can then still find our public actors and read the keys that verify what we send them.
  - `:all`: all of them, actors too. Also what the adapter's `require_signed_fetch?/0` asks for.
  """
  def signed_fetch_required do
    if ActivityPub.Federator.Adapter.require_signed_fetch?() do
      :all
    else
      case get(:reject_unsigned, false) do
        value when value in [:all, "all"] -> :all
        value when value in [true, "true"] -> :except_public_actors
        _ -> false
      end
    end
  end

  def get!(key) do
    value = get(key, nil)

    if value == nil do
      raise(Error, message: "Missing configuration value: #{inspect(key)}")
    else
      value
    end
  end

  def put([key], value), do: put(key, value)

  def put([parent_key | keys], value) do
    parent =
      Application.get_env(:activity_pub, parent_key, [])
      |> put_in(keys, value)

    Application.put_env(:activity_pub, parent_key, parent)
  end

  def put(key, value) do
    Application.put_env(:activity_pub, key, value)
  end

  def delete([key]), do: delete(key)

  def delete([parent_key | keys]) do
    {_, parent} =
      Application.get_env(:activity_pub, parent_key)
      |> get_and_update_in(keys, fn _ -> :pop end)

    Application.put_env(:activity_pub, parent_key, parent)
  end

  def delete(key) do
    Application.delete_env(:activity_pub, key)
  end
end
