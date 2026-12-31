defmodule ActivityPub.Web.RedirectController do
  use ActivityPub.Web, :controller
  import Untangle
  alias ActivityPub.Federator.Adapter
  alias ActivityPub.Utils

  plug :rate_limit,
    key_prefix: :redirect,
    scale_ms: 60_000,
    limit: 200

  # when action == :object

  def object(conn, %{"uuid" => uuid}) do
    object =
      if Utils.is_ulid?(uuid) do
        ActivityPub.Object.get_cached!(pointer: uuid) || uuid
      else
        ActivityPub.Object.get_cached!(id: uuid)
      end
      |> debug("object for redirect")

    redirect_to_adapter(conn, object) ||
      conn
      |> send_resp(404, "Object not found")
      |> halt()
  end

  def actor(conn, %{"username" => username}) do
    redirect_to_adapter(conn, username) ||
      conn
      |> send_resp(404, "Actor not found")
      |> halt()
  end

  # incoming remote interaction
  def remote_interaction(conn, %{"acct" => username_or_uri}) do
    with {:ok, actor_or_object} <-
           ActivityPub.Actor.get_cached_or_fetch(username_or_uri),
         url when is_binary(url) <- Adapter.get_redirect_url(actor_or_object) do
      case url <> "?remote_interaction=follow" do
        "http" <> _ = url ->
          conn
          |> put_flash(
            :info,
            "Press the button again to confirm your action on this remote user or object."
          )
          |> redirect(external: url)

        url ->
          conn
          |> put_flash(
            :info,
            "Press the button again to confirm your action on this remote user or object."
          )
          |> redirect(to: url)
      end
    else
      _ ->
        # conn
        # |> send_resp(404, "Remote actor or object not found")
        # |> halt
        redirect_back_with_error(
          conn,
          "Remote actor or object not found",
          remote_interaction_path()
        )
    end
  end

  # outgoing remote interaction
  def remote_interaction(conn, %{"outgoing" => outgoing} = params) do
    me = Map.get(params, "me") || Map.get(outgoing, "me")

    object =
      Map.get(params, "object") || Map.get(outgoing, "object") ||
        Map.get(outgoing, "follow")

    local_hostname = ActivityPub.Federator.WebFinger.local_hostname()
    local_host = local_hostname |> String.split(":") |> List.first()

    {me_username, me_domain} =
      case String.split(me || "", "@") do
        [username, domain] -> {username, domain}
        ["", username, domain] -> {username, domain}
        _ -> {nil, nil}
      end

    cond do
      !address_with_server?(me) ->
        # no request is made: there is no server to ask
        redirect_back_with_error(
          conn,
          "Add your server after your username, eg. @alice@example.social",
          remote_interaction_path(
            type: Map.get(params, "type") || Map.get(outgoing, "type"),
            url: object
          )
        )

      # if me_domain &&
      me_domain &&
          (me_domain == local_hostname or me_domain == local_host or me_domain == "localhost") ->
        debug(me, "Local user on remote interaction form, redirecting to sign in")
        login_path = ActivityPub.Config.get([:instance, :local_login_redirect_uri], "/login?go=")
        go = if is_binary(object), do: "#{URI.encode_www_form(object)}", else: ""

        # so the login form can fill in what they already typed, if the app says which parameter it reads that from
        username =
          case ActivityPub.Config.get([:instance, :local_login_username_param]) do
            nil -> ""
            param -> "&" <> URI.encode_query(%{param => me_username})
          end

        conn |> redirect(to: "#{login_path}#{go}#{username}") |> halt()

      # else
      true ->
        with {:ok, fingered} <-
               ActivityPub.Federator.WebFinger.finger(me,
                 # local user reaching out: check outgoing (:ghost) blocks, scoped to the acting
                 # user/actor so per-user blocks apply
                 direction: :out,
                 current_user: conn.assigns[:current_user],
                 by_actor: conn.assigns[:current_actor]
               )
               |> debug("fingered"),
             %{"subscribe_address" => subscribe_address}
             when is_binary(subscribe_address) <- fingered,
             true <- String.contains?(subscribe_address, "{uri}"),
             url <- String.replace(subscribe_address, "{uri}", object) do
          case url do
            "http" <> _ = url ->
              conn
              |> redirect(external: url)

            url ->
              conn
              |> redirect(to: url)
          end
        else
          %{"id" => url} ->
            error(
              url,
              "Remote didn't provide a `subscribe_address` in WebFinger, redirecting to profile instead"
            )

            conn
            |> redirect(external: url)

          # refused by `ActivityPub.Safety.ORF` before any request: the server isn't on the allowlist (in allowlist-only mode) or is blocked, so checking the address wouldn't help
          {:error, :not_allowed} ->
            redirect_back_with_error(
              conn,
              "This instance doesn't federate with your server, so you can't use that account here.",
              remote_interaction_path(
                type: Map.get(params, "type") || Map.get(outgoing, "type"),
                url: object
              )
            )

          other ->
            error(other)

            # conn
            # |> send_resp(
            #   404,
            #   "Sorry, your actor or remote interaction URL was not found"
            # )
            # |> halt
            redirect_back_with_error(
              conn,
              "Couldn't find your account, check the address, eg. alice@example.social",
              remote_interaction_path(
                type: Map.get(params, "type") || Map.get(outgoing, "type"),
                url: object
              )
            )
        end
    end
  end

  def remote_interaction(conn, params) do
    error(params, "unrecognised params")

    # conn
    # |> send_resp(
    #   404,
    #   "Sorry, your actor or remote interaction URL was not found"
    # )
    # |> halt
    redirect_back_with_error(
      conn,
      "Sorry, your actor or remote interaction URL was not found",
      remote_interaction_path()
    )
  end

  # `user@domain`, with an optional leading `@`
  defp address_with_server?(me) when is_binary(me) do
    case me |> String.trim() |> String.trim_leading("@") |> String.split("@") do
      [user, domain] -> user != "" and domain != ""
      _ -> false
    end
  end

  defp address_with_server?(_), do: false

  # a failure goes back to the form with the reason, as the other browser forms do: a bare 404 with no content type makes mobile browsers offer to download it
  defp redirect_back_with_error(conn, message, fallback) do
    conn
    |> put_flash(:error, message)
    |> redirect(to: same_host_referer(conn) || fallback)
    |> halt()
  end

  # only a page on this host, so the redirect can't be pointed at another site
  defp same_host_referer(conn) do
    with [referer | _] <- get_req_header(conn, "referer"),
         %URI{host: host, path: "/" <> _ = path, query: query} when host == conn.host <-
           URI.parse(referer) do
      URI.to_string(%URI{path: path, query: query})
    else
      _ -> nil
    end
  end

  defp remote_interaction_path(params \\ []) do
    case Enum.filter(params, fn {_, v} -> is_binary(v) end) do
      [] -> "/remote_interaction"
      params -> "/remote_interaction?" <> URI.encode_query(params)
    end
  end

  defp redirect_to_adapter(conn, object_username_or_id) do
    case Adapter.get_redirect_url(object_username_or_id) |> debug("from adapter") do
      "http" <> _ = url -> redirect(conn, external: url)
      url when is_binary(url) -> redirect(conn, to: url)
      _ -> nil
    end
  end
end
