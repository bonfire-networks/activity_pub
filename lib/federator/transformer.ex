defmodule ActivityPub.Federator.Transformer do
  @moduledoc """
  This module normalises outgoing data to conform with AS2/AP specs
  and handles incoming objects and activities
  """
  import Untangle
  use Arrows

  import ActivityPub.Config

  alias ActivityPub.Config
  alias ActivityPub.Actor
  alias ActivityPub.Federator.Adapter
  alias ActivityPub.Federator.Fetcher
  alias ActivityPub.Object
  alias ActivityPub.Utils
  # alias ActivityPub.Safety.Containment

  @doc """
  Translates an Entity to an AP compatible format
  """
  def prepare_outgoing(object, opts \\ [])

  def prepare_outgoing(%{"type" => "Create", "object" => %{"type" => "Group"}} = data, opts) do
    data =
      data
      |> maybe_add_json_ld_header(:actor, opts)

    # |> Map.delete("bto")
    # |> Map.delete("bcc")

    {:ok, data}
  end

  def prepare_outgoing(%{"type" => "Create", "object" => object} = data, opts) do
    data =
      data
      |> Map.put("object", prepare_outgoing_object(object))
      |> maybe_add_json_ld_header(maybe_type(object) || :object, opts)

    # |> Map.delete("bto")
    # |> Map.delete("bcc")

    {:ok, data}
  end

  # The `object` of a Follow, Block, Join or Leave must stay a bare id (see `Config.bare_object_activity_types/0`). Without this, `prepare_outgoing_object/1` normalises the id back into the full cached actor JSON.
  def prepare_outgoing(%{"type" => type, "object" => object} = data, opts)
      when is_in(type, :bare_object_activity_types) and is_binary(object) do
    {:ok, maybe_add_json_ld_header(data, type, opts)}
  end

  # An `Accept`, `TentativeAccept` or `Reject` of an `Event` (an answer about attending it) keeps the event a bare id. Embedded, the event's `attributedTo` is its organiser rather than the sender, so a receiver that checks it against the signature (Friendica) distrusts the delivery and fetches the activity again, which it may not be allowed to. The answer to any other object (an `Invite`, a `Follow`, a `Join`) is embedded as before. One cached lookup of the object, which embedding it would make anyway
  def prepare_outgoing(%{"type" => type, "object" => object} = data, opts)
      when type in ["Accept", "TentativeAccept", "Reject"] and is_binary(object) do
    case Object.get_cached(ap_id: object) do
      {:ok, %{data: %{"type" => "Event"}}} -> {:ok, maybe_add_json_ld_header(data, :object, opts)}
      _ -> {:ok, prepare_outgoing_with_object(data, opts)}
    end
  end

  # A `Remove` naming where it removes from as its `origin` (a group's removal of a member) keeps its `object`, the id of the `Join` that made the member, a bare id: the receiver looks it up by that URL, and embedding the stored Join would hand it a copy in the state we hold it
  def prepare_outgoing(%{"type" => "Remove", "origin" => _, "object" => object} = data, opts)
      when is_binary(object) do
    {:ok, maybe_add_json_ld_header(data, "Remove", opts)}
  end

  # A Like that goes to a group keeps the liked object a bare id: Lemmy reads it as `Vote.object`, an `ObjectId`, and refuses the whole activity (HTTP 400) when it is a map. Any other Like gets the liked object embedded, like the rest.
  # Which recipients are groups comes from the actor cache, which `ActivityPub.Federator.APPublisher` fills for the same ids right after: one cache lookup per addressed id, no query of its own.
  def prepare_outgoing(%{"type" => "Like", "object" => object} = data, opts)
      when is_binary(object) do
    if addressed_to_group?(data),
      do: {:ok, maybe_add_json_ld_header(data, "Like", opts)},
      else: {:ok, prepare_outgoing_with_object(data, opts)}
  end

  # A group relaying an activity whose `object` stays a bare id (`Announce{Like}`, as a Like goes to the group) keeps the inner `object` a bare id too, since the receiver reads the inner activity by the same rules (Lemmy parses it as a `Vote`).
  def prepare_outgoing(
        %{
          "type" => "Announce",
          "object" => %{"type" => inner_type, "object" => inner_object}
        } = data,
        opts
      )
      when (inner_type == "Like" or is_in(inner_type, :bare_object_activity_types)) and
             is_binary(inner_object) do
    {:ok, maybe_add_json_ld_header(data, :object, opts)}
  end

  # FEP-1b12 group relay: `Announce{Create{…}}`, where the announced activity must carry its object INLINE. We STORE the inner activity with its object as a bare id, since `Object.insert/4` splits the two, so without this the wire form is `Announce{Create{<id>}}` and a receiver that reads the relayed copy rather than re-fetching gets nothing. Embedding on the way out is how a plain `Create` already behaves.
  # Restricted to `Announce` on purpose: the same recursion over `Undo{Like}` or `Accept{Follow}` would start embedding objects that those verbs have always sent as ids.
  def prepare_outgoing(
        %{
          "type" => "Announce",
          "object" => %{"type" => inner_type, "object" => inner_object} = inner
        } =
          data,
        opts
      )
      when is_in(inner_type, :all_supported_activity_types) do
    {:ok,
     data
     |> Map.put("object", Map.put(inner, "object", prepare_outgoing_object(inner_object)))
     |> maybe_add_json_ld_header(:object, opts)}
  end

  def prepare_outgoing(%{"object" => _object} = data, opts) do
    {:ok, prepare_outgoing_with_object(data, opts)}
  end

  # hack for mastodon accept and reject type activity formats
  def prepare_outgoing(%{"type" => type} = data, opts) do
    data =
      data
      |> maybe_add_json_ld_header(type || :object, opts)

    # |> Map.delete("bto")
    # |> Map.delete("bcc")

    {:ok, data}
  end

  def prepare_outgoing(%Object{object: %Object{} = object} = activity, opts) do
    activity.data
    |> Map.put("object", prepare_outgoing_object(object))
    |> prepare_outgoing(opts)
  end

  def prepare_outgoing(%Object{} = activity, opts) do
    prepare_outgoing(activity.data, opts)
  end

  @doc """
  The FEP-1b12 serialisation of a group's `Announce`, or nil when there is none to build.

  A group relay has to go out as BOTH shapes: Lemmy accepts only `Announce{Activity}` (its `Page` variant is marked send-only and errors on receipt), while Akkoma, Misskey, Sharkey, Iceshrimp and GoToSocial all drop `Announce{Create}` and take only the object form. Mastodon copes either way by re-fetching. That is what Lemmy and NodeBB independently settled on, per the SWICG Forums task force.

  We STORE the object form, which is what every existing query expects: `Queries.by_object_id/2` matches `coalesce(data->'object'->>'id', data->>'object')`, so storing the wrapped shape instead would hide the announce from `get_existing_announce/2`, and `unannounce/2` needs that to build an `Undo`. The wrapped form is therefore derived here, once per publish rather than per recipient.

  Only for `Create`: there is no object form of an `Announce{Like}` or `Announce{Delete}`, since announcing the liked object instead would say something else, so those have one shape and need no pair.
  """
  def wrapped_relay_data(%{data: %{"type" => "Group"}}, %{"type" => "Announce"} = data),
    do: wrapped_relay_data(data)

  def wrapped_relay_data(%{"type" => "Group"}, %{"type" => "Announce"} = data),
    do: wrapped_relay_data(data)

  def wrapped_relay_data(_actor, _data), do: nil

  @doc """
  Same as `wrapped_relay_data/1`, without the "is this a group relaying" test.

  For SERVING: a request for the wrapped id has already said which shape it wants, so the only question left is whether one can be built.
  """
  def wrapped_relay_data(%{"type" => "Announce", "id" => canonical} = data)
      when is_binary(canonical) do
    with object_id when is_binary(object_id) <- Object.get_ap_id(data["object"]),
         %Object{data: %{"type" => "Create"} = create} = stored <-
           Object.get_activity_for_object_ap_id(object_id),
         wrapped_id when is_binary(wrapped_id) <- Object.activity_object_url(canonical) do
      # back through `prepare_outgoing/2` so the inner activity gets its object embedded by the clause above, rather than reimplementing that here
      case prepare_outgoing(Map.merge(data, %{"id" => wrapped_id, "object" => create})) do
        {:ok, prepared} -> with_received_create(prepared, stored)
        _ -> nil
      end
    else
      _ -> nil
    end
  end

  def wrapped_relay_data(_), do: nil

  @doc """
  What an `Announce` announces, as it reached us, when we hold it with its original (`data_received`, kept when its proof or LD signature held): an activity (a group relaying it) or an object (a boost of a post). `nil` for anything else. Looked up once, for `with_original_object/2` to apply for each inbox.
  """
  # TODO: for a document an MRF policy rewrote, optionally relay only its id rather than embedding the original (see the TODO at `Object.keep_received/2`)
  def original_object(%{"type" => "Announce", "object" => inner}) do
    # only one that can be verified alone: an object kept as its activity's proof covered it has none of its own
    with id when is_binary(id) <- Object.get_ap_id(inner),
         {:ok, %Object{data_received: %{"id" => ^id}} = row} <- Object.get_cached(ap_id: id),
         %{} = received <- Object.received_document(row),
         true <- Object.signed?(received) do
      received
    else
      _ -> nil
    end
  end

  def original_object(_data), do: nil

  @doc """
  The original of what an `Announce` announces (see `original_object/1`) in place of the copy built from what we stored, so the author's proof or signature still verifies for whoever gets it: the same whether the `Announce` is delivered or served at its own URL. After the privacy step, which would otherwise edit it (`cc`, URLs), and before signing, so ours covers it. Not even `bto`/`bcc` are taken out: that is the emitting instance's job, and would break the author's proof.
  """
  def with_original_object(data), do: with_original_object(data, original_object(data))

  def with_original_object(
        %{"type" => "Announce", "object" => inner} = data,
        %{"id" => id} = original
      )
      when is_binary(id) do
    if Object.get_ap_id(inner) == id,
      do: Map.put(data, "object", original),
      else: data
  end

  def with_original_object(data, _original), do: data

  @doc """
  A `Create` or `Update` of a local object, served, carrying the object as it is stored with our proof (`data_received`, see `IntegrityProofs.Outgoing.sign_stored/1`) in place of the copy built from `data`, so that what is fetched verifies. A local object stored without one (its actor had no key yet, or it was stored before this) is left as built.

  Only for serving. Not for delivering, which edits each inbox's copy (file URLs, hidden recipients) after this and so must sign that copy itself: `with_original_object/1,2` runs there.
  """
  def with_stored_signed_object(%{"type" => type, "object" => inner} = data)
      when type in ["Create", "Update"] do
    with id when is_binary(id) <- Object.get_ap_id(inner),
         {:ok, %Object{local: true, data_received: %{"id" => ^id} = original}} <-
           Object.get_cached(ap_id: id) do
      Map.put(data, "object", original)
    else
      _ -> data
    end
  end

  def with_stored_signed_object(data), do: data

  # somebody else's `Create` as it reached us, when we hold it with its original (kept when its proof or LD signature held), in place of the one rebuilt from our copy, so their proof still verifies for whoever receives the group's Announce
  defp with_received_create(
         prepared,
         %Object{data: %{"id" => id}, data_received: %{"id" => id}} = stored
       ) do
    case Object.received_document(stored) do
      %{} = received ->
        Map.put(prepared, "object", received)

        # TODO: `stored` is matched above with a `data_received` map, and `Object.received_document/1` returns a map for any such row, so it never returns nil here
        # nil -> prepared
    end
  end

  defp with_received_create(prepared, _stored), do: prepared

  # the activity with its `object` normalised (an id becomes the stored object), and the JSON-LD header of the object's type
  defp prepare_outgoing_with_object(%{"object" => object} = data, opts) do
    data
    |> Map.put("object", prepare_outgoing_object(object))
    |> maybe_add_json_ld_header(maybe_type(object) || :object, opts)

    # |> Map.delete("bto")
    # |> Map.delete("bcc")
  end

  # whether any addressed id (`to`, `cc` or `audience`, other than Public) is a Group actor
  defp addressed_to_group?(data) do
    [data["to"], data["cc"], data["audience"]]
    |> List.flatten()
    |> Enum.map(&Object.get_ap_id/1)
    |> Enum.reject(&(is_nil(&1) or Utils.has_as_public?(&1)))
    |> Enum.uniq()
    |> Enum.any?(fn ap_id ->
      match?({:ok, %{data: %{"type" => "Group"}}}, Actor.get_cached(ap_id: ap_id))
    end)
  end

  defp maybe_type(%{"type" => type}) when is_binary(type) do
    type
  end

  defp maybe_type(_), do: nil

  defp maybe_add_json_ld_header(data, type, opts) do
    if opts[:skip_json_context_header] do
      data
    else
      data
      |> Map.merge(Utils.make_json_ld_header(type))
    end
  end

  defp prepare_outgoing_object(nil), do: nil

  defp prepare_outgoing_object(%Object{} = object) do
    object
    |> set_replies()
    # `Answer` is the internal marker for a poll vote (set by `fix_type/2` on incoming); on the wire
    # a vote is a plain `Note` (Mastodon has no `Answer` type), so rewrite it back on the way out.
    |> rewrite_answer_to_note()
    # someone else's object goes out with the nested objects its author embedded, which ingest stored on their own
    |> ActivityPub.Federator.NestedObjects.reembed(object)

    # |> Map.get(:data) # done by set_replies/2
    # |> Map.delete("bto")
    # |> Map.delete("bcc")

    # |> debug
  end

  defp prepare_outgoing_object(object) do
    case Object.normalize(object, false) do
      %Object{} = object ->
        prepare_outgoing_object(object)

      %{ap_id: ap_id} = _object ->
        ap_id

      nil ->
        debug(object, "Normalization returned nil, just return the non-normalised object")

      other ->
        if is_list(object) do
          # support for list of objects (eg. in flags)
          # TODO: should each object in the list be normalised?
          object
        else
          warn(other, "Unexpected normalised object")
          debug(object, "Just return the non-normalised object")
        end
    end
  end

  #  TODO: can we do this only for outgoing objects that are being sent to Mastodon instances?
  defp rewrite_answer_to_note(%{"type" => "Answer"} = data), do: Map.put(data, "type", "Note")
  defp rewrite_answer_to_note(data), do: data

  # Helper function to invalidate cache of the object being replied to
  def maybe_invalidate_reply_to_cache(%{"inReplyTo" => in_reply_to})
      when is_binary(in_reply_to) do
    case Object.get_cached(ap_id: in_reply_to) do
      {:ok, %{data: data} = reply_to_object} ->
        # Invalidate the old cache first?
        Object.invalidate_cache(reply_to_object)

        # Regenerate the object with updated replies collection
        updated_data = prepare_outgoing_object(reply_to_object)

        if data != updated_data do
          debug(in_reply_to, "Replied-to object has changed, updating cache")

          case Object.do_update_existing(reply_to_object, %{data: updated_data}) do
            {:ok, updated_object} ->
              debug(
                updated_object,
                "Successfully updated replied-to object with new replies collection"
              )

            error ->
              error(error, "Failed to update replied-to object with new replies collection")
          end
        else
          debug(updated_data, "Replied-to object unchanged")
        end

      _ ->
        debug(in_reply_to, "Could not find replied-to object in cache")
    end
  end

  def maybe_invalidate_reply_to_cache(_), do: :ok

  def preserve_privacy_of_outgoing(other, target_instance_host \\ nil, target_actor_ids \\ [])

  def preserve_privacy_of_outgoing(%{"object" => object} = data, host, target_actor_ids)
      when is_binary(host) or (is_list(target_actor_ids) and target_actor_ids != []) do
    data
    |> Map.put("object", preserve_privacy_of_outgoing(object, host, target_actor_ids))
    |> disclose_relevant_private_recipients(host, target_actor_ids)
    |> Adapter.transform_outgoing(host, target_actor_ids)
  end

  def preserve_privacy_of_outgoing(%{} = data, host, target_actor_ids)
      when is_binary(host) or (is_list(target_actor_ids) and target_actor_ids != []) do
    data
    |> disclose_relevant_private_recipients(host, target_actor_ids)
    |> Adapter.transform_outgoing(host, target_actor_ids)
  end

  def preserve_privacy_of_outgoing(%{"object" => object} = data, host, target_actor_ids) do
    data
    |> Map.put("object", preserve_privacy_of_outgoing(object, host, target_actor_ids))
    |> Map.drop(["bto", "bcc"])
    |> Adapter.transform_outgoing(host, target_actor_ids)
  end

  def preserve_privacy_of_outgoing(%{} = data, host, target_actor_ids) do
    data
    |> Map.drop(["bto", "bcc"])
    |> Adapter.transform_outgoing(host, target_actor_ids)
  end

  def preserve_privacy_of_outgoing(other, _, _), do: other

  # Discloses the `bto`/`bcc` recipients that belong to THIS target instance by folding them into `cc`, then removes `bto`/`bcc` entirely.
  #
  # Two reasons to surface them in `cc`: consumers such as Mastodon compute a status's audience from `to`/`cc` only (see `ActivityPub::Parser::StatusParser`), so a recipient addressed solely via `bcc` is invisible to them; and AP spec 6.11 requires the sender to remove `bto`/`bcc` before delivery while still using them to determine recipients.
  #
  # What gets disclosed is the already-per-instance-filtered list, so each instance learns only about its own recipients and a private audience (e.g. the members of a circle) is never disclosed across instances. This is why only the clauses that KNOW the target instance call it: the ones that do not, such as serving an object over HTTP via `ActivityPub.Web.ObjectView`, must merely strip `bto`/`bcc`, since disclosing to an unknown audience would publish the private recipient list to anyone who fetches the object.
  defp disclose_relevant_private_recipients(data, host, target_actor_ids) do
    private =
      (List.wrap(Map.get(data, "bto")) ++ List.wrap(Map.get(data, "bcc")))
      |> filter_recipients_visibility_by_instance(host, target_actor_ids)
      |> Enum.uniq()

    data
    |> Map.drop(["bto", "bcc"])
    |> merge_into_cc(private)
  end

  defp merge_into_cc(data, []), do: data

  defp merge_into_cc(data, private) do
    # a public activity already has its audience in `to`/`cc`; only private ones need this
    if Utils.public?(data) do
      data
    else
      Map.update(data, "cc", private, &Enum.uniq(List.wrap(&1) ++ private))
    end
  end

  defp filter_recipients_visibility_by_instance(bto, host, target_actor_ids) when is_list(bto) do
    Enum.filter(bto, &recipient_is_from_instance?(&1, host, target_actor_ids))
  end

  defp filter_recipients_visibility_by_instance(bto, host, target_actor_ids) do
    if recipient_is_from_instance?(bto, host, target_actor_ids), do: bto, else: []
  end

  defp recipient_is_from_instance?(bto, host, target_actor_ids) when is_binary(bto) do
    bto in (target_actor_ids || []) or ActivityPub.Utils.authority(bto) == host
  end

  defp recipient_is_from_instance?(%{"id" => bto}, host, target_actor_ids) when is_binary(bto) do
    recipient_is_from_instance?(bto, host, target_actor_ids)
  end

  defp recipient_is_from_instance?(%{data: %{"id" => bto}}, host, target_actor_ids)
       when is_binary(bto) do
    recipient_is_from_instance?(bto, host, target_actor_ids)
  end

  defp recipient_is_from_instance?(_, _, _) do
    false
  end

  # an actor its origin suspended is gone from there too, but kept here (hidden), which `handle_remote_delete/4` tells apart
  defp check_remote_object_deleted(data, true = _already_fetched) do
    if Object.is_deleted?(data) or Object.is_suspended?(data) do
      {:ok, data}
    else
      {:error, :not_deleted}
    end
  end

  defp check_remote_object_deleted(object, _) do
    ap_id = Object.get_ap_id(object)
    debug(ap_id, "Checking delete permission for")

    case Fetcher.fetch_remote_object_from_id(ap_id, return_tombstones: true)
         |> debug("remote fetched") do
      {:error, :not_found} ->
        # ok it seems gone from there
        {:ok, nil}

      {:ok, %{} = data} ->
        check_remote_object_deleted(data, true)

      # the origin could not say (no answer, a 5xx, a refusal): neither "gone" nor "still served", so it is returned as the fetch gave it, for the job to be retried
      {:error, _} = error ->
        warn(ap_id, "could not ask the origin to verify the deletion")
        error

      other ->
        error(other, "Could not verify the deletion: unexpected answer from the origin")
    end
  end

  # incoming activities

  @doc """
  Modifies an incoming AP object (in mastodon or other apps' flexible formats) to our internal simplified AP format.
  """
  def fix_object(object, options \\ [])

  def fix_object(%{} = object, options) do
    object
    |> fix_actor(options)
    |> fix_type(options)
    |> fix_url()
    |> fix_mfm_content()
    |> fix_attachments()
    |> fix_context(options)
    |> fix_in_reply_to(options)
    |> fix_replies(options)
    |> fix_quote(options)
    |> fix_emoji()
    |> fix_tag()
    |> fix_language_maps()
    |> fix_addressing()
    |> fix_summary()
    |> add_emoji_tags()
    |> maybe_drop_edit_history()
    |> drop_stale_signatures(object)

    # |> fetch_and_create_nested_ap_objects(options)
    |> debug("fixed object")
  end

  def fix_object(object, _options), do: object

  # The edit history Pleroma and Akkoma federate inside an edited object (its earlier versions): nothing here reads it, and its origin still has it, so it is not kept unless `keep_received_edit_history: true`. Before `drop_stale_signatures/2`, which then takes out a proof this has made stale
  defp maybe_drop_edit_history(object) do
    if Config.get(:keep_received_edit_history, false) == true,
      do: object,
      else: Map.delete(object, "formerRepresentations")
  end

  @doc """
  `fixed`, a copy we changed of `original`, without the `proof` and `signature` of `original` when the change touched anything they cover.

  A proof or LD signature covers the exact bytes its signer produced, so on a copy we normalised it would no longer verify, and a broken one is refused where an absent one is accepted. A document left alone keeps them. Verification has already run on the document as received.
  """
  def drop_stale_signatures(fixed, original) do
    keys = ["proof", "signature"]

    if Map.drop(fixed, keys) == Map.drop(original, keys),
      do: fixed,
      else: Map.drop(fixed, keys)
  end

  def fix_other_object(object, _options) do
    # an activity that is its own content (an `Arrive` with a `location`) has the objects nested in its fields stored on their own, like the object of a `Create`; a signature over the document with them embedded no longer covers it
    ingest_nested_objects(object, object)
    |> drop_stale_signatures(object)
  end

  def fix_summary(%{"summary" => nil} = object) do
    Map.put(object, "summary", "")
  end

  def fix_summary(%{"summary" => _} = object) do
    # summary is present, nothing to do
    object
  end

  def fix_summary(object), do: Map.put(object, "summary", "")

  def fix_addressing(object) do
    # {:ok, %User{follower_address: follower_collection}} =
    #   object
    #   |> Object.actor_id_from_data()
    #   |> Actor.get_cached(ap_id: ...)

    object
    |> Object.normalise_tos()

    # TODO?
    # |> fix_explicit_addressing(follower_collection)
    # |> CommonFixes.fix_implicit_addressing(follower_collection)
  end

  # if directMessage flag is set to true, leave the addressing alone
  # def fix_explicit_addressing(%{"directMessage" => true} = object, _follower_collection),
  #   do: object

  # def fix_explicit_addressing(%{"to" => to, "cc" => cc} = object, follower_collection) do
  #   explicit_mentions =
  #     determine_explicit_mentions(object) ++
  #       [ActivityPub.Config.public_uri(), follower_collection]

  #   explicit_to = Enum.filter(to, fn x -> x in explicit_mentions end)
  #   explicit_cc = Enum.filter(to, fn x -> x not in explicit_mentions end)

  #   final_cc =
  #     (cc ++ explicit_cc)
  #     |> Enum.filter(& &1)
  #     |> Enum.reject(fn x -> String.ends_with?(x, "/followers") and x != follower_collection end)
  #     |> Enum.uniq()

  #   object
  #   |> Map.put("to", explicit_to)
  #   |> Map.put("cc", final_cc)
  # end

  # @spec determine_explicit_mentions(map()) :: [any]
  # def determine_explicit_mentions(%{"tag" => tag}) when is_list(tag) do
  #   Enum.flat_map(tag, fn
  #     %{"type" => "Mention", "href" => href} -> [href]
  #     _ -> []
  #   end)
  # end

  # def determine_explicit_mentions(%{"tag" => tag} = object) when is_map(tag) do
  #   object
  #   |> Map.put("tag", [tag])
  #   |> determine_explicit_mentions()
  # end

  # def determine_explicit_mentions(_), do: []

  @doc """
  Fills in Mobilizon's `mz:openness` from AS2's `manuallyApprovesFollowers` when an actor states only the latter, so consumers read ONE field without losing detail.

  Both answer "may anyone in, or does someone approve?", in different vocabularies and about different acts: AS2 says it of FOLLOWING, Mobilizon of JOINING, a distinction only groups with real membership can draw. `openness` is the richer of the two (`open` / `moderated` / `invite_only`, where a boolean can only say "approval or not"), so the boolean fills it in rather than flattening it, as an invite-only group must not arrive looking like a request-to-join one. An actor that states `openness` keeps it untouched.
  """
  def fix_openness(%{"openness" => openness} = data) when is_binary(openness), do: data

  def fix_openness(%{"manuallyApprovesFollowers" => true} = data),
    do: Map.put(data, "openness", "moderated")

  def fix_openness(%{"manuallyApprovesFollowers" => false} = data),
    do: Map.put(data, "openness", "open")

  # Smithereen's `litepub:capabilities.acceptsJoins` (which we send too) says people JOIN it, the least specific of the three, so it fills `openness` in only when neither of the above did: joinable, with nothing saying approval is needed. `false` says it is follow-only, which no `openness` value means, so it sets none
  def fix_openness(%{"capabilities" => %{"acceptsJoins" => true}} = data),
    do: Map.put(data, "openness", "open")

  def fix_openness(data), do: data

  @doc """
  Sets `actor` to the one author of the object we can vouch for, and keeps `attributedTo` as it was sent (copying `actor` into it when it is missing).

  The vouched author is `opts[:signed_by]` when the object names them (as `actor` or in `attributedTo`), else the first it names on the host of its `id`, and is moved to the front of an `attributedTo` list. With none, `actor` is the sent `actor` or first entry, for origin containment to refuse as it would.

  Only `actor` is checked: the other `attributedTo` entries may name anyone, from any server, so must not be shown as authors on their word alone.
  """
  def fix_actor(data, opts \\ []) do
    actor =
      vouched_actor_id(data, opts[:signed_by]) ||
        data
        |> Map.put_new("actor", data["attributedTo"])
        |> Object.actor_id_from_data()

    data
    |> Map.put("actor", actor)
    |> Map.put("attributedTo", put_actor_first(data["attributedTo"], actor))
  end

  defp vouched_actor_id(data, signer) do
    named =
      (List.wrap(data["actor"]) ++ List.wrap(data["attributedTo"]))
      |> Enum.map(&Object.get_ap_id/1)
      |> Enum.reject(&is_nil/1)

    if signer in named,
      do: signer,
      else: Enum.find(named, &same_authority?(&1, data["id"]))
  end

  defp same_authority?(actor_id, object_id) when is_binary(object_id),
    do: Utils.authority(URI.parse(actor_id)) == Utils.authority(URI.parse(object_id))

  defp same_authority?(_, _), do: false

  defp put_actor_first(nil, actor), do: actor

  defp put_actor_first(entries, actor) when is_list(entries) do
    {actors, others} = Enum.split_with(entries, &(Object.get_ap_id(&1) == actor))
    actors ++ others
  end

  defp put_actor_first(attributed_to, _actor), do: attributed_to

  def fix_in_reply_to(object, options \\ [])

  def fix_in_reply_to(%{"inReplyTo" => in_reply_to} = object, options)
      when not is_nil(in_reply_to) do
    with in_reply_to_id when is_binary(in_reply_to_id) <- Utils.single_ap_id(in_reply_to),
         # TODO: a parent we don't hold is fetched for every reply, recursively up the thread; the reply could instead be threaded under a placeholder for its parent (the adapter's `get_or_create_placeholder`), and the parent fetched when someone opens the thread
         _ <-
           Fetcher.maybe_fetch(
             in_reply_to_id,
             options |> Keyword.put(:triggered_by, "fix_in_reply_to")
           )
           |> info("fetched reply_to?") do
      object
      |> Map.put("inReplyTo", in_reply_to_id)
      # |> Map.put("context", replied_object.data["context"] || object["conversation"]) # TODO as an update when we get the async inReplyTo?
      |> Map.drop(["conversation", "inReplyToAtomUri"])
    else
      e ->
        warn(e, "Couldn't find reply_to @ #{inspect(in_reply_to)}")
        object
    end
  end

  def fix_in_reply_to(object, _options), do: object

  @fep_044f_quote_rel "https://w3id.org/fep/044f#quote"
  @misskey_quote_rel "https://misskey-hub.net/ns#_misskey_quote"

  # The field a quote came in is dropped, so the `rel` of its tag says which kind it was: FEP-044f's for `quote` (whose sender knows about quote authorizations), Misskey's for all the older conventions
  def fix_quote(object, options \\ [])

  def fix_quote(%{"quote" => quote_url} = object, options) when is_binary(quote_url) do
    object
    |> Map.delete("quote")
    |> add_quote_tag(quote_url, Keyword.put(options, :quote_rel, @fep_044f_quote_rel))
  end

  def fix_quote(%{"quoteUrl" => quote_url} = object, options) when is_binary(quote_url) do
    object
    |> Map.delete("quoteUrl")
    |> add_quote_tag(quote_url, options)
  end

  def fix_quote(%{"quoteUri" => quote_url} = object, options) when is_binary(quote_url) do
    object
    |> Map.delete("quoteUri")
    |> add_quote_tag(quote_url, options)
  end

  def fix_quote(%{"quoteURL" => quote_url} = object, options) when is_binary(quote_url) do
    object
    |> Map.delete("quoteURL")
    |> add_quote_tag(quote_url, options)
  end

  def fix_quote(%{"_misskey_quote" => quote_url} = object, options) when is_binary(quote_url) do
    object
    |> Map.delete("_misskey_quote")
    |> add_quote_tag(quote_url, options)
  end

  # A FEP-e232 `tag` Link to an AP object with no quote `rel` only links to it, so it is left as it is, for the adapter to treat as it does a link in the text. (Bridgy Fed sends one too, next to a `quoteUrl`, which the clauses above match.)
  # def fix_quote(%{"tag" => tags} = object, options) when is_list(tags) do
  #   case Enum.find(tags, &bare_ld_json_quote_link?/1) do
  #     %{"href" => quote_url} when is_binary(quote_url) ->
  #       add_quote_tag(object, quote_url, options)
  #
  #     _ ->
  #       object
  #   end
  # end

  def fix_quote(object, _options), do: object

  # rels used by the various quote conventions (FEP-044f, Misskey, Fedibird, Mastodon)
  @quote_link_rels [
    @fep_044f_quote_rel,
    @misskey_quote_rel,
    "quote",
    "http://fedibird.com/ns#quoteUri"
  ]

  defp ld_json_media_type?(media_type) when is_binary(media_type),
    do: String.contains?(media_type, "ld+json")

  defp ld_json_media_type?(_), do: false

  # a `Link` that points to an AS2/ld+json object (i.e. a quote reference) but carries no
  # recognised quote `rel` — e.g. Bridgy Fed's bare quote Link
  # defp bare_ld_json_quote_link?(%{"type" => "Link", "href" => href} = tag) when is_binary(href),
  #   do: ld_json_media_type?(tag["mediaType"]) and tag["rel"] not in @quote_link_rels
  #
  # defp bare_ld_json_quote_link?(_), do: false

  # any `Link` (rel-tagged or bare ld+json) pointing at the same quoted object
  defp quote_link_to?(%{"type" => "Link", "href" => href} = tag, quote_url)
       when href == quote_url,
       do: tag["rel"] in @quote_link_rels or ld_json_media_type?(tag["mediaType"])

  defp quote_link_to?(_, _), do: false

  defp add_quote_tag(object, quote_url, options) when is_binary(quote_url) do
    # an object fixed twice has only its older fields left the second time, so a tag that says FEP-044f stays one
    fep_044f? =
      options[:quote_rel] == @fep_044f_quote_rel or
        Enum.any?(
          List.wrap(object["tag"]),
          &(quote_link_to?(&1, quote_url) and &1["rel"] == @fep_044f_quote_rel)
        )

    quote_tag = %{
      "type" => "Link",
      "mediaType" => "application/ld+json; profile=\"https://www.w3.org/ns/activitystreams\"",
      "rel" => if(fep_044f?, do: @fep_044f_quote_rel, else: @misskey_quote_rel),
      "href" => quote_url
    }

    object
    |> Map.update("tag", [quote_tag], fn existing_tags ->
      # Drop any pre-existing quote Link to the same target — whether rel-tagged (avoid duplicate
      # conventions) or a bare ld+json Link (e.g. Bridgy Fed's, which would otherwise be rendered
      # as a broken duplicate link-preview) — then append the single canonical quote tag.
      List.wrap(existing_tags)
      |> Enum.reject(&quote_link_to?(&1, quote_url))
      |> Kernel.++([quote_tag])
      |> debug("normalised tags with quote")
    end)
  end

  defp add_quote_tag(object, quote_url, _options) do
    err(quote_url, "Couldn't recognise quote URL")
    object
  end

  def fix_context(object, options) do
    context = object["context"] || object["conversation"] || object["inReplyTo"]

    case Utils.single_ap_id(context) do
      context = "tag:" <> _ ->
        # TODO: how to handle Mastodon's thread IDs?
        object
        |> Map.put("context", context)

      "http" <> _ = context ->
        # a thread's posts all carry its context, the opener included, so fetching the opener a context leads to (`fetch_context_opener`) comes back here with the same one: skipped while it is being fetched further up
        if Process.get({:fetching_context, context}) do
          debug(context, "context already being fetched")
        else
          Process.put({:fetching_context, context}, true)

          try do
            # FIXME: should this really fetch async?
            Fetcher.maybe_fetch(
              context,
              Keyword.merge(options, triggered_by: "fix_context", fetch_context_opener: context)
            )
            |> debug("fetched context?")
          after
            Process.delete({:fetching_context, context})
          end
        end

        object
        |> Map.put("context", context)

      context when is_binary(context) ->
        # hope for the best?
        object
        |> Map.put("context", context)

      _ ->
        warn(context, "Couldn't find context, use self")

        object
        |> Map.put("context", object["id"])
    end
    |> Map.drop(["conversation"])
  end

  def fix_attachments(%{"attachment" => attachments} = object) when is_list(attachments) do
    attachments
    |> debug()
    |> Enum.map(fn data ->
      # AS2 allows an attachment to be only its address
      data = if is_binary(data), do: %{"url" => data}, else: data

      first_url = data["url"] |> List.wrap() |> List.first()

      url =
        if(is_map(first_url), do: first_url)
        |> debug()

      media_type =
        cond do
          is_map(url) and is_bitstring(url["mediaType"]) and
              MIME.extensions(url["mediaType"]) != [] ->
            url["mediaType"]

          is_bitstring(data["mediaType"]) and MIME.extensions(data["mediaType"]) != [] ->
            data["mediaType"]

          is_bitstring(data["mimeType"]) and MIME.extensions(data["mimeType"]) != [] ->
            data["mimeType"]

          true ->
            nil
        end

      href =
        cond do
          is_map(url) && is_binary(url["href"]) -> url["href"]
          is_binary(first_url) -> first_url
          is_binary(data["href"]) -> data["href"]
          # an attached object (eg. an article) may say only what it is, by its id
          is_binary(data["id"]) -> data["id"]
          true -> nil
        end
        |> debug()

      if href do
        attachment_url =
          %{
            "href" => href,
            "type" => Map.get(url || %{}, "type", "Link")
          }
          |> Utils.put_if_present("mediaType", media_type)
          |> Utils.put_if_present("width", (url || %{})["width"] || data["width"])
          |> Utils.put_if_present("height", (url || %{})["height"] || data["height"])

        # normalising `url` (and `type`/`mediaType`) is all this does; everything else the sender
        # included is kept, rather than dropped for not being on a list we thought of — a link
        # preview's `summary` and `image` would otherwise have to be re-fetched from the origin
        data
        |> Map.drop(["href", "mimeType"])
        |> Map.merge(%{
          "url" => [attachment_url],
          "type" => data["type"] || "Document"
        })
        |> Utils.put_if_present("mediaType", media_type)
      else
        nil
      end
    end)
    |> Enum.filter(& &1)
    |> debug()
    |> Map.put(object, "attachment", ...)
  end

  def fix_attachments(%{"attachment" => attachment} = object)
      when is_map(attachment) or is_binary(attachment) do
    object
    |> Map.put("attachment", [attachment])
    |> fix_attachments()
  end

  def fix_attachments(object), do: object

  def fix_url(%{"url" => url} = object) when is_map(url) do
    if object == %{"url" => url}, do: Map.put(object, "url", url["href"]), else: object
  end

  def fix_url(%{"url" => [url]} = object) do
    # unwrap a single-element url list (keeping the REST of the object!)
    fix_url(Map.put(object, "url", url))
  end

  # def fix_url(%{"url" => url} = object) when is_list(url) do
  #   first_element = Enum.at(url, 0)

  #   url_string =
  #     cond do
  #       is_bitstring(first_element) -> first_element
  #       is_map(first_element) -> first_element["href"] || ""
  #       true -> ""
  #     end

  #   Map.put(object, "url", url_string)
  # end

  def fix_url(object), do: object

  def fix_emoji(%{"emoji" => emoji} = object) when is_list(emoji) do
    object
  end

  def fix_emoji(%{"tag" => tags} = object) when is_list(tags) do
    emoji =
      tags
      |> Enum.filter(fn data ->
        is_map(data) and data["type"] == "Emoji" and is_binary(data["name"]) and
          is_map(data["icon"]) and plain_http_url?(data["icon"]["url"])
      end)
      |> Enum.reduce(%{}, fn data, mapping ->
        name = String.trim(data["name"], ":")

        Map.put(mapping, name, data["icon"]["url"])
      end)

    Map.put(object, "emoji", emoji)
  end

  def fix_emoji(%{"tag" => %{"type" => "Emoji"} = tag} = object) do
    emoji =
      if is_binary(tag["name"]) and is_map(tag["icon"]) and plain_http_url?(tag["icon"]["url"]),
        do: %{String.trim(tag["name"], ":") => tag["icon"]["url"]},
        else: %{}

    Map.put(object, "emoji", emoji)
  end

  def fix_emoji(object), do: object

  # an emoji image address is kept only as a plain http(s) URL (no quotes, spaces or markup characters)
  defp plain_http_url?(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{scheme: scheme, host: host}
      when scheme in ["http", "https"] and is_binary(host) and host != "" ->
        not String.match?(url, ~r/[\s\x00-\x1f<>"'`\\]/)

      _ ->
        false
    end
  end

  defp plain_http_url?(_), do: false

  def fix_tag(%{"tag" => tags} = object) when is_list(tags) do
    # tags =
    #   tag
    #   |> Enum.map(fn
    #     %{"type" => "Hashtag", "name" => "#" <> name} -> name
    #     %{"type" => "Hashtag", "name" => _} = tag -> tag
    #     _other -> nil
    #   end)
    #   |> Enum.reject(&is_nil/1)

    # Map.put(object, "tag", tags)
    object
  end

  def fix_tag(%{"tag" => %{} = tag} = object) do
    object
    |> Map.put("tag", [tag])
    |> fix_tag()
  end

  def fix_tag(object), do: object

  @doc """
  Derives each natural-language property from its AS2 language map (`nameMap` -> `name`, `contentMap` -> `content`, and so on), throughout the document.

  A sender may provide only the map, so without this every consumer would have to know both shapes: a cuisine.social recipe titles itself with `nameMap` and gives each of its ingredients one too. The maps are kept alongside, so nothing is lost.

  `content` and `summary` are markup, so a multi-language map keeps every translation in its own `lang`-tagged block, replacing the single-language `content` a sender may also have sent (Mastodon sends both). Other properties are not markup, where those blocks would land inside a heading or a label, so a multi-language map contributes one translation, unwrapped, and never displaces what the sender sent.
  """
  def fix_language_maps(object) when is_non_struct_map(object) do
    object
    |> Enum.reduce(object, fn {key, value}, acc ->
      Map.put(acc, key, fix_language_maps(value))
    end)
    |> derive_language_maps()
  end

  def fix_language_maps(list) when is_list(list), do: Enum.map(list, &fix_language_maps/1)

  def fix_language_maps(other), do: other

  @markup_properties ~w(content summary)

  defp derive_language_maps(object) do
    Enum.reduce(object, object, fn
      {key, translations}, acc when is_non_struct_map(translations) ->
        case language_map_property(key) do
          nil -> acc
          property -> derive_language_map(acc, property, translations)
        end

      _, acc ->
        acc
    end)
  end

  # `"nameMap"` is the language map of `"name"`. A key that merely ends in `map` (`"sitemap"`) is not one, nor is `"Map"` alone.
  defp language_map_property(key) when is_binary(key) do
    property = String.replace_suffix(key, "Map", "")

    if property != key and property != "", do: property
  end

  defp language_map_property(_), do: nil

  defp derive_language_map(object, _property, translations) when map_size(translations) == 0,
    do: object

  defp derive_language_map(object, property, translations) when map_size(translations) == 1 do
    put_derived(object, property, translations |> Map.values() |> List.first())
  end

  defp derive_language_map(object, property, translations)
       when property in @markup_properties do
    Map.put(object, property, join_translations(translations))
  end

  defp derive_language_map(object, property, translations) do
    # ingest has no reader whose language we could pick, so choose deterministically
    put_derived(object, property, translations |> Enum.sort() |> List.first() |> elem(1))
  end

  # A sender with no text for a property may still send the property, empty (this is how cuisine.social sends `summary`), and an empty string must not stand in for the translation the sender did give.
  defp put_derived(object, property, value) do
    if Map.get(object, property) in [nil, ""],
      do: Map.put(object, property, value),
      else: object
  end

  defp join_translations(translations) do
    Enum.map_join(translations, "\n", fn {locale, content} ->
      "<div lang='#{locale}'><em data-role='lang'>#{locale_name(locale)}</em>:\n#{content}</div>"
    end)
  end

  defp locale_name(locale) do
    with {:ok, localised} <- Cldr.LocaleDisplay.display_name(locale, locale: locale) do
      String.capitalize(localised)
    else
      _ -> String.upcase(locale)
    end
  end

  defp fix_type(%{"type" => "Note", "inReplyTo" => reply_id, "name" => name} = object, options)
       when is_binary(name) do
    options = Keyword.put(options, :fetch, true)

    with %Object{data: %{"type" => "Question"}} = question <-
           Object.normalize(reply_id, options) do
      count_poll_vote(question, name)

      Map.put(object, "type", "Answer")
    else
      _ -> object
    end
  end

  defp fix_type(object, _options), do: object

  # Bumps the referenced Question's matching `oneOf`/`anyOf` option tally for an incoming vote, so
  # AP-lib consumers see counts (Mastodon-style). Bonfire additionally records a real `Vote` via the
  # adapter. Persists on the QUESTION object; returns the (unchanged) vote object for the pipeline.
  defp count_poll_vote(%Object{data: question_data} = question, name) do
    updated_data = increment_poll_option(question_data, name)

    if updated_data != question_data do
      Object.do_update_existing(question, %{data: updated_data})
    else
      warn(question_data, "No matching poll option found for vote #{inspect(name)}")
    end
  end

  # Increment `replies.totalItems` on the poll option whose `name` matches the vote, in whichever of
  # `anyOf`/`oneOf` the Question uses.
  defp increment_poll_option(%{} = question_data, name) do
    key = if is_list(question_data["anyOf"]), do: "anyOf", else: "oneOf"

    options =
      (question_data[key] || [])
      |> Enum.map(fn
        %{"name" => ^name} = opt ->
          Map.update(opt, "replies", %{"type" => "Collection", "totalItems" => 1}, fn replies ->
            Map.update(replies, "totalItems", 1, &((&1 || 0) + 1))
          end)

        opt ->
          opt
      end)

    Map.put(question_data, key, options)
  end

  defp increment_poll_option(_question_data, _name), do: nil

  # See https://akkoma.dev/FoundKeyGang/FoundKey/issues/343
  # Misskey/Foundkey drops some of the custom formatting when it sends remotely
  # So this basically reprocesses the MFM source
  defp fix_mfm_content(
         %{"source" => %{"mediaType" => "text/x.misskeymarkdown", "content" => content}} = object
       )
       when is_binary(content) do
    formatted = format_input(content, "text/x.misskeymarkdown")

    Map.put(object, "content", formatted)
  end

  # See https://github.com/misskey-dev/misskey/pull/8787
  # This is for compatibility with older Misskey instances
  defp fix_mfm_content(%{"_misskey_content" => content} = object) when is_binary(content) do
    formatted = format_input(content, "text/x.misskeymarkdown")

    object
    |> Map.put("source", %{
      "content" => content,
      "mediaType" => "text/x.misskeymarkdown"
    })
    |> Map.put("content", formatted)
    |> Map.delete("_misskey_content")
  end

  defp fix_mfm_content(data), do: data

  def format_input(text, "text/x.misskeymarkdown", _options \\ []) do
    if Code.ensure_loaded?(MfmParser.Parser) and
         Code.ensure_loaded?(Earmark) do
      text
      |> Earmark.as_html!(breaks: true, compact_output: true)
      |> MfmParser.Parser.parse()
      |> MfmParser.Encoder.to_html()
    else
      warn("MFM parser or Earmark not available, returning original text")
      text
    end
  end

  def take_emoji_tags(%{emoji: emoji}) do
    emoji
    |> Map.to_list()
    |> Enum.map(&build_emoji_tag/1)
  end

  def take_emoji_tags(_) do
    []
  end

  # TODO: we should probably send mtime instead of unix epoch time for updated
  def add_emoji_tags(%{"emoji" => emoji} = object) do
    Map.update(object, "tag", [], fn existing_value ->
      existing_value ++ Enum.map(emoji, &build_emoji_tag/1)
    end)
  end

  def add_emoji_tags(object), do: object

  defp build_emoji_tag({name, url}) do
    %{
      "icon" => %{"url" => "#{URI.encode(url)}", "type" => "Image"},
      "name" => ":" <> name <> ":",
      "type" => "Emoji",
      "updated" => "1970-01-01T00:00:00Z",
      "id" => url
    }
  end

  def fix_replies(%{"replies" => replies} = data, options)
      when is_list(replies) and replies != [] do
    Fetcher.maybe_fetch(
      replies,
      options
      |> Keyword.put(
        :mode,
        options[:fetch_collection_entries] || false
      )
      |> Keyword.put(:triggered_by, "fix_replies")
    )
    |> debug("fetched replies?")

    # TODO: update the data with only IDs in case we have full objects?
    data
  end

  def fix_replies(%{"replies" => %{"items" => replies}} = data, options)
      when is_list(replies) and replies != [] do
    Fetcher.maybe_fetch(
      replies,
      options
      |> Keyword.put(
        :mode,
        options[:fetch_collection_entries] || false
      )
      |> Keyword.put(:triggered_by, "fix_replies")
    )
    |> debug("fetched replies?")

    # TODO: update the data with only IDs in case we have full objects?
    Map.put(data, "replies", replies)
  end

  def fix_replies(%{"replies" => %{"first" => replies}} = data, options)
      when is_list(replies) and replies != [] do
    Fetcher.maybe_fetch(
      replies,
      options
      |> Keyword.put(
        :mode,
        options[:fetch_collection_entries] || false
      )
      |> Keyword.put(:triggered_by, "fix_replies")
    )
    |> debug("fetched replies?")

    # TODO: update the data with only IDs in case we have full objects?
    Map.put(data, "replies", replies)
  end

  def fix_replies(%{"replies" => %{"first" => %{"items" => replies}}} = data, options)
      when is_list(replies) and replies != [] do
    Fetcher.maybe_fetch(
      replies,
      options
      |> Keyword.put(
        :mode,
        options[:fetch_collection_entries] || false
      )
      |> Keyword.put(:triggered_by, "fix_replies")
    )
    |> debug("fetched replies?")

    # TODO: update the data with only IDs in case we have full objects?
    Map.put(data, "replies", replies)
  end

  def fix_replies(%{"replies" => %{"first" => first}} = data, options) do
    # Note: seems like too much recursion was triggered with `entries_async`
    # with {:ok, replies} <- Fetcher.maybe_fetch_collection(first, mode: :entries_async) do
    #   Map.put(data, "replies", replies)
    # else
    #   {:error, _} ->
    #     warn(first, "Could not fetch replies")
    # Map.put(data, "replies", [])
    # end

    Fetcher.maybe_fetch_collection(
      first,
      options
      |> Keyword.put(
        :mode,
        Keyword.get(options, :fetch_collection) || options[:fetch_collection_entries] || false
      )
      |> Keyword.put(:triggered_by, "fix_replies")
    )
    |> debug("fetched replies collection?")

    data
  end

  def fix_replies(data, _), do: Map.delete(data, "replies")

  defp replies_limit, do: Config.get([:activity_pub, :note_replies_output_limit], 10)

  defp replies_self_only?, do: Config.get([:activity_pub, :note_replies_output_self_only], false)

  @doc """
  Serialized Mastodon-compatible `replies` collection.
  Based on Mastodon's ActivityPub::NoteSerializer#replies.
  """
  def set_replies(%Object{data: obj_data} = _object) do
    set_replies(obj_data)

    # replies_uris =
    #   with limit when limit > 0 <- replies_limit() do
    #     object
    #     |> Object.replies_ids(limit, self_only: replies_self_only?())
    #     |> debug("replies_ids on object")
    #   else
    #     _ -> []
    #   end

    # set_replies(object.data, replies_uris)
  end

  def set_replies(%{"id" => _id} = obj_data) do
    replies_uris =
      with limit when limit > 0 <- replies_limit() do
        #  %Object{} = object <- Object.get_cached(ap_id: id) do
        obj_data
        |> Object.replies_ids(limit, self_only: replies_self_only?())
        |> debug("replies_ids")
      else
        _ -> []
      end

    set_replies(obj_data, replies_uris)
  end

  defp set_replies(obj, []) do
    obj
  end

  defp set_replies(obj, replies_uris) do
    replies_collection = %{
      "type" => "Collection",
      "items" => replies_uris
    }

    Map.merge(obj, %{"replies" => replies_collection})
  end

  def replies(%{"replies" => %{"first" => %{"items" => items}}}) when not is_nil(items) do
    items
  end

  def replies(%{"replies" => %{"items" => items}}) when not is_nil(items) do
    items
  end

  def replies(_), do: []

  @doc """
  Handles incoming data, inserts it into the database and triggers side effects if the data is a supported activity type.
  """
  def handle_incoming(data, opts \\ [])

  # An activity with several types is handled as the first we support, as the adapter does when it looks for a module: most clauses below match one type, so a list would skip them and what they check.
  # TODO: the other types are dropped here, so neither the stored activity nor the adapter has them: keep the full list and pass it to the adapter. `type` itself can't simply stay a list: the queries for an existing like, follow or block compare it with one string, as do the adapter's modules
  # TODO: count a supported type wherever it is in the list: `is_in/2` sees only the first three
  def handle_incoming(%{"type" => [_ | _] = types} = data, opts)
      when is_in(types, :supported_activity_types) do
    type = Enum.find(types, &Config.type_in?(&1, :supported_activity_types))

    data |> Map.put("type", type) |> handle_incoming(opts)
  end

  # AS2 allows several actors, or a `Link` to one. The rest of this handles an activity as one actor's: its signer when listed, else the one the signature checks before this went by (`Object.actor_id_from_data/1`), never another, or someone could be verified as themself and handled as somebody else.
  def handle_incoming(%{"type" => _, "actor" => actor} = data, opts)
      when is_list(actor) or (is_map(actor) and :erlang.map_get("type", actor) == "Link") do
    signer = opts[:signed_by]
    listed = actor |> List.wrap() |> Enum.map(&Object.get_ap_id/1)

    actor_id =
      if is_binary(signer) and signer in listed,
        do: signer,
        else: Object.actor_id_from_data(data)

    if is_binary(actor_id),
      do: data |> Map.put("actor", actor_id) |> handle_incoming(opts),
      else: error(actor, "Could not identify any of the activity's actors")
  end

  # A BATCHED announce or similar, whose `object` is a list of activities (PieFed sends batched announce to receivers it believes can cope). Each element is a complete activity with its own attribution, so the batch is the single case in a loop.
  # The failure this replaces was silent: a list otherwise falls through to the bare-id clause, which does the wrong thing with a whole batch rather than erroring.
  def handle_incoming(
        %{"type" => type, "object" => [_ | _] = inner_activities} = data,
        opts
      )
      when type in [
             "Create",
             "Like",
             "Announce",
             "Lock",
             "Delete",
             "Follow",
             "Block",
             "Invite",
             "Offer",
             "Join",
             "Leave",
             "Read",
             "Move",
             "Undo"
           ] do
    info(fn -> length(inner_activities) end, "Handle incoming batched announce of activities")
    handle_each_object(data, inner_activities, opts)
  end

  def handle_incoming(%{"type" => type} = data, _opts)
      when type in ["Follow", "Block", "Invite", "Offer", "Move"] and
             not is_map_key(data, "object"),
      do: error(type, "An activity that needs an object came without one")

  def handle_incoming(%{"type" => "Move"} = data, _opts) when not is_map_key(data, "target"),
    do: error(data["object"], "A Move came without the target to move to")

  # the clauses of these look the actor up by id
  def handle_incoming(
        %{"type" => type, "object" => %{"type" => "Link", "href" => href}} = data,
        opts
      )
      when type in ["Follow", "Block"] and is_binary(href),
      do: data |> Map.put("object", href) |> handle_incoming(opts)

  # A document that came with no id is given one before anything handles it, so that every path stores it under the same one. One from elsewhere gets an id derived from what its sender owns (its `url`, else its actor plus a hash of the document), never one on our host, which would make it look like ours (FEP-fe34: an id belongs to its actor's origin); being derived from the content, a redelivery finds the same id and is stored once. An embedded object with no id is named after its activity the same way, except the activity an Accept or Reject answers.
  def handle_incoming(%{"type" => _} = data, opts) when not is_map_key(data, "id"),
    do: data |> with_derived_id(local?(opts)) |> handle_incoming(opts)

  # shorter than "https://" can't be an id; should validate better, but good enough for now
  @min_id_size byte_size("https://")

  # A moderator closing a thread to further replies, and reopening it. Lemmy sends both with the reason in `summary`, exactly as its mod-removal `Delete` does, and the community announces them. Explicit clause so the side effect runs regardless of the `handle_unknown_activities` flag, which is the same reason the collection `Add`/`Remove` clause is explicit.
  def handle_incoming(%{"type" => "Lock", "object" => _, "id" => id} = data, opts)
      when is_binary(id) and byte_size(id) >= @min_id_size,
      do: store_and_hand_to_adapter(data, opts)

  def handle_incoming(
        %{"type" => "Undo", "object" => %{"type" => "Lock"}, "id" => id} = data,
        opts
      )
      when is_binary(id) and byte_size(id) >= @min_id_size,
      do: store_and_hand_to_adapter(data, opts)

  # an id that is nil, empty or too short to be one: refused, so these don't fall through to the generic clauses. One with no `id` key at all never gets here, it is given a derived id first (see the clause that calls `with_derived_id/2`)
  def handle_incoming(%{"type" => "Lock"}, _opts), do: {:error, "No object ID"}

  def handle_incoming(%{"type" => "Undo", "object" => %{"type" => "Lock"}}, _opts),
    do: {:error, "No object ID"}

  # Flag objects are placed ahead of the ID check because Mastodon 2.8 and earlier send them with nil ID.
  def handle_incoming(%{"type" => "Flag", "object" => objects, "actor" => actor} = data, opts) do
    with objects =
           objects |> List.wrap() |> Enum.map(&Object.get_ap_id/1) |> Enum.reject(&is_nil/1),
         context <- data["context"],
         # the threadiverse puts a report's reason in `summary` (verified against Lemmy's own `report_page` asset) where Mastodon-family senders use `content`, so keep both rather than picking: a report reaching a moderator missing half its reason is worse than one that repeats itself
         content <-
           [data["summary"], data["content"]]
           |> Enum.reject(&(&1 in [nil, ""]))
           |> Enum.uniq()
           |> Enum.join("\n\n"),
         {:ok, actor} <- Actor.get_cached_or_fetch(ap_id: actor),

         # Reduce the object list to find reported user
         account <-
           Enum.reduce_while(objects, nil, fn ap_id, _ ->
             with {:ok, actor} <- Actor.get_cached(ap_id: ap_id) do
               {:halt, actor}
             else
               _ -> {:cont, nil}
             end
           end),

         # Remove the reported user from the object list.
         statuses <-
           if(account, do: Enum.filter(objects, fn ap_id -> ap_id != account.data["id"] end)) do
      params =
        %{
          activity_id: data["id"],
          actor: actor,
          context: context,
          account: account,
          statuses: statuses || objects,
          content: content,
          local: local?(opts),
          additional: %{
            "cc" => if(account, do: [account.data["id"]]) || []
          }
        }
        |> debug("incoming flag params")

      ActivityPub.flag(params, as_received(opts, data))
    else
      e ->
        # no label, to keep the reason the worker goes by (as for a `QuoteRequest`)
        error(e)
    end
  end

  # disallow objects with bogus IDs
  def handle_incoming(%{"id" => nil}, _opts), do: {:error, "No object ID"}
  def handle_incoming(%{"id" => ""}, _opts), do: {:error, "No object ID"}

  def handle_incoming(%{"id" => id}, _opts) when is_binary(id) and byte_size(id) < @min_id_size,
    do: {:error, "No object ID"}

  # Incoming actor create, just fetch from source
  def handle_incoming(
        %{
          "type" => "Create",
          "object" => %{"type" => "Group", "id" => ap_id}
        },
        _opts
      ),
      do: Actor.get_cached_or_fetch(ap_id: ap_id)

  def handle_incoming(%{"type" => "Create", "object" => _object} = data, opts) do
    info("Handle incoming creation of an object")

    # a proof covers the object's bytes as its owner signed them, so it is judged before anything below normalises it
    received_object = data["object"]

    %{"object" => object} = data = Object.normalize_actors(data)

    # |> debug("with actors normalized")

    object =
      fix_object(object, keep_create_signer(data, opts))
      |> debug("normalized incoming object")

    actor_id =
      Object.actor_id_from_data(data)
      |> debug("the actor_id")

    with :ok <- check_embedded_origin(received_object, actor_id, opts),
         {:ok, authentication} <-
           embedded_object_authentication(received_object, actor_id, opts),
         {:ok, actor} <- resolve_author(actor_id, opts) do
      case authentication do
        # the `Create` is stored with the object's id only: the object is not ours to store from this delivery, so the adapter gets an id and fetches it from its origin (stored only if the origin serves it)
        {:reference_only, object_id} ->
          # a `Create` we made ourselves says nothing its sender said, so only the object is fetched and stored: kept with an id, it would take the id of the `Create` made for the fetched object, which would then not be stored
          if virtual_create?(data),
            do: object_normalize_and_maybe_fetch(object_id, opts),
            else:
              handle_incoming_create(Map.put(data, "object", object_id), object_id, actor, opts)

        {object_authenticated, object_signed_by} ->
          # for the row of the object and for the adapter, which is handed the stored object inside the `Create`
          opts =
            opts
            |> Keyword.put(:object_authenticated, object_authenticated)
            |> Keyword.put(:object_signed_by, object_signed_by)

          # after the checks, so a `Create` that is refused leaves nothing behind
          object = ingest_nested_objects(object, data, opts)

          handle_incoming_create(data, object, actor, opts)
      end
    end
  end

  # the objects nested in the fields of the object are stored on their own, leaving their ids in the fields. Nobody is asked for them: the copy embedded is what we store, as `unverified`
  # `opts`: how the delivery was authenticated, which vouches for a nested object of the same owner or origin (`NestedObjects.ingest/2`); what is done with the rest is each field's policy (`default_policy` and `include_fields` in config)
  defp ingest_nested_objects(object, data, opts \\ [])

  defp ingest_nested_objects(%{} = object, data, opts) do
    ActivityPub.Federator.NestedObjects.ingest(
      object,
      # whether it came in a delivery too, so what is stored from it is never relabelled as fetched (`NestedObjects.ingest/2`)
      [context: data["@context"]] ++
        Keyword.take(opts, [:authenticated, :signed_by, :from_inbox, :already_fetched])
    )
  end

  defp ingest_nested_objects(object, _data, _opts), do: object

  # Who this object gets attributed to, in descending order of what we actually know:
  #
  # 1. the actor the document names, when we can resolve it
  # 2. the signature-verified signer, when the document names NO author, since a signed delivery carries a verified identity which is a truer attribution than our own service actor. Not used when the document DID name an author: a TOP-LEVEL `actor` cannot differ from the signer anyway (`MappedSignatureToIdentityPlug` fails the signature on a payload-actor mismatch, routing to the unverified cascade, which threads no signer), so what remains is an author claimed only by a NESTED `attributedTo`, which the signature never vouched for, and which we should not quietly replace with the deliverer's identity.
  # 3. our service actor, ONLY for a document we fetched ourselves, there was no deliverer to credit, and we chose to retrieve it. 
  # Anything else is refused: saving as the service actor means this instance vouches for content nobody claimed and nobody proved.
  defp resolve_author(actor_id, opts) do
    with true <- is_binary(actor_id),
         {:ok, %Actor{} = actor} <- Actor.get_cached_or_fetch(ap_id: actor_id) do
      {:ok, actor}
    else
      _ -> fallback_author(actor_id, opts)
    end
  end

  defp fallback_author(nil, opts) do
    signer = opts[:signed_by]

    with signer when is_binary(signer) <- signer,
         {:ok, %Actor{} = actor} <- Actor.get_cached_or_fetch(ap_id: signer) do
      info(signer, "attributing a document with no author to its verified signer")
      {:ok, actor}
    else
      _ ->
        warn(
          signer,
          "could not get or fetch an actor based on the signature of this document (if any)"
        )

        service_actor_or_cancel(opts)
    end
  end

  defp fallback_author(actor_id, opts) do
    warn(actor_id, "could not get or fetch the actor this document names")
    service_actor_or_cancel(opts)
  end

  # Fetching or embedding is US choosing to ingest something (a `Place` inside an event's `location`, an object we resolve by id), and stays accepted. A DELIVERY is someone else pushing a document at us: with no author we can resolve and no verified signer, there is nothing left to attribute it to but our own identity, so we refuse. `already_fetched` is the primary signal; `from_inbox` is the fallback for paths that cannot say where the document came from.
  defp service_actor_or_cancel(opts) do
    if opts[:from_inbox] && !opts[:already_fetched] do
      {:cancel, "Refusing to attribute a delivered document with no resolvable author or signer"}
    else
      Utils.service_actor()
    end
  end

  # The signer may vouch as the object's author (`fix_actor/2`, which gives them an owner's say over it) only when it signed this `Create`: not a delivery signed by somebody else (a relay, say), nor one we made ourselves to hold a bare or fetched object, whatever signed what brought it.
  defp keep_create_signer(%{} = create, opts) do
    signed_this? =
      opts[:signed_by] == Object.actor_id_from_data(create) and
        not virtual_create?(create)

    if signed_this?, do: opts, else: Keyword.delete(opts, :signed_by)
  end

  # one we made to hold a standalone object (see the clause of `handle_incoming/2` that wraps those)
  defp virtual_create?(create),
    do: String.ends_with?(to_string(create["id"]), "#virtual_create_activity")

  # FEP-fe34: an object's id has to be on the origin of its owner, or whoever's origin it is on could put words in the owner's mouth, whatever signed the delivery. Only an object embedded in a DELIVERY (one we fetched went through `Containment` when it was fetched), and only one that names its owner: one that names none is for the rules about objects with no author.
  # An object naming several owners has no one owner to compare with, so its id has to be on the origin of the activity's actor instead, as for an `Update` of an object we do not hold (`update_of_unheld_object/2`): otherwise a sender naming themself and someone else could take an id on that someone's host. PeerTube's video, owned by a person and their channel on one host, passes.
  defp check_embedded_origin(%{"id" => id} = object, actor_id, opts) when is_binary(id) do
    origin_of =
      case embedded_owner(object) do
        owner when is_binary(owner) -> object
        :several when is_binary(actor_id) -> %{"actor" => actor_id}
        # no owner: for the rules about objects with no author
        _ -> nil
      end

    if delivered?(opts) and is_map(origin_of) and
         not ActivityPub.Safety.Containment.contain_origin(id, origin_of) do
      error(id, "The object's id is not on the origin of its owner, so it is not stored")
    else
      :ok
    end
  end

  defp check_embedded_origin(_object, _actor_id, _opts), do: :ok

  # --- an embedded object's authentication (FEP-fe34) ---
  #
  # An object inside a `Create` is trusted through the `Create` only when it has the same owner as the `Create` AND the `Create` was itself authenticated as that owner: embedding passes authentication down, it never makes any. A different owner is allowed (a container, a relay, an editor carrying someone else's object), but then the object has to stand on its own:
  #
  #   * a valid proof by its owner: authenticated by it (`:integrity_proof`)
  #   * a proof that fails, or is somebody else's: evidence against the object, so it is refused
  #   * no proof, or one we cannot check (an unknown suite, a key we cannot fetch), and the `Create`'s actor is not among the object's owners: the object is not stored from this delivery, as it would take its owner's id for a copy nobody vouched for. The `Create` is stored with the object's id only, and the object is fetched from its origin when something needs it (`{:reference_only, id}`)
  #   * no proof, but the `Create`'s actor is one of several owners of the object (a PeerTube video owned by a person and their channel): kept, `:unverified`, and nothing is fetched
  #
  # Returns `{authenticated, signed_by}`, with `nil` for neither: what an object gets when the `Create` was not authenticated as its owner, which `Object.authentication/1` then settles by how the document arrived. Or `{:reference_only, id}`, as above. Only for a DELIVERY: a document we fetched ourselves, or a local one, is not for these rules to judge.
  defp embedded_object_authentication(%{} = object, wrapper_actor_id, opts) do
    owner = embedded_owner(object)

    cond do
      !delivered?(opts) ->
        {:ok, {nil, nil}}

      # the wrapper's signature covers it, but nothing says the wrapper's actor owns it: it rides in a document that actor vouched for
      is_nil(owner) ->
        {:ok, embedded_authentication(opts, wrapper_actor_id)}

      owner == wrapper_actor_id ->
        {:ok, inherited_authentication(opts, wrapper_actor_id)}

      true ->
        case ActivityPub.Safety.IntegrityProofs.check(object, relayed_by: opts[:relayed_by]) do
          {:valid, controller} ->
            {:ok, {:integrity_proof, controller}}

          {:invalid, reason} ->
            error(
              reason,
              "an object embedded in an activity by someone else carries a proof that does not hold, so it is not trusted"
            )

          # no proof, or one we cannot check: its owner's LD signature vouches for it as a proof does (`Safety.author_signature/2`, which requires the signer to be the owner); one that does not hold is no worse than none
          _no_proof_or_unverifiable ->
            case ActivityPub.Safety.LinkedDataSignatures.has_verifiable_signature?(object) &&
                   ActivityPub.Safety.author_signature(object) do
              {:ok, :ld_signature} ->
                {:ok, {:ld_signature, owner}}

              _ ->
                if is_binary(object["id"]) and wrapper_actor_id not in owner_ids(object),
                  do: {:ok, {:reference_only, object["id"]}},
                  else: {:ok, {:unverified, nil}}
            end
        end
    end
  end

  defp embedded_object_authentication(_not_a_map, _wrapper_actor_id, _opts), do: {:ok, {nil, nil}}

  defp delivered?(opts), do: !!opts[:from_inbox] and !opts[:already_fetched]

  # only a wrapper authenticated as the owner has anything to pass down, and what it passes down is its own value: a signature covers the whole document, the object inside it as much as the activity
  defp inherited_authentication(opts, owner) do
    if is_binary(owner) and opts[:signed_by] == owner,
      do: {opts[:authenticated], owner},
      else: {nil, nil}
  end

  # an object that names no owner, in a wrapper authenticated as its own actor: `embedded`, weaker than the wrapper's value, which an owned object gets
  defp embedded_authentication(opts, wrapper_actor_id) do
    if is_binary(wrapper_actor_id) and opts[:signed_by] == wrapper_actor_id,
      do: {:embedded, wrapper_actor_id},
      else: {nil, nil}
  end

  # how a document was vouched for, put on the options its handling carries. Each document has its own, so this replaces what the options held, `nil`s included, never adds to it
  defp put_mark(opts, {authenticated, signed_by}) do
    opts
    |> Keyword.put(:authenticated, authenticated)
    |> Keyword.put(:signed_by, signed_by)
  end

  # who an object says it belongs to: the one id in `attributedTo`, `nil` when it names none, `:several` when it names more than one (which is nobody's, for this purpose)
  defp embedded_owner(%{} = object) do
    case owner_ids(object) do
      [] -> nil
      [one] -> one
      _several -> :several
    end
  end

  defp embedded_owner(_), do: nil

  defp owner_ids(%{} = object) do
    object["attributedTo"]
    |> List.wrap()
    |> Enum.map(&Object.get_ap_id/1)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  defp owner_ids(_), do: []

  # For the copy we STORED, whose `actor` is the author we vouched for (`fix_actor/2`): `attributedTo` may list several, or name a group they posted for. A document naming no owner has none, whatever its `actor`.
  defp stored_owner(data) do
    if owner_ids(data) != [], do: Object.get_ap_id(data["actor"]) || embedded_owner(data)
  end

  # everyone with an owner's say over our stored copy: all `attributedTo` names, and its vouched author
  defp stored_owner_ids(data) do
    case owner_ids(data) do
      [] -> []
      owners -> Enum.uniq(owners ++ List.wrap(Object.get_ap_id(data["actor"])))
    end
  end

  # Whether a copy of an object that reached us in a delivery may take the place of the one we hold. Whose copy it is matters as much as how well it is vouched for (`ActivityPub.Safety.replaces?/3`): a copy of somebody's object, sent by somebody else, is not theirs to put in the place of what we hold, whatever its date, and a signature by an account that is not the object's author vouches for that account only.
  # So when a signature vouches for the copy (a proof, an LD signature, or the HTTP signature of the delivery), its signer has to be an owner of the object we hold (an `attributedTo` of the STORED copy, not of the incoming one, which names whom its sender likes). When nothing vouches for it, only a direct delivery that nobody signed as anyone else, by an owner, counts: one passed on by a relay says nothing about its owner. A copy we fetched ourselves (not delivered) is not judged here. An object that names no owner can be replaced by nobody.
  defp owner_may_replace?(%Object{data: stored}, sender_id, authenticated, signed_by, opts) do
    owners = stored_owner_ids(stored)

    cond do
      not delivered?(opts) ->
        true

      ActivityPub.Safety.by_signature?(authenticated) ->
        (signed_by || opts[:signed_by]) in owners

      true ->
        is_nil(opts[:signed_by]) and is_nil(opts[:relayed_by]) and sender_id in owners
    end
  end

  # The object arrived again (from another delivery, a relay, a fetch). Whether this copy replaces the one we hold is for `ActivityPub.Safety.replaces?/3` to say, once `owner_may_replace?/5` has agreed. `:ok` when there was nothing to replace or it was replaced, else the error.
  # TODO: when the replaced copy's data changed and the adapter already holds the object, it should be told, as an edit, so what it made of the object (a post) changes too; today only the AP row changes. An adapter edits through its handling of an `Update`, so either we hand it an in-memory `Update` (never stored or federated), or the stored `Create` with `edit: true` and the adapter applies it as an `Update`. The same for a refetch (`Fetcher.replace_with_fetched/3`)
  defp maybe_replace_object(%{"id" => id} = object, sender, opts) when is_binary(id) do
    {authenticated, signed_by} = ActivityPub.Safety.object_authentication(opts)

    with {:ok, %Object{} = stored} <- Object.get_cached(ap_id: id),
         true <-
           owner_may_replace?(stored, Map.get(sender, :ap_id), authenticated, signed_by, opts) ||
             (warn(id, "refusing a copy of this object from somebody who does not own it") &&
                false),
         # a copy with no `published` has the one we gave the stored copy when it had none, as `Object.insert` would
         incoming = Map.put_new(object, "published", stored.data["published"]),
         true <- ActivityPub.Safety.replaces?(stored, incoming, authenticated),
         {:ok, _replaced} <- Object.replace(stored, incoming, authenticated, opts) do
      :ok
    else
      # no copy held, or this one does not replace it
      {:error, :not_found} -> :ok
      false -> :ok
      other -> other
    end
  end

  defp maybe_replace_object(_object, _sender, _opts), do: :ok

  # The `Create` we hold for this object, if any. A `Create` held with the object's id only (one whose embedded object was not stored from that delivery) is no `Create` of this object while we hold no copy of it: the copy that arrives now (fetched from its origin) gets a `Create` of its own and is stored.
  # Except that the very `Create` arriving again (same activity id, eg. the one we make for a document we fetch, which has the same id every time) is that `Create`, whether or not its object has a row of its own: storing it again would only collide with it.
  # defp stored_create_of(object, activity_id)

  defp stored_create_of(%{"id" => id} = object, activity_id) when is_binary(id) do
    with %Object{data: stored_data} = stored <- Object.get_activity_for_object_ap_id(object) do
      cond do
        match?({:ok, _held}, Object.get_cached(ap_id: id)) -> stored
        is_binary(activity_id) and stored_data["id"] == activity_id -> stored
        true -> nil
      end
    end
  end

  defp stored_create_of(object, _activity_id), do: Object.get_activity_for_object_ap_id(object)

  # what the adapter made of the object, as linked on its own row: `nil` when it has no row or the row is not linked
  defp object_pointer_id(object) do
    with ap_id when is_binary(ap_id) <- Object.get_ap_id(object),
         {:ok, %Object{pointer_id: pointer_id}} <- Object.get_cached(ap_id: ap_id) do
      pointer_id
    else
      _ -> nil
    end
  end

  defp handle_incoming_create(data, object, actor, opts) do
    params = %{
      activity_id: data["id"],
      to: data["to"],
      object: object,
      actor: actor,
      context: if(is_map(object), do: object["context"] || object["conversation"]),
      local: local?(opts),
      published: data["published"],
      additional:
        Map.take(data, [
          "cc",
          "bto",
          "bcc",
          "directMessage",
          "id"
        ])
    }

    with nil <- stored_create_of(object, data["id"]) do
      # an object we hold whose `Create` we never stored (it came nested in another object, in a boost, or by a fetch) is replaced by the same rule as when its `Create` arrives again
      with :ok <- maybe_replace_object(object, actor, opts),
           do: ActivityPub.create(params, as_received(opts, data))
    else
      %{data: %{"type" => "Tombstone"}} = _activity ->
        debug("do not save Tombstone in adapter")

        :skip

      %Object{pointer_id: nil} = activity ->
        with :ok <- maybe_replace_object(object, actor, opts) do
          # the pointer is normally on the object's own row, not on its `Create`'s
          case object_pointer_id(object) do
            nil ->
              debug(
                activity,
                "a Create for this Object already exists, but not in the Adapter, so pass it there now"
              )

              with {:ok, adapter_object} <-
                     Adapter.maybe_handle_activity(
                       Map.put(activity, :data, Map.merge(activity.data, %{"object" => object})),
                       opts
                     ) do
                {:ok, Map.put(activity, :pointer, adapter_object)}
              end

            pointer_id ->
              debug("a Create for this Object already exists, and the Adapter has the object")

              # the caller still learns what the adapter made of the object
              {:ok, %{activity | pointer_id: pointer_id}}
          end
        end

      %Object{} = activity ->
        debug("a Create for this Object already exists")

        with :ok <- maybe_replace_object(object, actor, opts), do: {:ok, activity}

      e ->
        error(e)
    end
  end

  def handle_incoming(
        %{
          "type" => "Follow",
          "object" => followed,
          "actor" => follower
        } = data,
        opts
      ) do
    info("Handle incoming follow")

    with {:ok, follower} <- Actor.get_cached_or_fetch(ap_id: follower) |> debug("follower"),
         {:ok, followed} <- Actor.get_cached(ap_id: followed) |> debug("followed") do
      ActivityPub.follow(
        %{
          actor: follower,
          object: followed,
          activity_id: data["id"],
          local: local?(opts)
        },
        as_received(opts, data)
      )
    end
  end

  # An `Accept` or `Reject` of our `Join` of an `Event` answers our request to attend, one of an `Event` itself answers the event (going, or not going, as Friendica says it), and one of an `Invite` we sent answers that invitation: each is stored as the activity it is and handed to the adapter, which decides whether it is taken. Any other answers a `Follow` of ours
  def handle_incoming(
        %{"type" => type, "object" => object, "actor" => _actor} = data,
        opts
      )
      when type in ["Accept", "Reject"] do
    case our_join_of_event(object) do
      {:ok, join} -> handle_answer_to_join(data, join, opts)
      _ -> handle_other_answer(data, opts)
    end
  end

  defp handle_other_answer(%{"object" => object} = data, opts) do
    if event?(object) or our_invite?(object),
      do: maybe_handle_other_activity(data, opts),
      else: handle_answer_to_follow(data, opts)
  end

  # an `Invite` we sent, named by its id or given inline: what we hold decides, not the copy given
  defp our_invite?(ref) do
    with invite_id when is_binary(invite_id) <- Object.get_ap_id(ref),
         {:ok, %Object{local: true, data: %{"type" => "Invite"}}} <-
           Object.get_cached(ap_id: invite_id) do
      true
    else
      _ -> false
    end
  end

  # a `Join` we sent of an event we hold (`ref` names the `Join` by id, or is the `Join` inline)
  defp our_join_of_event(ref) do
    with join_id when is_binary(join_id) <- Object.get_ap_id(ref),
         {:ok, %Object{local: true, data: %{"type" => "Join", "object" => joined}} = join} <-
           Object.get_cached(ap_id: join_id),
         event_id when is_binary(event_id) <- Object.get_ap_id(joined),
         {:ok, %Object{data: %{"type" => "Event"}}} <- Object.get_cached(ap_id: event_id) do
      {:ok, join}
    else
      _ -> :error
    end
  end

  # who may answer for an event is the adapter's to say (its organisers can be more than the actor it is `attributedTo`), so no answer is judged here, and no state is marked on the `Join`. The `Join` is named by its id, so what we hold is read rather than the sender's copy of it
  defp handle_answer_to_join(data, join, opts) do
    data
    |> Map.put("object", join.data["id"])
    |> Map.put_new("to", List.wrap(join.data["actor"]))
    |> maybe_handle_other_activity(opts)
  end

  # an event we hold, named by its id or given inline
  defp event?(%{"type" => type}), do: "Event" in List.wrap(type)

  defp event?(id) when is_binary(id),
    do: match?({:ok, %Object{data: %{"type" => "Event"}}}, Object.get_cached(ap_id: id))

  defp event?(_), do: false

  defp handle_answer_to_follow(
         %{
           "type" => "Accept" = type,
           "object" => follow_object,
           "actor" => _actor
         } = data,
         opts
       ) do
    debug("Handle incoming Accept")

    with followed_actor <- Object.actor_from_data(data) |> debug("followed_actor"),
         {:ok, followed} <- Actor.get_cached(ap_id: followed_actor) |> debug("followed"),
         {:ok, follow_activity} <-
           Object.get_follow_activity(follow_object, followed, data["to"])
           |> debug("follow_activity") do
      # Get follower from follow activity to use as default recipient
      follower_id = follow_activity.data["actor"]

      ActivityPub.accept(
        %{
          activity_id: data["id"],
          to: data["to"] || follow_activity.data["to"] || List.wrap(follower_id),
          type: type,
          actor: followed,
          object: follow_activity,
          result: debug(data["result"], "incoming accept result"),
          local: local?(opts)
        },
        as_received(opts, data)
      )
      |> debug("accept result")
    else
      {:cancel, _} = cancel ->
        cancel

      # an Accept of a join that was not ours (a group telling its members it admitted someone, with the `Join` or `Member` inline): nothing of ours to settle, so it is stored and handed to the adapter, which decides whether the actor may say so
      e ->
        case follow_object do
          %{"type" => type} when type in ["Join", "Member"] ->
            maybe_handle_other_activity(data, opts)

          # an approval of someone's interaction with a post, not of a follow (it carries the authorization as `result`)
          _ when is_map_key(data, "result") ->
            handle_interaction_approval(data, opts)

          _ ->
            # no label, to keep the reason the worker goes by (as for a `QuoteRequest`)
            error(e)
        end
    end
  end

  # GoToSocial's `Accept` of an interaction its author approved without being asked first (an "impolite" reply, like or boost), which it also sends to the author's followers: `object` is the interaction, `target` the post it's for, `result` the authorization. The interaction's author doesn't deliver it to us, so it's fetched and stored through the usual incoming path, when the post is one we hold and the `Accept` comes from its author; otherwise there is nothing of ours it approves, and retrying won't change that. The authorization itself isn't recorded, as nothing reads it
  defp handle_interaction_approval(data, opts) do
    approver = Object.get_ap_id(Object.actor_from_data(data))

    # (an Accept with no `target`, eg. of a quote request someone else was asked, approves no interaction)
    with target_id when is_binary(target_id) <- Object.get_ap_id(data["target"]),
         {:ok, target} <- Object.get_cached(ap_id: target_id),
         true <- Object.get_ap_id(Object.actor_from_data(target)) == approver do
      Fetcher.fetch_object_from_id(
        Object.get_ap_id(data["object"]),
        Keyword.put(opts, :triggered_by, "interaction_approval")
      )
    else
      _ ->
        {:cancel,
         "An approval of an interaction with a post we don't hold, or by someone other than its author"}
    end
  end

  defp handle_answer_to_follow(
         %{
           "type" => "Reject" = type,
           "object" => follow_object,
           "actor" => _actor
         } = data,
         opts
       ) do
    debug("Handle incoming Reject")

    with followed_actor <- Object.actor_from_data(data) |> debug("followed_actor"),
         {:ok, followed} <- Actor.get_cached(ap_id: followed_actor) |> debug("followed"),
         {:ok, follow_activity} <-
           (case Object.get_follow_activity(follow_object, followed, data["to"]) do
              {:error, _} -> follow_from_copy(follow_object, followed)
              found -> found
            end)
           |> debug("follow_activity") do
      # Get follower from follow activity to use as default recipient
      follower_id = follow_activity.data["actor"]

      ActivityPub.reject(
        %{
          activity_id: data["id"],
          to: data["to"] || follow_activity.data["to"] || List.wrap(follower_id),
          type: type,
          actor: followed,
          object: follow_activity.data["id"],
          local: local?(opts)
        },
        as_received(opts, data)
      )
      |> debug("reject result")
    else
      {:cancel, _} = cancel ->
        cancel

      e ->
        # no label, to keep the reason the worker goes by (as for a `QuoteRequest`)
        error(e)
    end
  end

  # A Reject of a Follow of ours that we no longer hold (its row can be gone while the follow stands), when it carries the Follow written out: that copy is stored as our Follow when it's ours (its actor is one of our users) and names the actor rejecting it, so the Reject ends the follow as usual. Only the followed actor can do this, and all it does is end a follow of them, which they can do anyway by removing a follower. An Accept is not answered this way, as a copy would let it start a follow we never asked for. Any other copy is refused, which a retry won't change.
  defp follow_from_copy(%{"type" => "Follow", "id" => id, "actor" => follower} = copy, followed)
       when is_binary(id) do
    with true <- Object.get_ap_id(copy["object"]) == Object.get_ap_id(followed),
         {:ok, _} <- Utils.local_actor_for(Object.get_ap_id(follower)) do
      Object.insert(copy, true)
    else
      _ ->
        {:cancel,
         "A Reject of a Follow we don't hold, carrying a copy that isn't ours or doesn't name the actor rejecting it"}
    end
  end

  defp follow_from_copy(_, _), do: {:cancel, "A Reject of a Follow we don't hold"}

  # Misskey federates custom emoji reactions as a `Like` carrying the emoji in `content` —
  # normalise those to `EmojiReact` so reactions have one canonical type downstream
  def handle_incoming(
        %{
          "type" => "Like",
          "content" => emoji
        } = data,
        opts
      )
      when is_binary(emoji) and emoji != "" do
    data
    |> Map.put("type", "EmojiReact")
    |> handle_incoming(opts)
  end

  def handle_incoming(
        %{
          "type" => "Like",
          "object" => object_id,
          "actor" => _actor
        } = data,
        opts
      ) do
    info("Handle incoming like")

    with actor <- Object.actor_from_data(data),
         {:ok, actor} <- Actor.get_cached_or_fetch(ap_id: actor),
         # TODO: a Like of an object we don't hold has nothing local to attach to, so it could be dropped without fetching the object (and the adapter not fetch it either)
         {:ok, object} <- object_normalize_and_maybe_fetch(object_id, opts),
         {:ok, activity} <-
           ActivityPub.like(
             %{
               actor: actor,
               object: object,
               activity_id: data["id"],
               local: local?(opts)
             },
             as_received(opts, data)
           ) do
      {:ok, activity}
    else
      e -> error(e)
    end
  end

  # Lemmy and its family DUAL-EMIT: the same content arrives twice, once as `Announce{Create{…}}` and once as a compat `Announce{<object>}`, with different activity ids and nothing in common but the actor and the announced object (observed live, 2026-09-04), so the id-based dedup that catches a redelivered activity cannot catch the pair. Without this, the second copy survives until `Boosts.maybe_boost/3`, by which point we have ingested the inner activity, written a second `Announce` row and run two boundary checks.
  # Answered from the host's CURRENT state, so an announce that was undone does not suppress a genuine repeat. Not holding the object locally means there is nothing to have boosted and nothing to skip, so the copy proceeds, which is what makes this safe when the first copy failed to ingest.
  # Where the host allows reboosts, it says a repeat is not a duplicate, so the pair is also caught by time: a second announce of the same object by the same actor stored within `duplicate_announce_window` is the remote's copy, not a reboost.
  defp duplicate_announce?(data, object_ap_id, opts) when is_binary(object_ap_id) do
    actor = Object.actor_from_data(data)

    if Adapter.activity_exists?("Announce", actor, object_ap_id) == true or
         announced_within_window?(actor, object_ap_id, data, opts) do
      info(object_ap_id, "already announced by this actor, discarding the duplicate relay")
      true
    else
      false
    end
  end

  defp duplicate_announce?(_data, _object_ap_id, _opts), do: false

  # `updated_at`: when we stored it (`inserted_at` is when it happened, see `ActivityPub.Utils.published_at/2`)
  defp announced_within_window?(actor, object_ap_id, data, opts) when is_binary(actor) do
    case Object.get_existing_announce(actor, %{data: %{"id" => object_ap_id}}) do
      %Object{updated_at: %NaiveDateTime{} = stored_at} = stored ->
        # this same announce, which the adapter failed to handle, is no duplicate of itself
        not Object.retry_of?(stored, data, opts) and
          NaiveDateTime.diff(NaiveDateTime.utc_now(), stored_at, :millisecond) <
            ActivityPub.Config.get(:duplicate_announce_window, to_timeout(minute: 1))

      _ ->
        false
    end
  end

  defp announced_within_window?(_actor, _object_ap_id, _data, _opts), do: false

  # FEP-1b12: a group relays by announcing the ACTIVITY (`Announce{Create{Page}}`) rather than the object, so without unwrapping, the embedded `Create` falls through to the boost clause below and is mistaken for the post. Verified against real captures: Lemmy, PieFed and NodeBB all send this shape exclusively.
  def handle_incoming(
        %{
          "type" => "Announce",
          "object" => %{"type" => inner_type} = inner_activity,
          "actor" => _actor
        } = data,
        opts
      )
      when is_in(inner_type, :all_supported_activity_types) do
    info("Handle incoming group announce of an activity (FEP-1b12)")

    # Only a relayed `Create` is the group sharing a post, so only it is deduplicated against a boost and recorded as one. A relayed `Delete`, `Update`, `Lock`, `Undo`, … is the group passing on what happened TO a post it already shares: checking it against that boost discarded it as a "duplicate", and handing it to the boost clause re-boosted the very post a removal had just taken out
    relays_a_post? = inner_type == "Create"

    case not relays_a_post? and Object.get_cached(ap_id: Object.get_ap_id(inner_activity)) do
      {:ok, %Object{local: false, pointer_id: pointer_id} = stored} when is_binary(pointer_id) ->
        # someone else's, which the adapter already applied and linked to what it made of it: the relay adds nothing, and applying it again would repeat its side effects (eg. a second moderation record)
        {:ok, stored}

      {:ok, %Object{} = stored} ->
        # An activity we already hold, relayed by a group: inserting it again would fail as a duplicate, yet the relay says something the first copy didn't, that the group accepted it. Our own moderator's action is stored when sent and only applied once the group relays it back (as Lemmy relays a moderator's activity unchanged), and a remote one we refused before learning its sender moderates the group can apply now. So the stored copy goes to the adapter, which decides: apply it, or nothing if it already applied
        handle_relayed_stored_activity(stored, data, opts)

      _ ->
        handle_relayed_activity(data, inner_activity, relays_a_post?, opts)
    end
  end

  # Only the group the stored activity names (its `audience`, and a ban's `target`) can say the group accepted it: the ids of such activities are public (a ban goes to Public and the group relays it), so what we stored came from its sender, and a relay of it by anybody else changes nothing
  defp handle_relayed_stored_activity(stored, data, opts) do
    relayer = Object.get_ap_id(data["actor"])

    if relayer in named_groups(stored.data) do
      with {:ok, adapter_object} <-
             Adapter.maybe_handle_activity(stored, Keyword.put(opts, :relayed_by, relayer)) do
        {:ok, Map.put(stored, :pointer, adapter_object)}
      end
    else
      debug(
        relayer,
        "not the group the activity we hold names, so its relay of it changes nothing"
      )

      {:ok, stored}
    end
  end

  defp named_groups(%{} = data) do
    [data["audience"], data["target"]]
    |> Enum.flat_map(&List.wrap/1)
    |> Enum.map(&Object.get_ap_id/1)
    |> Enum.reject(&is_nil/1)
  end

  # A group relaying a post of OURS back to us (how a community says it accepted what we published into it) carries our own `Create`. Applying it as a new incoming one would create the post a second time, so it is left as it is, and only the announce of it (the group's boost) is recorded by the caller.
  defp handle_relayed_inner(inner_activity, true = _relays_a_post?, opts) do
    case Object.get_cached(ap_id: Object.get_ap_id(inner_activity["object"])) do
      {:ok, %Object{local: true} = ours} ->
        info(ours.data["id"], "the relayed post is ours, not creating it again")
        {:ok, ours}

      _ ->
        handle_incoming(inner_activity, opts)
    end
  end

  defp handle_relayed_inner(inner_activity, _relays_a_post?, opts),
    do: handle_incoming(inner_activity, opts)

  defp handle_relayed_activity(outer_activity, inner_activity, relays_a_post?, opts) do
    with false <-
           relays_a_post? and
             duplicate_announce?(
               outer_activity,
               Object.get_ap_id(inner_activity["object"]),
               opts
             ),
         {:already_deleted, false} <- {:already_deleted, deletes_a_tombstone?(inner_activity)},
         {:ok, inner_activity, mark} <-
           verify_relayed_activity(
             inner_activity,
             Keyword.put(opts, :relayed_by, Object.get_ap_id(outer_activity["actor"]))
           ),
         # who relayed it, so the adapter can tell a post this group accepted from one that only names it; and how the inner activity was authenticated, which is its own business: the group's authentication of its `Announce` says nothing about what the announce carries, so it is replaced, not inherited
         {:ok, inner} <-
           handle_relayed_inner(
             inner_activity,
             relays_a_post?,
             opts
             |> Keyword.put(:relayed_by, Object.get_ap_id(outer_activity["actor"]))
             |> put_mark(mark)
           ) do
      if relays_a_post? do
        # Hand off to the boost clause with the inner OBJECT's id, the announce is of the object, and actor resolution, `public?`, dedup and error handling all already live there.
        handle_incoming(
          Map.put(outer_activity, "object", Object.get_ap_id(inner_activity["object"])),
          opts
        )
      else
        {:ok, inner}
      end
    else
      # discarding a duplicate is a success, and says so distinguishably: an error here would be indistinguishable from a real failure, in the log and to anything asserting on the result
      true -> {:ok, :duplicate}
      {:already_deleted, true} -> {:ok, :already_deleted}
      e -> error(e)
    end
  end

  # the relayed Delete of what we hold as a Tombstone changes nothing, so there is nothing to verify: a Tombstone keeps no `audience`, so its group's relay of the same deletion would otherwise be checked against an origin that no longer has it, and retried
  defp deletes_a_tombstone?(%{"type" => "Delete", "object" => object}) do
    match?(
      {:ok, %Object{data: %{"type" => "Tombstone"}}},
      Object.get_cached(ap_id: Object.get_ap_id(object))
    )
  end

  defp deletes_a_tombstone?(_), do: false

  # FEP-171b: the Hubzilla/streams family relays by ADDING the activity into a conversation container (`Add{Create{Note}}` with `context`), where the threadiverse announces it. Same envelope, different verb, so it verifies and unwraps identically — but there is no boost to record afterwards: membership of the container is what marks the object as belonging, and `context` is already carried through by `fix_context/1`.
  def handle_incoming(
        %{
          "type" => "Add",
          "object" => %{"type" => inner_type} = inner_activity,
          "actor" => actor,
          "context" => container
        } = data,
        opts
      )
      when is_in(inner_type, :all_supported_activity_types) and is_binary(container) and
             is_binary(actor) do
    info("Handle incoming container add of an activity (FEP-171b)")

    # An `Add` means "put this object in that collection", and only a container owner distributing into its OWN container is the 1b12-equivalent relay. Anything else is an ordinary collection Add, so hand it back rather than treating it as a relay: dropping `context` is what stops this clause matching again, and lets the generic `Add`/`Remove` clause below take it.
    if !ActivityPub.Safety.Containment.contain_origin(container, %{"actor" => actor}) do
      debug(container, "an Add naming a container on another host is not a 171b relay")
      handle_collection_add_remove(data, "Add", inner_activity, data["target"], opts)
    else
      with {:ok, inner_activity, mark} <-
             verify_relayed_activity(
               inner_activity,
               opts |> Keyword.put(:relayed_by, actor) |> Keyword.put(:relayed_in_container, true)
             ),
           # the container's own id, so a reply can quote it back
           inner_activity =
             Map.put_new(inner_activity, "context", container),
           # 171b marks belonging by membership of the container, where 1b12 marks it with `audience`. They mean the same thing, and our attribution already understands `audience`, so normalise to it: the container's owner is the group, when it is one (`container_group/1`). Without this the container owner is never resolved and the post belongs to nobody locally.
           inner_activity = put_audience(inner_activity, container_group(actor)),
           {:ok, _inner} <-
             handle_incoming(inner_activity, put_mark(opts, mark)) do
        # Adding to the container IS the act of distribution, the same act an `Announce` performs in 1b12, so record it the same way locally: hand off to the boost clause with the inner OBJECT's id, which also gives us actor resolution, `public?`, dedup and error handling. Nothing synthesised here is ever emitted.
        handle_incoming(
          data
          |> Map.put("type", "Announce")
          |> Map.put("object", Object.get_ap_id(inner_activity["object"])),
          opts
        )
      else
        e -> error(e)
      end
    end
  end

  # the container's owner as a group, which only a Group is: a Person owning a conversation (whoever started the thread) relays into it, but has no group's standing over what it relays
  defp container_group(owner_id) do
    case Actor.get_cached_or_fetch(ap_id: owner_id) do
      {:ok, %{data: %{"type" => "Group"}}} -> owner_id
      _ -> nil
    end
  end

  defp put_audience(%{"object" => %{} = object} = activity, audience) when is_binary(audience) do
    activity
    |> Map.put_new("audience", audience)
    |> Map.put("object", Map.put_new(object, "audience", audience))
  end

  defp put_audience(activity, audience) when is_binary(audience),
    do: Map.put_new(activity, "audience", audience)

  defp put_audience(activity, _), do: activity

  # `:trust` (default) takes the relayed copy at face value, which is 1b12 as designed and what Lemmy/PieFed/NodeBB do themselves; `:verify` refetches from the origin instead. See `relayed_activity_trust/0`.
  # Returns the activity to go on with and how it was authenticated, as `{authenticated, signed_by}` (see `ActivityPub.Object`): by its own proof or signature, by being fetched from its origin, or not at all (`{nil, nil}`).
  defp verify_relayed_activity(inner_activity, opts) do
    case relayed_authenticity(inner_activity, opts) do
      {:valid, mark} ->
        # the origin signed it, so the relay could not have altered or invented it
        {:ok, inner_activity, mark}

      {:invalid, reason} ->
        # A broken signature is evidence against the relayed BYTES, so they are never stored, whatever the trust mode says. But refusing outright also throws away a post the origin is happy to serve, and a relay that reserialised the document is a likelier cause than an attack: our own normalising ingest would do exactly that if we forwarded. So ask the origin, and refuse only if it cannot answer.
        # Mastodon reaches the same place from the other direction: it discards a failed signature and lets its `Announce` handling re-fetch the object by id.
        refetch_instead_of_relayed(inner_activity, reason, opts)

      {:none, reason} ->
        # most relayed activities carry no signature (Lemmy, PieFed, NodeBB), so this is no news
        debug(reason, "relayed activity handled as unsigned")
        maybe_refetch_relayed_activity(inner_activity, opts)
    end
  end

  # An object integrity proof (FEP-8b32) first, then a legacy LD signature. Either one means the origin made this, so the relay could not have altered or invented it; and, unlike a refetch, it still works for what the origin no longer has (a deletion).
  defp relayed_authenticity(activity, opts) do
    case proof_check(activity, opts) do
      # none to go by, so on to the LD signature
      {:none, proof_reason} ->
        case signature_check(activity) do
          {:none, signature_reason} ->
            {:none, [proof: proof_reason, signature: signature_reason]}

          checked ->
            checked
        end

      checked ->
        checked
    end
  end

  # A proof that fails is evidence against the copy, as a broken LD signature is; one we cannot check is as good as none (FEP-8b32 says to carry on as if it were not there). Which is which is for `IntegrityProofs.check/2` to say.
  defp proof_check(activity, opts) do
    case ActivityPub.Safety.IntegrityProofs.check(activity, relayed_by: opts[:relayed_by]) do
      {:valid, controller} -> {:valid, {:integrity_proof, controller}}
      {:invalid, reason} -> {:invalid, reason}
      {:unverifiable, reason} -> {:none, reason}
      {:none, _no_proof} = none -> none
    end
  end

  defp signature_check(activity) do
    case ActivityPub.Safety.LinkedDataSignatures.verify(activity) do
      {:ok, creator} ->
        # a valid signature from SOMEONE only authenticates this activity if that someone is its actor
        if ActivityPub.Safety.Containment.contain_origin(creator, activity),
          do: {:valid, {:ld_signature, creator}},
          else: {:invalid, :signer_not_actor}

      # the signature holds for part of it only, and the activity is acted on as it is: as if unsigned, but not as broken, as nothing it covers was changed
      {:error, :partially_unsigned} ->
        {:none, :partially_unsigned}

      {:error, :no_signature} ->
        {:none, :no_signature}

      e ->
        {:invalid, e}
    end
  end

  # Only the origin's own copy will do, so unlike `maybe_refetch_relayed_activity/2` this refuses when the fetch fails rather than falling back to the relayed bytes. Fetching goes through `Containment`, so what comes back is the object's host speaking for itself.
  defp refetch_instead_of_relayed(inner_activity, invalid_because, opts) do
    object_id = Object.get_ap_id(inner_activity["object"])

    case Fetcher.fetch_fresh_object_from_id(object_id, opts) do
      {:ok, %{data: authentic}} ->
        info(
          invalid_because,
          "replaced a relayed copy whose signature does not hold with the origin's own: #{object_id}"
        )

        {:ok, Map.put(inner_activity, "object", authentic), fetched_from_origin(inner_activity)}

      cannot_fetch ->
        error(
          cannot_fetch,
          "relayed activity's signature does not hold (#{inspect(invalid_because)}), and its origin would not give us a copy to use instead: #{object_id}"
        )
    end
  end

  # `:trust` takes a relayed activity as it comes from the post's own group (FEP-1b12), but not from just any relayer: a relay of an activity about a post we hold, by an actor that is not in that post's `audience`, is checked against the origin as under `:verify`, or anyone could close, reopen or rewrite someone else's post by wrapping an `Update` of it in an `Announce`
  defp maybe_refetch_relayed_activity(inner_activity, opts) do
    standing =
      relayer_standing(inner_activity, opts[:relayed_by], opts[:relayed_in_container] == true)

    trusting? = relayed_activity_trust() != :verify

    cond do
      trusting? and standing == :group ->
        {:ok, inner_activity, {nil, nil}}

      # a post we do not hold, from a relayer that is not known to be its group: the `Create` is kept with the post's id only, and nothing is stored under that id. The adapter fetches the post from its origin when it needs it, and stores it only if the origin serves it
      trusting? and standing == :unheld_not_group ->
        {:ok, Map.put(inner_activity, "object", Object.get_ap_id(inner_activity["object"])),
         {nil, nil}}

      true ->
        verify_relayed_against_origin(inner_activity, standing == :group, opts)
    end
  end

  # a `Lock`, `Delete`, `Like`, `Undo`… from a relayer that is not the post's group: the post refetched proves only the post, so it is the activity that is fetched, by its own id, and refused if its origin won't give it
  defp verify_relayed_against_origin(
         %{"type" => type, "id" => activity_id},
         false = _its_group?,
         opts
       )
       when type not in ["Create", "Update"] and is_binary(activity_id) do
    case Fetcher.fetch_remote_object_from_id(activity_id, opts) do
      {:ok, %{"id" => ^activity_id, "type" => ^type} = authentic} ->
        debug(activity_id, "relayed activity fetched from its origin")
        {:ok, authentic, {nil, nil}}

      # its origin doesn't have it, or has something else there, which a retry won't change. Always so for a Mastodon `Like`, whose id is the liker's with a `#likes/…` added, so one relayed by the author of the liked post (as Hubzilla does) can't be confirmed, and stays uncounted here
      unconfirmed when unconfirmed == {:error, :not_found} or elem(unconfirmed, 0) == :ok ->
        msg =
          "a relayed #{type} from a relayer that is not the post's group, which its origin would not confirm"

        warn(unconfirmed, msg)
        {:cancel, msg}

      # it couldn't be asked, or refused to answer: given as it is, for the job to retry or cancel by what it is (`ActivityPub.Federator.Worker`)
      cannot_fetch ->
        error(cannot_fetch, "could not ask its origin to confirm a relayed #{type}")
        cannot_fetch
    end
  end

  defp verify_relayed_against_origin(inner_activity, its_group?, opts) do
    object_id = Object.get_ap_id(inner_activity["object"])

    case Fetcher.fetch_fresh_object_from_id(object_id, opts) do
      {:ok, %{data: authentic}} ->
        debug(object_id, "relayed activity verified against its origin")

        {:ok, Map.put(inner_activity, "object", authentic), fetched_from_origin(inner_activity)}

      {:error, :not_found} ->
        error(
          object_id,
          "the origin does not have this object, so the relayed copy cannot be trusted"
        )

      cannot_verify when its_group? ->
        # eg 401 (`:needs_login`): declining to answer US says nothing about whether the object exists, which is precisely the case 1b12 exists for, from the post's own group
        debug(cannot_verify, "could not verify relayed activity, accepting the relayed copy")
        {:ok, inner_activity, {nil, nil}}

      cannot_verify ->
        # from anyone else, the relayed copy is all there would be to go on
        error(
          cannot_verify,
          "could not verify an activity relayed by an actor that is not the post's group"
        )
    end
  end

  # whether the relayer is the group the post is in:
  # * a post we HOLD: the relayer is named in the `audience` of our copy (what the relay writes into the activity proves nothing, as it can name itself): `:group`, else `:not_group`
  # * a `Create` or an `Update` of a post we do not hold (an `Update` would otherwise make the post, under its id, from the relayer's word alone): `:group` only when the relayer is a Group (as we have it cached), named in the `audience` of the post it carries, and followed by an actor of ours, which is a group we chose to join. Anybody else (an ordinary actor, or a group nobody here follows, which anyone can run) is `:unheld_not_group`: what it says about the post is its own word. The checks run from the cheapest, and the one query comes last: no fetch, no list loaded
  # * any other relayed activity about a post we do not hold: `:group`, as before (the 1b12 trade-off)
  # * a `Block` with a `target`: a moderation action of that group, not about a post, so `:group` only when the relayer is the `target`, whether or not we hold whoever is blocked. Whether whoever blocked moderates the group is for the adapter to check
  # * an `Undo` of such a `Block`, whether the `Undo` carries it or names it by id: the same, or anyone could lift a group's ban. The `target` is the one of the copy we hold, and only that of the carried `Block` when we don't hold it
  # * an `Undo` of something we do not hold that is a `Block` with no `target` (a person's own block is no group's action), or that is named by its id alone (which doesn't say what is undone): `:not_group`, so the origin is asked for the `Undo` itself. The limitation: a real relayed `Undo` by id of something we don't hold (eg. a pruned like) is dropped when its origin doesn't serve it
  # `container?`: the relayer added the activity to its own container (FEP-171b), which is how that family names its group, in place of the `audience` of the post
  defp relayer_standing(%{"type" => "Block", "target" => target}, relayer, _container?)
       when not is_nil(target),
       do: if(relayer_among?(relayer, target), do: :group, else: :not_group)

  defp relayer_standing(inner_activity, relayer, container?) do
    case Object.get_cached(ap_id: Object.get_ap_id(inner_activity["object"])) do
      {:ok, %Object{data: stored}} ->
        if relayer_among?(relayer, groups_of_held(inner_activity, stored)),
          do: :group,
          else: :not_group

      _ ->
        case inner_activity do
          %{"type" => "Undo", "object" => %{"type" => "Block", "target" => target}}
          when not is_nil(target) ->
            if relayer_among?(relayer, target), do: :group, else: :not_group

          %{"type" => "Undo", "object" => %{"type" => "Block"}} ->
            :not_group

          %{"type" => "Undo", "object" => undone_id} when is_binary(undone_id) ->
            :not_group

          %{"type" => type, "object" => %{"id" => id} = embedded}
          when type in ["Create", "Update"] and is_binary(id) ->
            if followed_group_naming_in_audience?(relayer, embedded, container?),
              do: :group,
              else: :unheld_not_group

          _ ->
            :group
        end
    end
  end

  # the group(s) whose relay counts for an activity about something we hold
  defp groups_of_held(%{"type" => "Undo"}, %{"type" => "Block", "target" => target})
       when not is_nil(target),
       do: target

  defp groups_of_held(_inner_activity, stored), do: stored["audience"]

  defp relayer_among?(relayer, groups),
    do: is_binary(relayer) and relayer in Enum.map(List.wrap(groups), &Object.get_ap_id/1)

  defp followed_group_naming_in_audience?(relayer, embedded, container?)
       when is_binary(relayer) do
    (container? or relayer in Enum.map(List.wrap(embedded["audience"]), &Object.get_ap_id/1)) and
      match?({:ok, %Actor{data: %{"type" => "Group"}}}, Actor.get_cached(ap_id: relayer)) and
      Object.accepted_local_follow?(relayer)
  end

  defp followed_group_naming_in_audience?(_relayer, _embedded, _container?), do: false

  # what we fetched ourselves from the origin is the origin speaking, so it is the actor's, as far as the origin vouches for it. But we fetched the OBJECT of the activity: for a `Create` or `Update` that is its content, for a `Lock`, a `Block`, a `Delete` or an `Undo` it is only what the activity is about, and the rest (who acted, why, in which group) is still the relayer's word, so it is not marked as fetched
  defp fetched_from_origin(%{"type" => type} = inner_activity) when type in ["Create", "Update"],
    do: {:fetched, Object.get_ap_id(inner_activity["actor"])}

  defp fetched_from_origin(_inner_activity), do: {nil, nil}

  @doc """
  How far to trust an activity handed to us by a relay (FEP-1b12), set with `config :activity_pub, :incoming_signatures, relayed: :trust | :verify` (formerly `config :activity_pub, :relayed_activity_trust`, still read when that is unset).

  Lemmy, PieFed and NodeBB do NOT sign relayed activities (verified against real captures), so this governs all threadiverse content rather than some edge case.

  `:trust` (the default) takes the relayed copy at face value. This is 1b12 as designed, and what those implementations do themselves: the relay IS the delivery, so it keeps working when the origin won't serve us or has since deleted the object. The cost is that following a group means trusting that group about third parties.

  `:verify` refetches from the origin and stores that copy instead, refusing anything the origin says does not exist. A 404/410 is evidence against the relayed copy, and trusting it would let a forger guarantee acceptance by naming any nonexistent URL on the victim's host. An origin declining to answer us (401/403) is the one trusted failure, since it says nothing about whether the object exists.

  **Neither mode applies when the relayed activity carries a signature that FAILS to verify.** Those bytes are never stored: a broken signature is evidence against them. But the activity is not dropped either, since refusing outright loses a post the origin may be glad to serve, and the likeliest cause is a relay that reserialised the document rather than an attack — our own normalising ingest would do the same if we forwarded. So that case always refetches from the origin, and refuses only if the origin cannot answer at all.
  """
  def relayed_activity_trust do
    Config.get([:incoming_signatures, :relayed]) || Config.get(:relayed_activity_trust, :trust)
  end

  def handle_incoming(
        %{
          "type" => "Announce",
          "object" => object_id,
          "actor" => _actor
        } = data,
        opts
      ) do
    info("Handle incoming boost")

    # before `object_normalize_and_maybe_fetch/2`, which may go to the network
    with false <- duplicate_announce?(data, Object.get_ap_id(object_id), opts),
         actor <- Object.actor_from_data(data),
         {:ok, actor} <- Actor.get_cached_or_fetch(ap_id: actor),
         {:ok, object} <- object_normalize_and_maybe_fetch(object_id, opts),
         public <- Utils.public?(data, object),
         {:ok, activity} <-
           ActivityPub.announce(
             %{
               activity_id: data["id"],
               actor: actor,
               object: object,
               local: local?(opts),
               public: public
             },
             as_received(opts, data)
           ) do
      {:ok, activity}
    else
      true -> {:ok, :duplicate}
      e -> error(e)
    end
  end

  def handle_incoming(
        %{
          "type" => "Update",
          "object" => %{"type" => type, "id" => update_actor_id} = update_actor_data,
          "actor" => actor_id
        },
        opts
      )
      when is_in(type, :supported_actor_types) and actor_id == update_actor_id do
    # TODO: should a Person be able to update a Group or the like?

    debug(actor_id, "update an Actor")
    debug(opts, "opts")

    # the document it carries is applied only when the actor itself vouched for it; otherwise it is not even passed on, and the actor is refetched from its origin
    vouched_by = actor_update_vouched_by(update_actor_data, actor_id, opts)

    with {:ok, actor} <-
           Actor.update_actor(
             actor_id,
             if(opts[:local] || vouched_by, do: update_actor_data),
             !(opts[:already_fetched] || vouched_by),
             opts[:local] || false,
             vouched_by || :fetched
           ) do
      # Skip all of that because it's handled elsewhere after fetching
      #  {:ok, actor} <- Actor.get_cached(ap_id: actor_id),
      #  {:ok, _} <- Actor.set_cache(actor) do
      # TODO: do we need to register an Update activity for this?
      # ActivityPub.update(%{
      #   id: data["id"],
      #   local: local?(opts),
      #   to: data["to"] || [],
      #   cc: data["cc"] || [],
      #   object: actor.data, # NOTE: we use the data from update_actor which was re-fetched from the source
      #   actor: actor
      # }, opts)
      {:ok, actor}
    else
      {:error, e} ->
        error(e)

      e ->
        error(e, "Could not update actor")
    end
  end

  # How an actor vouched for the new document its `Update` of itself carries, so it can be applied with no refetch: `:http_signature` when the delivery was signed by the actor itself, or `:integrity_proof`/`:ld_signature` when the document's own signature holds. Both are checked with the key we already hold for the actor (the HTTP signature by the plug before this, the document's by its owner's stored key), never one the new document carries, so an `Update` rotating the key is judged by the old one. `nil` for an actor we do not hold, whose own signature shows only that it was signed by the key it names, so it is fetched from its origin.
  defp actor_update_vouched_by(document, actor_id, opts) do
    with false <- opts[:local] || false,
         {:ok, %Object{data: held}} <- Object.get_cached(ap_id: actor_id) do
      # a signed request stays valid for the signature's window, so one replayed within it carries an older document: also only when provably newer than what we hold
      if opts[:authenticated] == :http_signature and opts[:signed_by] == actor_id do
        if ActivityPub.Safety.newer?(document, held), do: :http_signature
      else
        # anyone holding an older document the actor signed can deliver it again, and it still verifies: so its proof stands for it only when it is provably newer than what we hold, else the actor is fetched from its origin
        with {:ok, by_signature} <- ActivityPub.Safety.author_signature(document),
             true <- ActivityPub.Safety.newer?(document, held) do
          by_signature
        else
          _ -> nil
        end
      end
    else
      _ -> nil
    end
  end

  # A group changing a member's role (Mobilizon's `Update` of a `Member`): the `Member` is not an object to edit, as its id is also the id of the `Join` that made it, which another actor sent, so it would be refused as an edit by someone else. Stored as the activity it is and handed to the adapter, which decides whether the actor may say so
  def handle_incoming(
        %{"type" => "Update", "object" => %{"type" => "Member"} = member} = data,
        opts
      ) do
    # the `Member` is kept inline under an id of this `Update`'s own, since storing it under its own would find the `Join` that made it and drop the new role
    data
    |> Map.put("object", Map.put(member, "id", "#{data["id"]}#member"))
    |> maybe_handle_other_activity(opts)
  end

  def handle_incoming(
        %{
          "type" => "Update",
          "object" => object_id
        } = data,
        opts
      )
      when is_binary(object_id) do
    with {:ok, %{data: object_data} = _object} <-
           object_normalize_and_maybe_fetch(object_id, Keyword.put(opts, :already_fetched, false))
           |> debug("normalised object for update") do
      handle_incoming(
        Map.put(data, "object", object_data),
        opts
      )
    end
  end

  def handle_incoming(
        %{
          "type" => "Update",
          "object" => %{"id" => object_id} = object,
          "actor" => actor
        } = data,
        opts
      ) do
    info("Handle incoming update of an Object")
    debug(object, "incoming update data")

    with {:ok, actor} <- Actor.get_cached(ap_id: actor) |> debug("fetch actor for update"),
         {:object, {:ok, cached_object}} <- {:object, Object.get_cached(ap_id: object_id)},
         true <- can_update?(cached_object, actor, opts) || {:error, :unauthorized},
         :ok <- check_owner_change(cached_object, object, opts),
         # an `Update` is new to us by its id, so an older version of the object can come in a fresh one (its owner's own signed copy, re-sent by anyone): it must not revert an edit. Only a provably older one is refused, as the `Update` itself says the object changed
         true <-
           not ActivityPub.Safety.older?(object, cached_object.data) ||
             {:cancel, "An Update carrying an older version of the object than the one we hold"},
         # a quote is stored as a tag, so an edit that states its tags (Mastodon always does) would drop the quote if its own weren't made one, as `fix_object/2` does for a `Create`
         object = object |> fix_quote(opts) |> drop_stale_signatures(object),
         # after the checks, so an `Update` that is refused leaves nothing behind
         object = ingest_nested_objects(object, data, opts) do
      ActivityPub.update(
        %{
          local: local?(opts),
          to: data["to"] || [],
          cc: data["cc"] || [],
          object: object,
          actor: actor,
          # the post keeps the date it was first published, when the author's copy names none
          published: cached_object.data["published"]
        },
        as_received(opts, data)
      )
    else
      {:object, {:error, :not_found}} ->
        if local?(opts) do
          # C2S: object must exist to update it
          {:error, :not_found}
        else
          # S2S: pass to the adapter, which may still hold what we pruned, and otherwise makes it once (`Bonfire.Federate.ActivityPub.Incoming`, by its AP id)
          update_of_unheld_object(data, opts)
        end

      {:error, :not_found} ->
        if local?(opts) do
          # C2S: object must exist to update it
          {:error, :not_found}
        else
          # S2S: pass to adapter in case it was pruned from AP db
          update_of_unheld_object(data, opts)
        end

      {:error, :unauthorized} ->
        {:error, :unauthorized}

      # refused for good (eg. it carries an older version than ours): a retry would carry the same, so the worker cancels it
      {:cancel, _} = cancel ->
        cancel

      {:error, e} ->
        error(e)

      e ->
        error(e, "Could not update object")
    end
  end

  def handle_incoming(
        %{
          "type" => "QuoteRequest",
          "object" => object_id,
          "actor" => _actor
        } = data,
        opts
      ) do
    debug("Handle incoming quote request")

    with actor <- Object.actor_from_data(data),
         {:ok, actor} <- Actor.get_cached_or_fetch(ap_id: actor),
         {:ok, object} <- object_normalize_and_maybe_fetch(object_id, opts),
         {:ok, instrument} <-
           object_normalize_and_maybe_fetch(
             data["instrument"],
             Keyword.put(opts, :already_fetched, false)
           ),
         {:ok, activity} <-
           ActivityPub.quote_request(
             %{
               actor: actor,
               object: object,
               instrument: instrument,
               activity_id: data["id"],
               local: local?(opts)
             },
             opts
           )
           |> debug("processed/saved incoming quote request") do
      {:ok, activity}
    else
      # without a label, which `error/2` would return instead of the reason: the worker needs it to know whether to cancel (eg. `:already_exists`, when it is delivered again) or retry (eg. a fetch that timed out)
      e -> error(e)
    end
  end

  def handle_incoming(
        %{
          "type" => "Block",
          "object" => blocked,
          "actor" => blocker
        } = data,
        opts
      ) do
    info("Handle incoming block")

    if local?(opts) do
      # C2S: Local user is blocking someone
      # - Blocker must be a local actor (already authenticated)
      # - Blocked can be anyone (local or remote)
      handle_local_block(data, blocker, blocked, opts)
    else
      # S2S: Remote user is blocking our local user
      # - Blocker must be remote (we received this from federation)
      # - Blocked must be local (otherwise why tell us?)
      handle_remote_block(data, blocker, blocked, opts)
    end
  end

  def handle_incoming(
        %{
          "type" => "Delete",
          "object" => object
          # "actor" => _actor
        } = data,
        opts
      ) do
    info("Handle incoming deletion")

    object_id = Object.get_ap_id(object)

    if local?(opts) do
      # C2S: Local user is deleting their own object
      # Skip remote verification - we trust the authenticated local user
      handle_local_delete(data, object_id, opts)
    else
      # S2S: Remote user sent us a Delete activity
      # Verify the object is actually deleted at the source
      handle_remote_delete(data, object, object_id, opts)
    end
  end

  def handle_incoming(
        %{
          "type" => "Undo",
          "object" => %{"type" => "Announce", "object" => object_id},
          "actor" => _actor
        } = data,
        opts
      ) do
    info("Handle incoming unboost")

    with actor <- Object.actor_from_data(data),
         {:ok, actor} <- Actor.get_cached(ap_id: actor),
         # TODO: undoing a boost of an object we don't hold has nothing to undo, so it could be dropped without fetching the object
         {:ok, object} <- undone_object(object_id, opts),
         {:ok, activity} <-
           ActivityPub.unannounce(
             %{
               actor: actor,
               object: object,
               activity_id: data["id"],
               local: local?(opts)
             },
             as_received(opts, data)
           ) do
      {:ok, activity}
    else
      e -> error(e)
    end
  end

  def handle_incoming(
        %{
          "type" => "Undo",
          "object" => %{"type" => "Like", "object" => object_id},
          "actor" => _actor
        } = data,
        opts
      ) do
    info("Handle incoming unlike")

    with actor <- Object.actor_from_data(data),
         {:ok, actor} <- Actor.get_cached(ap_id: actor),
         # TODO: undoing a Like of an object we don't hold has nothing to undo, so it could be dropped without fetching the object
         {:ok, object} <- undone_object(object_id, opts),
         {:ok, activity} <-
           ActivityPub.unlike(
             %{
               actor: actor,
               object: object,
               activity_id: data["id"],
               local: local?(opts)
             },
             as_received(opts, data)
           ) do
      {:ok, activity}
    else
      e -> error(e)
    end
  end

  def handle_incoming(
        %{
          "type" => "Undo",
          "object" => %{"type" => "Follow", "object" => followed},
          "actor" => follower
        } = data,
        opts
      ) do
    info("Handle incoming unfollow")

    with {:ok, follower} <- Actor.get_cached(ap_id: follower),
         {:ok, followed} <- Actor.get_cached(ap_id: followed) do
      ActivityPub.unfollow(
        %{
          actor: follower,
          object: followed,
          activity_id: data["id"],
          local: local?(opts)
        },
        as_received(opts, data)
      )
    else
      e -> error(e)
    end
  end

  # undoing a `Block` made on behalf of a `target` (see `handle_remote_block/4`), whoever was blocked
  def handle_incoming(
        %{
          "type" => "Undo",
          "object" => %{"type" => "Block", "object" => blocked, "target" => target},
          "actor" => blocker
        } = data,
        opts
      )
      when is_binary(target) do
    info("Handle incoming unblock on behalf of #{target}")

    with {:ok, blocked} <- Actor.get_cached_or_fetch(ap_id: blocked),
         {:ok, blocker} <- Actor.get_cached(ap_id: blocker),
         {:ok, activity} <-
           ActivityPub.unblock(
             %{
               actor: blocker,
               object: blocked,
               target: target,
               activity_id: data["id"],
               local: local?(opts)
             },
             as_received(opts, data)
           ) do
      {:ok, activity}
    else
      e -> error(e)
    end
  end

  def handle_incoming(
        %{
          "type" => "Undo",
          "object" => %{"type" => "Block", "object" => blocked},
          "actor" => blocker
        } = data,
        opts
      ) do
    info("Handle incoming unblock")

    with {:ok, %{local: true} = blocked} <-
           Actor.get_cached(ap_id: blocked),
         {:ok, blocker} <- Actor.get_cached(ap_id: blocker),
         {:ok, activity} <-
           ActivityPub.unblock(
             %{
               actor: blocker,
               object: blocked,
               activity_id: data["id"],
               local: local?(opts)
             },
             as_received(opts, data)
           ) do
      {:ok, activity}
    else
      # a block of someone from another instance is no business of ours, and retrying will not make it one
      {:ok, %{local: false}} ->
        {:cancel,
         "The Undo of a Block of someone who is not ours, so there is nothing for us to undo"}

      e ->
        error(e)
    end
  end

  # restoring an actor a `Delete` took away, eg. a Lemmy community (or one of our groups) deleted and restored at its origin, as `Undo{Delete}`. Believed only once its origin serves the actor again, as a deletion is only believed once the origin stops serving the object (`handle_remote_delete/4`). The adapter restores its local copy first: a refresh alone would find no copy to update and create a second one
  def handle_incoming(
        %{
          "type" => "Undo",
          "object" => %{"type" => "Delete", "object" => deleted}
        } = _data,
        _opts
      ) do
    info("Handle incoming undo of a deletion")

    object_id = Object.get_ap_id(deleted)

    # only a deletion we received can be taken back: the origin serving the actor says nothing about who archived our copy, and an admin here may have
    with {:deleted, %Object{local: false}} <-
           {:deleted, Object.get_activity_for_object_ap_id(object_id, "Delete")},
         # the document must be the actor itself: an origin can answer an address with another actor's document
         {:ok, %{"type" => type, "id" => ^object_id}} when is_in(type, :supported_actor_types) <-
           Fetcher.fetch_remote_object_from_id(object_id) |> debug("served again?"),
         {:ok, _} <- Adapter.call_or(:undelete_remote_actor, [object_id], {:ok, nil}),
         # TODO: this fetches the actor from its origin a second time (`update_actor/3` with `true` fetches it fresh): pass the document fetched above instead
         {:ok, actor} <- Actor.update_actor(object_id, nil, true) do
      {:ok, actor}
    else
      # neither changes by trying again, so the job is cancelled with what it says
      {:deleted, _} ->
        warn(object_id, "Not the Undo of a Delete of this actor that we received")
        {:cancel, "Not the Undo of a Delete that we received of this actor: #{object_id}"}

      {:ok, %{"type" => _}} ->
        warn(object_id, "The origin does not serve this actor at its address")

        {:cancel,
         "The origin does not serve this actor at its address, so the Undo of its Delete was not believed: #{object_id}"}

      e ->
        error(e, "Could not handle an incoming Undo of a Delete")
    end
  end

  # FEP-400e: adding/removing an object to/from a collection (e.g. keyPackages per MLS-over-AP).
  # Explicit clause so the side-effect runs regardless of the `handle_unknown_activities` flag.
  # TODO: FEP-400e — on an accepted Add to a local collection, fan out the Add to the owner's followers
  # TODO: FEP-2931 — consume/produce `context` as a Collection
  def handle_incoming(
        %{"type" => type, "object" => object, "target" => target} = data,
        opts
      )
      when type in ["Add", "Remove"] do
    handle_collection_add_remove(data, type, object, target, opts)
  end

  def handle_incoming(
        %{
          "type" => "Move",
          "actor" => origin_actor,
          "object" => origin_actor,
          "target" => target_actor
        } = data,
        opts
      ) do
    with {:ok, %{} = origin_user} <- Actor.get_cached(ap_id: origin_actor),
         {:ok, %{} = target_user} <- Actor.get_cached_or_fetch(ap_id: target_actor) do
      ActivityPub.move(origin_user, target_user, local?(opts), false, as_received(opts, data))
    else
      e -> error(e)
    end
  end

  def handle_incoming(
        %{"type" => "Tombstone"} = object,
        opts
      ) do
    handle_incoming(
      %{
        "type" => "Delete",
        "object" => object
      },
      opts
    )
  end

  # Activity types nothing models (eg. PeerTube `View`): skipped before they are stored, since a repeated one would hit the unique index on its id and be retried
  def handle_incoming(%{"type" => type}, _opts) when is_in(type, :skip_activity_types) do
    info(type, "ActivityPub - activity type we do not model, skipping without storing it")

    {:ok, :skip}
  end

  # Handle other activity types (and their object)
  def handle_incoming(%{"type" => type} = data, opts)
      when is_in(type, :all_supported_activity_types) do
    info(
      type,
      "ActivityPub - some other Activity or Intransitive type - store it and pass to adapter..."
    )

    maybe_handle_other_activity(data, opts)
  end

  def handle_incoming(%{"type" => type} = data, opts)
      when is_in(type, :supported_actor_types) or is_in(type, ["Author"]) do
    info(type, "Save actor or collection without an activity")

    ActivityPub.Actor.create_or_update_actor_from_object(data, opts)
  end

  def handle_incoming(%{"type" => type} = data, _opts)
      when is_in(type, :collection_types) do
    debug(type, "don't store Collections")

    # with {:ok, data} <- Object.prepare_data(data) do
    {:ok, data}
    # end
  end

  def handle_incoming(%{"type" => type, "object" => [_ | _] = objects} = data, opts) do
    info(type, "Handle each object of a seemingly unknown activity type")
    handle_each_object(data, objects, opts)
  end

  def handle_incoming(%{"type" => type, "object" => _} = data, opts) do
    info(type, "Save a seemingly unknown activity type")
    maybe_handle_other_activity(data, opts)
  end

  def handle_incoming(%{"id" => id} = data, opts) do
    info("Wrapping standalone non-actor and non-activity object in a Create activity?")
    # FIXME: do we actually want to do this?
    # debug(data)

    handle_incoming(
      %{
        "type" => "Create",
        "to" => data["to"],
        "cc" => data["cc"],
        "actor" => Object.actor_from_data(data),
        "object" => data,
        "id" => "#{id}#virtual_create_activity"
      }
      |> debug("generated activity"),
      opts
    )
  end

  def handle_incoming(%{"links" => _} = data, opts) do
    # maybe be webfinger
    {:ok, fingered} = ActivityPub.Federator.WebFinger.webfinger_from_json(data)

    Fetcher.fetch_object_from_id(
      fingered["id"],
      opts |> Keyword.put(:triggered_by, "handle_incoming:links")
    )
  end

  defp local?(opts), do: Keyword.get(opts, :local, false)

  # The id a document with none is handled under (see the clause of `handle_incoming/2` that calls this): ours is minted as always; one from elsewhere is named after its `url`, else its sender, and only when it has neither is it minted here as before.
  defp with_derived_id(data, true = _local?),
    do: Map.put(data, "id", Utils.generate_object_id())

  defp with_derived_id(data, _local?) do
    id =
      case data do
        %{"url" => url} when is_binary(url) ->
          url

        _ ->
          case Enum.find_value(
                 List.wrap(data["actor"]) ++ List.wrap(data["attributedTo"]),
                 &Object.get_ap_id/1
               ) do
            owner when is_binary(owner) -> Utils.derived_id(owner, data)
            _ -> Utils.generate_object_id()
          end
      end

    data
    |> Map.put("id", id)
    |> with_derived_object_id()
  end

  # The object of an Accept or Reject is the activity it answers, not a new one: it is never stored, and with no id it is matched by its actor and who it was sent to (see `Object.get_follow_activity/3`), which an id made up here would prevent
  defp with_derived_object_id(%{"type" => type} = data) when type in ["Accept", "Reject"],
    do: data

  defp with_derived_object_id(%{"id" => activity_id, "object" => %{"type" => _} = object} = data)
       when not is_map_key(object, "id") do
    object_id =
      case object do
        %{"url" => url} when is_binary(url) -> url
        _ -> Utils.derived_id(activity_id, object)
      end

    Map.put(data, "object", Map.put(object, "id", object_id))
  end

  defp with_derived_object_id(data), do: data

  # an activity as its author sent it, from another instance or from a client of ours (C2S), is stored as sent (the builder in `ActivityPub` reads `incoming_activity:`); one we make is built. A C2S one has its ids and its actor set by `ActivityPub.C2S` before it gets here
  defp as_received(opts, data) do
    if local?(opts) and !opts[:from_c2s],
      do: opts,
      else: Keyword.put(opts, :incoming_activity, data)
  end

  # FEP-400e: the activity `actor` must own the `target` collection.
  defp validate_collection_authority(actor, target) do
    owner = ActivityPub.collection_owner_ap_id(target)

    if is_binary(owner) and owner == Utils.ap_id(actor), do: :ok, else: {:error, :forbidden}
  end

  def maybe_handle_other_activity(data, opts) do
    # Process nested objects for all activity types
    with {:ok, activity} <-
           fix_other_object(data, opts)
           |> Object.insert(local?(opts), nil, opts),
         true <-
           Map.get(
             Application.get_env(:activity_pub, :instance, %{}) |> Map.new(),
             :handle_unknown_activities
           ) || {:ok, activity},
         {:ok, adapter_object} <- Adapter.maybe_handle_activity(activity, opts),
         activity <- Map.put(activity, :pointer, adapter_object) do
      {:ok, activity}
    end
  end

  @doc """
  Handles an activity whose `object` is an ARRAY, by treating it as one activity per element.

  AS2 allows an array `object` on any activity, and the fan-out is the same every time, so it is written once here instead of per type. It also serves activities we produce locally (C2S clients may post one activity naming several objects), since those reach the same `handle_incoming/2`.

  **Opt in per activity type, deliberately: for some types a list is ONE activity ABOUT several objects, not several activities.** `Flag` is the standing example — Mastodon reports an account together with the offending statuses in a single report, and fanning that out would turn one report into several, each losing the others as context. So a clause calls this when per-element semantics hold, rather than a generic clause claiming every list.

  Each element needs its own activity id: a batch arrives under ONE outer `id`, and reusing it makes every element after the first a duplicate of the first. The suffix is derived from the element's own id, so a redelivery derives the same ids rather than positional ones.

  One bad element does not discard the rest: what arrived is kept and what failed is logged. A batch where nothing could be handled is still an error.
  """
  # Each element may fetch and store, so one delivery could otherwise make any number of fetches and rows: a batch is capped by what the instance takes of any collection (`[:instance, :federation_incoming_max_items]`, as `Fetcher` reads it), the first ones handled and the rest dropped, and a batch inside a batch goes only as deep as incoming threads may (`Fetcher.allowed_recursion?/1`)
  def handle_each_object(data, objects, opts) when is_list(objects) do
    depth = opts[:batch_depth] || 0

    if Fetcher.allowed_recursion?(depth) do
      max_items = Config.get([:instance, :federation_incoming_max_items]) || 5

      if length(objects) > max_items,
        do:
          warn(
            fn -> length(objects) - max_items end,
            "a batched activity with more objects than are taken of a collection, dropping the rest"
          )

      objects
      |> Enum.take(max_items)
      |> handle_each_object_upto(data, Keyword.put(opts, :batch_depth, depth + 1))
    else
      {:cancel, "a batch nested deeper than incoming threads may go"}
    end
  end

  defp handle_each_object_upto(objects, data, opts) do
    objects
    |> Enum.map(fn object ->
      data
      |> Map.put("object", object)
      |> put_per_object_id(object)
      |> handle_incoming(opts)
    end)
    |> Enum.split_with(&match?({:ok, _}, &1))
    |> case do
      {[], failed} ->
        error(failed, "no activity in the batch could be handled")

      {[{:ok, first} | _], []} ->
        {:ok, first}

      {[{:ok, first} | _], failed} ->
        warn(failed, "some activities in the batch could not be handled, keeping the rest")
        {:ok, first}
    end
  end

  defp put_per_object_id(%{"id" => id} = data, object) when is_binary(id) do
    case Object.get_ap_id(object) do
      object_id when is_binary(object_id) ->
        Map.put(data, "id", "#{id}##{URI.encode_www_form(object_id)}")

      _ ->
        data
    end
  end

  # a batch with no id: each element is then given one derived from it (`with_derived_id/2`)
  defp put_per_object_id(data, _object), do: data

  # A copy of the object came with the activity (a like or boost of a post we do not hold): one whose own proof or LD signature, by its author, holds is as good as the post fetched from its origin, so it is stored from the copy (marked as vouched for by that signature, kept as it arrived) and nothing is fetched. Any other copy is not trusted, and the object is found or fetched by its id.
  # The object an incoming `Undo` of a `Like` or `Announce` is about. The lib only needs its id (`unlike/2`, `unannounce/2`), and the adapter, which holds the like or boost, finds the object by that id when it applies the `Undo` (for Bonfire through its `Peered` canonical URI). So when the object has no row here and its origin does not serve it (`ActivityPub.Pruner` deleted the row, and the origin is gone), the `Undo` carries on with the id alone instead of being dropped.
  # Limitation: only for an incoming `Undo`; a local one with no row for the object is refused as before. Authorization is unchanged: the actor is the verified actor of the `Undo`.
  defp undone_object(object_id, opts) do
    case object_normalize_and_maybe_fetch(object_id, opts) do
      {:ok, object} ->
        {:ok, object}

      error ->
        ap_id = Object.get_ap_id(object_id)

        if not local?(opts) and is_binary(ap_id) do
          warn(ap_id, "the undone object is not held or served, so the Undo goes by its id alone")
          {:ok, %Object{data: %{"id" => ap_id}}}
        else
          error
        end
    end
  end

  defp object_normalize_and_maybe_fetch(%{"id" => id} = copy, opts) when is_binary(id) do
    with nil <- Object.normalize(id, false),
         {:ok, copy_opts} <- ActivityPub.Safety.with_author_signature(opts, copy),
         true <- copy_opts[:authenticated] in [:integrity_proof, :ld_signature],
         {:ok, owner} <- ActivityPub.Safety.IntegrityProofs.owner(copy),
         {:ok, %Object{} = stored} <-
           handle_incoming(copy, Keyword.put(copy_opts, :signed_by, owner)) do
      # the object, not the virtual `Create` it is stored in, as a fetch returns it
      {:ok, Fetcher.created_object(stored)}
    else
      %Object{} = held -> {:ok, held}
      _not_vouched_for -> object_normalize_and_maybe_fetch(id, opts)
    end
  end

  defp object_normalize_and_maybe_fetch(id, opts) do
    fetch? = opts[:already_fetched] != id and Fetcher.allowed_recursion?(opts[:depth])

    case Object.normalize(id, false) do
      %{} = object ->
        {:ok, object}

      _ when fetch? ->
        case Object.get_ap_id(id) do
          ap_id when is_binary(ap_id) -> fetch_unheld(ap_id, opts)
          _ -> {:error, :not_found}
        end

      _ ->
        warn(id, "no such object found")
        {:error, :not_found}
    end
  end

  # What the fetch says is what the job reports: gone from its origin is `:not_found` (cancelled), no answer or a 5xx is the fetch's own error (retried). `Object.normalize/2` gives `nil` for all of them.
  # Signed as a local actor the activity is addressed to, when there is one (`Utils.local_addressees/1`).
  defp fetch_unheld(id, opts) do
    case Fetcher.fetch_object_from_id(id,
           triggered_by: "Object.normalize",
           addressed_to: opts[:addressed_to]
         ) do
      {:ok, object} when not is_nil(object) and object != false ->
        {:ok, object}

      {:error, :not_found} ->
        warn(id, "no such object found (and its origin does not serve it)")
        {:error, :not_found}

      # an id of ours that we do not hold
      {:error, :is_local} ->
        warn(id, "no such local object found")
        {:error, :not_found}

      {:error, _} = error ->
        warn(id, "could not fetch the object")
        error

      other ->
        error(other, "Could not fetch the object")
    end
  end

  # not used: fetching an `Update`'s object we have no AP row for treated a pruned object as never seen, and an adapter that still holds it (the post) lost the edit. The adapter, which knows what it holds, finds it or makes it once instead (`Bonfire.Federate.ActivityPub.Incoming`)
  # defp update_of_object_not_held(object_id, opts) do
  #   info(object_id, "an Update of an object we do not hold: fetch and store it from its origin")
  #   Fetcher.fetch_object_from_id(object_id, Keyword.put(opts, :triggered_by, "update_of_object_not_held"))
  # end

  # An `Update` of an object we hold nothing of goes to the adapter, which makes the object when it holds nothing either (PeerTube sends the `Update` of a video before its `Create`). Nothing else looks at the id of an object embedded in an `Update` (FEP-fe34 does for a `Create`, `check_embedded_origin/2`), so it has to be one the sender can speak for: otherwise whoever sends one takes the id of a post on another server before we ever hear of the real one, and what the real one says is refused as already held. Judged against the SENDER's origin, not the object's `attributedTo`, which the sender writes, and which may name several owners.
  defp update_of_unheld_object(data, opts) do
    object_id = Object.get_ap_id(data["object"])
    actor_id = Object.actor_id_from_data(data)

    if is_binary(object_id) and is_binary(actor_id) and
         ActivityPub.Safety.Containment.contain_origin(object_id, %{"actor" => actor_id}) do
      handle_activity_with_pruned_object(data, "Update", opts)
    else
      error(
        object_id,
        "Not handing on an Update of an object we do not hold whose id is not on its sender's origin"
      )
    end
  end

  # Helper function to handle activities when objects are pruned from AP cache
  defp handle_activity_with_pruned_object(data, activity_type, opts) do
    object_id = Object.get_ap_id(data["object"])

    info(
      object_id,
      "Object is not cached in AP db - still pass to adapter in case it was pruned from AP db for #{activity_type}"
    )

    Adapter.maybe_handle_activity(%Object{data: data, local: local?(opts), public: true}, opts)
  end

  defp store_and_hand_to_adapter(data, opts) do
    with {:ok, activity} <-
           fix_other_object(data, opts) |> Object.insert(local?(opts), nil, opts),
         {:ok, adapter_object} <- Adapter.maybe_handle_activity(activity, opts) do
      {:ok, Map.put(activity, :pointer, adapter_object)}
    end
  end

  # Shared so the FEP-171b clause above can hand back an `Add` that turned out not to be a container relay, rather than refusing it: an `Add` into someone else's collection is still an ordinary collection Add.
  defp handle_collection_add_remove(data, type, object, target, opts) do
    info(type, "Handle incoming collection #{type}")

    case ActivityPub.resolve_collection(target) do
      {:store, _collection} ->
        # a collection this lib owns (e.g. a local actor's keyPackages): apply real semantics,
        # gated by the FEP-400e authority check
        with actor_ap <- Object.actor_from_data(data),
             {:ok, actor} <- Actor.get_cached(ap_id: actor_ap),
             :ok <- validate_collection_authority(actor, target) do
          # for Add we materialise the member object locally (so the FK resolves); for Remove the
          # object may already be gone, so the ap_id is enough
          member =
            case type do
              "Add" ->
                case object_normalize_and_maybe_fetch(object, opts) do
                  {:ok, %{} = obj} -> obj
                  _ -> Utils.ap_id(object)
                end

              "Remove" ->
                Utils.ap_id(object)
            end

          params = %{
            actor: actor,
            object: member,
            target: target,
            activity_id: data["id"],
            local: local?(opts)
          }

          # The lib owns this collection (GenericCollectionStore handles membership);
          # skip the adapter to avoid it trying to persist the activity as a social post.
          opts = Keyword.put(opts, :skip_adapter, true)

          case type do
            "Add" -> ActivityPub.add(params, as_received(opts, data))
            "Remove" -> ActivityPub.remove(params, as_received(opts, data))
          end
        else
          {:error, :forbidden} = e ->
            warn(data, "Rejected collection #{type}: actor does not own the target collection")
            e

          e ->
            error(e)
        end

      _ ->
        # a foreign collection (e.g. a remote actor's featured/wall): preserve prior generic
        # handling (store + pass to adapter) rather than rejecting.
        # TODO: FEP-400e — snapshot remote appendable collections so local users can read them
        maybe_handle_other_activity(data, opts)
    end
  end

  defp handle_local_delete(data, object_id, opts) do
    # For C2S deletes, verify the actor owns the object
    actor_id = Object.actor_from_data(data)

    with {:ok, cached_object} <- Object.get_cached(ap_id: object_id),
         true <- can_delete?(cached_object, actor_id, opts) || {:error, :unauthorized},
         {:ok, activity} <- ActivityPub.delete(cached_object, true, opts) do
      {:ok, activity}
    else
      {:error, :not_found} ->
        {:error, :not_found}

      {:error, :unauthorized} ->
        {:error, :not_deleted}

      e ->
        error(e, "Could not process C2S delete")
    end
  end

  # Check if the actor can delete the object
  defp can_delete?(object, actor, opts) do
    actor_owns_object?(object, actor) or
      Adapter.call_or(:can_delete?, [opts[:current_actor] || actor, object], false)
  end

  # TODO: shadowed by the clause above, which matches the same args
  # defp can_delete?(_, _, _), do: false

  # FEP-fe34, ownership transfer: a delivered `Update` may change who an object belongs to only when it was authenticated as the current owner and the new owner is on the same origin. Anything else keeps the object where it is.
  defp check_owner_change(%Object{data: stored}, updated, opts) do
    old_owner = stored_owner(stored)
    new_owner = embedded_owner(updated)

    cond do
      !delivered?(opts) or is_nil(new_owner) or new_owner == old_owner ->
        :ok

      # an object may name several owners, as a PeerTube video names its account and its channel, while the copy we hold, normalised, names one: still the same owner when that one is among them
      is_binary(old_owner) and old_owner in owner_ids(updated) ->
        :ok

      is_binary(old_owner) and is_binary(new_owner) and
        opts[:signed_by] == old_owner and
          Utils.origin(new_owner) == Utils.origin(old_owner) ->
        :ok

      true ->
        {:error, :owner_change_not_allowed}
    end
  end

  # Check if the actor can update the object
  defp can_update?(object, actor, opts) do
    actor =
      (opts[:current_actor] ||
         actor)
      |> debug("current_actor")

    debug(object, "object to update")

    actor_owns_object?(object, actor) |> debug("actor_owns_object?") or
      Adapter.call_or(:can_update?, [actor, object], false) |> debug("can_update? via adapter")
  end

  # TODO: shadowed by the clause above, which matches the same args
  # defp can_update?(_, _, _), do: false

  # Shared helper: check if actor owns the object
  defp actor_owns_object?(%Object{data: obj_data}, actor), do: actor_owns_object?(obj_data, actor)

  defp actor_owns_object?(obj_data, %{ap_id: actor_id}),
    do: actor_owns_object?(obj_data, actor_id)

  defp actor_owns_object?(obj_data, %{"id" => actor_id}),
    do: actor_owns_object?(obj_data, actor_id)

  defp actor_owns_object?(%{} = obj_data, actor_id) do
    Object.actor_id_from_data(obj_data) == actor_id
  end

  defp actor_owns_object?(_, _), do: false

  # FEP-fe34 lets the owner of an object delete it, so a `Delete` authenticated as that owner needs no word from the origin. Everything else is confirmed with it: an unauthenticated one, one authenticated as somebody else, and the `Delete` of an actor (whose key may be gone, leaving the origin's answer as the only evidence).
  defp confirm_deletion(object, cached_object, data, opts) do
    if deleted_by_authenticated_owner?(cached_object, data, opts) do
      {:ok, nil}
    else
      check_remote_object_deleted(object, opts[:already_fetched])
    end
  end

  defp deleted_by_authenticated_owner?(%Object{data: stored} = cached_object, data, opts) do
    owner = stored_owner(stored)

    delivered?(opts) and is_binary(owner) and not Actor.actor?(cached_object) and
      Object.actor_id_from_data(data) == owner and opts[:signed_by] == owner and
      ActivityPub.Safety.by_signature?(opts[:authenticated])
  end

  defp deleted_by_authenticated_owner?(_cached_object, _data, _opts), do: false

  defp handle_remote_delete(data, object, object_id, opts) do
    with {:ok, cached_object} <- Object.get_cached(ap_id: object_id) |> debug("re-fetched"),
         #  {:actor, false} <- {:actor, Actor.actor?(cached_object) || Actor.actor?(object)},
         {:ok, verified_data} <-
           confirm_deletion(object, cached_object, data, opts) |> debug("re-fetched"),
         verified_object <- Object.normalize(verified_data || object, false) |> debug("normied"),
         {:actor, false, _} <-
           {:actor,
            Actor.actor?(verified_object) || Actor.actor?(verified_data) ||
              Actor.actor?(cached_object), verified_data},
         {:ok, activity} <-
           ActivityPub.delete(
             verified_object || cached_object,
             false,
             Keyword.put(opts, :incoming_activity, data)
           )
           |> debug("deleted!!") do
      {:ok, activity}
    else
      {:error, :not_found} ->
        handle_delete_of_unheld_object(data, object, object_id, opts)

      # a failed fetch of it that is still remembered (`Fetcher.cache_fetch_error/2`) says why it failed: gone from its origin is what `:not_found` is, anything else is as the fetch said
      {:error, {:remote_error, :not_found}} ->
        handle_delete_of_unheld_object(data, object, object_id, opts)

      {:error, {:remote_error, reason}} ->
        {:error, reason}

      {:actor, true, verified_data} ->
        debug("it's an actor!")

        case Actor.get_cached(ap_id: object_id) do
          # Not checked against the activity's actor, since the threadiverse sends the `Delete` of a community from its moderator (the activity's actor is not the deleted object). What authorises it is the origin: we get here only once it answered 410 or with a Tombstone (`confirm_deletion/4`), and an actor is never owner-shortcut (`deleted_by_authenticated_owner?/3`)
          # {:ok, %Actor{data: %{"id" => ^actor}} = actor} ->
          {:ok, %Actor{} = actor} ->
            # suspended at its origin rather than deleted: kept, with the document its origin serves, which the adapter hides until a later one lifts the suspension (`Actor.update_actor/5`)
            if Object.is_suspended?(verified_data),
              do: Actor.update_actor(object_id, verified_data, false),
              else: ActivityPub.delete(actor, false, opts)

          {:error, :not_found} ->
            handle_activity_with_pruned_object(data, "Delete", opts)

          e ->
            error(e, "Error while trying to find actor to delete in AP db")
        end

      {:error, :not_deleted} ->
        cond do
          opts[:local] ->
            {:error, :not_deleted}

          # an actor is never "removed from a group": its origin still serves it, so it stays whatever the sender calls it
          held_actor?(object_id) ->
            error(
              object_id,
              "Could not verify incoming deletion of an actor its origin still serves"
            )

            {:error, :not_deleted}

          # a moderator's REMOVAL, which Lemmy marks with the reason in `summary` ("if summary is present, this is a mod action"): it takes the object out of a community and leaves it in place at its origin, so re-fetching cannot verify it the way it verifies a deletion. Handed to the adapter to judge the moderator's standing and apply it, as for a `Lock`, rather than refused as a forged delete
          # Lemmy's marker, or (from senders that don't set it) an actor who is not the object's author: only its origin can delete an object, and the origin still has it, so someone else's `Delete` can only be a removal
          (is_binary(data["summary"]) and data["summary"] != "") or
              removal_by_someone_else?(data, object_id) ->
            # a removal says nothing about what its object IS: the adapter reads the object we hold, never the sender's word for it (`formerType`, or an embedded copy)
            store_and_hand_to_adapter(
              data |> Map.delete("formerType") |> Map.put("object", object_id),
              opts
            )

          # the origin still has it, so re-fetching again will not change the answer: `:not_deleted` makes the worker cancel the job rather than retry it
          true ->
            error(object_id, "Could not verify incoming deletion")
            {:error, :not_deleted}
        end

      # the same deletion reaching us again (the author's own, then the group's announcement of it): nothing left to do, and an error would only make the sender's job retry
      {:error, :already_deleted} ->
        debug(object_id, "already deleted")
        {:ok, :already_deleted}

      {:error, e} ->
        error(e)

      e ->
        error(e, "Could not handle incoming deletion")
    end
  end

  # A `Delete` of an object with no row here (pruned, while the adapter still holds what it made). Only the origin can say what it is: gone (or a Tombstone) there, and the adapter is handed a Tombstone of our own making; still served, and it is handed the bare id, so it sees an object that exists (and applies the `Delete` only for the object's own author, who needs no word from the origin). Neither an inline Tombstone nor a `formerType` the sender wrote is believed.
  defp handle_delete_of_unheld_object(data, object, object_id, opts) do
    data =
      case check_remote_object_deleted(object, opts[:already_fetched]) do
        {:ok, _} ->
          tombstone =
            %{"id" => object_id, "type" => "Tombstone"}
            |> Utils.maybe_put("formerType", if(is_map(object), do: object["formerType"]))

          Map.put(data, "object", tombstone)

        _ ->
          data |> Map.delete("formerType") |> Map.put("object", object_id)
      end

    handle_activity_with_pruned_object(data, "Delete", opts)
  end

  defp held_actor?(object_id) do
    case Object.get_cached(ap_id: object_id) do
      {:ok, object} -> Actor.actor?(object)
      _ -> false
    end
  end

  defp removal_by_someone_else?(data, object_id) do
    with {:ok, %{data: %{"attributedTo" => _} = stored}} <- Object.get_cached(ap_id: object_id),
         actor when is_binary(actor) <- Object.actor_from_data(data) do
      actor not in stored_owner_ids(stored)
    else
      _ -> false
    end
  end

  defp handle_local_block(data, blocker, blocked, opts) do
    with {:ok, %{local: true} = blocker_actor} <- Actor.get_cached(ap_id: blocker),
         {:ok, blocked_actor} <- Actor.get_cached_or_fetch(ap_id: blocked) do
      ActivityPub.block(
        %{
          actor: blocker_actor,
          object: blocked_actor,
          activity_id: data["id"],
          local: true
        },
        opts
      )
    else
      e -> error(e, "Could not process C2S block")
    end
  end

  # A `Block` with a `target` is made on behalf of that actor, usually a group keeping someone out of it (the threadiverse's way, Lemmy's `block_user.json`). The person blocked may then be anyone, since what makes it ours is the target, and whether the target is a group we follow, and the sender one of its moderators, is the adapter's to decide. It keeps its addressing, `target`, `audience` and reason for that
  defp handle_remote_block(%{"target" => target} = data, blocker, blocked, opts)
       when is_binary(target) do
    with {:ok, blocked_actor} <- Actor.get_cached_or_fetch(ap_id: blocked),
         {:ok, %{local: false} = blocker_actor} <- Actor.get_cached_or_fetch(ap_id: blocker) do
      ActivityPub.block(
        %{
          actor: blocker_actor,
          object: blocked_actor,
          activity_id: data["id"],
          local: false,
          target: target,
          to: data["to"],
          cc: data["cc"],
          audience: data["audience"],
          summary: data["summary"]
        },
        as_received(opts, data)
      )
    else
      {:ok, %{local: true}} ->
        error("S2S Block rejected: blocker should not be local")

      e ->
        # no label, to keep the reason the worker goes by (as for a `QuoteRequest`)
        error(e)
    end
  end

  defp handle_remote_block(data, blocker, blocked, opts) do
    with {:ok, %{local: true} = blocked_actor} <- Actor.get_cached(ap_id: blocked),
         {:ok, %{local: false} = blocker_actor} <- Actor.get_cached_or_fetch(ap_id: blocker) do
      ActivityPub.block(
        %{
          actor: blocker_actor,
          object: blocked_actor,
          activity_id: data["id"],
          local: false
        },
        as_received(opts, data)
      )
    else
      {:ok, %{local: false}} ->
        error("S2S Block rejected: blocked user is not local")

      {:ok, %{local: true}} ->
        error("S2S Block rejected: blocker should not be local")

      e ->
        # no label, to keep the reason the worker goes by (as for a `QuoteRequest`)
        error(e)
    end
  end
end
