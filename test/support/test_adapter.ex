defmodule ActivityPub.TestAdapter do
  @behaviour ActivityPub.Federator.Adapter
  require Ecto.Query

  defp format_actor({:ok, actor}), do: actor

  defp format_actor(actor) do
    %ActivityPub.Actor{
      id: actor.id,
      data: actor.data,
      local: true,
      keys: actor.keys,
      ap_id: actor.data["id"],
      username: actor.data["preferredUsername"],
      deactivated: false,
      pointer_id: actor.id
    }
  end

  def get_actor_by_username(username) do
    case ActivityPub.LocalActor.get_cached(username: username) do
      nil -> {:error, :not_found}
      actor -> {:ok, format_actor(actor)}
    end
  end

  def get_actor_by_id(id) do
    case ActivityPub.LocalActor.get(id: id) do
      nil -> {:error, :not_found}
      actor -> {:ok, format_actor(actor)}
    end
  end

  def maybe_create_remote_actor(object) do
    host = URI.parse(object.data["id"]).host
    username = object.data["preferredUsername"] <> host

    ActivityPub.LocalActor.insert(%{
      local: false,
      data: object.data,
      username: username
    })
  end

  def update_local_actor(actor, params) do
    actor = ActivityPub.LocalActor.get_cached(username: actor.username)
    {:ok, updated_actor} = ActivityPub.LocalActor.update(actor, params)
    {:ok, format_actor(updated_actor)}
  end

  def update_remote_actor(_term) do
    :ok
  end

  def handle_activity(_term) do
    :ok
  end

  def get_follower_local_ids(actor, _purpose_or_current_actor \\ nil) do
    actor = ActivityPub.LocalActor.get(id: actor.pointer_id)
    actor.followers
  end

  def get_following_local_ids(actor, _purpose_or_current_actor \\ nil) do
    id = actor.pointer_id

    ActivityPub.LocalActor
    |> Ecto.Query.where([a], ^id in a.followers)
    |> Ecto.Query.select([a], a.id)
    |> ActivityPub.Utils.repo().all()
  end

  def get_actor_by_ap_id(ap_id) do
    case ActivityPub.LocalActor.get(ap_id: ap_id) do
      nil -> {:error, :not_found}
      actor -> {:ok, format_actor(actor)}
    end
  end

  def get_actors_by_ids(ids) do
    Enum.flat_map(ids, fn id ->
      case get_actor_by_id(id) do
        {:ok, actor} -> [actor]
        _ -> []
      end
    end)
  end

  def activity_exists?(_type, _actor_ap_id, _object), do: false

  def get_locale, do: Application.get_env(:activity_pub, :default_language, "und")

  def get_or_create_service_actor, do: nil

  def get_redirect_url(_id_or_username_or_object), do: nil

  def maybe_publish_object(_object, _opts \\ []), do: {:error, :not_found}

  def base_url(), do: ActivityPub.Web.Endpoint.url()
end
