# SPDX-License-Identifier: AGPL-3.0-only

defmodule ActivityPub.Federator.WebFinger do
  @moduledoc """
  Serves and fetches data (mainly actor URI) necessary for federation when only the username and host is known.

  Lookups go through `ActivityPub.Safety.ORF`, which checks each host on its own. So in allowlist-only mode, a handle whose domain differs from the instance's (e.g. `@alice@example.com` served by `social.example.com`) only resolves and federates if both domains are allowlisted.
  """
  use Arrows
  import Untangle

  alias ActivityPub.Actor
  alias ActivityPub.Federator.HTTP
  alias ActivityPub.Federator.Publisher
  alias ActivityPub.Utils

  @doc """
  Fetches webfinger data for an account given in "@username@domain.tld" format.

  Pass `opts` to scope the instance-restriction check. The caller owns directionality and context:
  `direction: :out` for an outgoing interaction the local user initiates, plus `by_actor:` (an AP
  `Actor`) or `current_user:` (a local user) so per-user blocks apply. With no `direction`, the
  check falls back to blocking on *any* block type (a safe default for neutral/inbound lookups).
  """
  def finger(account, opts \\ []) do
    account =
      case String.split(String.trim_leading(account, "@"), "@") do
        # in an `acct:` URI (RFC 7565) the userpart is percent-encoded and the host is an A-label, see https://swicg.github.io/activitypub-webfinger/internationalized
        [name, domain] -> acct_userpart(name) <> "@" <> Utils.ascii_host(domain)
        _ -> String.trim_leading(account, "@")
      end

    with {:ok, base_url} <- remote_base_url(account),
         response <-
           HTTP.get(
             "#{base_url}/.well-known/webfinger?#{URI.encode_query(%{"resource" => "acct:#{account}"})}",
             [{"Accept", "application/jrd+json"}],
             # `ActivityPub.Safety.ORF` checks the instance's (and this user's) block/allow lists before anything is sent, so a blocked instance isn't contacted (nor told of our interest in one of its actors)
             Keyword.take(opts, ActivityPub.Safety.ORF.federation_opts_keys())
           ),
         {:ok, %{status: status, body: body, headers: headers}} when status in 200..299 <-
           response,
         _ <- ActivityPub.Safety.HTTP.Signatures.maybe_cache_accept_signature(base_url, headers),
         {:ok, doc} <- Jason.decode(body) do
      webfinger_from_json(doc)
    else
      {:error, :not_allowed} = e ->
        debug(account, "WebFinger lookup blocked: instance is not allowed")
        e

      {:error, {:local_user, name}} ->
        output(name || account)
        ~> webfinger_from_json()

      {:error, {:options, :incompatible, [verify: :verify_peer, cacerts: :undefined]}} ->
        error("No SSL certificates available")

      {:error, e} when is_binary(e) ->
        error(e)

      {:ok, %{status: status}} when status in [404, 410] ->
        debug(account, "WebFinger: no such account")
        {:error, :not_found}

      {:ok, %{status: status}} ->
        error(account, "WebFinger lookup failed with HTTP #{status}")

      # given as it is (eg. `:rate_limited`, or `{:ssrf, _}`), so the caller knows why
      {:error, _} = e ->
        error(e, "Could not finger #{account}")
        e

      e ->
        error(e, "Could not finger #{account}")
        {:error, e}
    end
  end

  @doc """
  Serves a webfinger response for the requested username.
  """
  def output("acct:" <> resource), do: output(resource)

  def output("http" <> _ = url) do
    with {:ok, actor} <- instance_or_actor(url) do
      {:ok, represent_user(actor)}
    else
      _ ->
        {:error, "Could not find such a user"}
    end
  end

  def output(resource) do
    # the username is anchored so only an exact one matches, since a partial match would serve another user (e.g. `jos` for `josé`). It may have a type prefix (`&` for groups, `+` for topics, or `!` as the threadiverse names a community). Any host is accepted, as before, since a handle's domain can differ from the instance's.
    # the userpart arrives percent-encoded from software following RFC 7565, raw from others
    with %{"username" => username} <-
           Regex.named_captures(
             ~r/^[@&+!]?(?<username>[\p{L}\p{M}\p{N}_.-]+)(@[^@]+)?$/u,
             # a malformed escape is left as is, and then matches no user
             Utils.safe_percent_decode(resource)
           ),
         {:ok, actor} <- Actor.get_cached(username: username) do
      {:ok, represent_user(actor)}
    else
      _ ->
        {:error, "Could not find such a user"}
    end
  end

  # FEP-d556: our own URL names the instance, so it is answered with the actor that signs for it, as `finger_host/2` asks other servers. Any other URL is an actor's id
  defp instance_or_actor(url) do
    if String.trim_trailing(url, "/") == String.trim_trailing(ActivityPub.Web.base_url(), "/"),
      do: Utils.service_actor(),
      else: Actor.get_cached(ap_id: url)
  end

  # percent-encodes all but the unreserved and sub-delims characters RFC 7565 allows as is (so `anne.o'neill+notes` stays the same, while `ελπίδα` becomes `%CE%B5…`)
  defp acct_userpart(name),
    do: URI.encode(name, &(URI.char_unreserved?(&1) or &1 in ~c"!$&'()*+,;="))

  defp gather_links(%{data: %{"id" => id}}), do: gather_links(id)
  defp gather_links(%{"id" => id}), do: gather_links(id)

  defp gather_links(id) when is_binary(id) do
    [
      %{
        "rel" => "http://webfinger.net/rel/profile-page",
        "type" => "text/html",
        "href" => id
      }
    ] ++ Publisher.gather_webfinger_links(id) ++ extra_webfinger_links(id)
  end

  # links from modules that don't publish anything, e.g. an OpenID Connect issuer; a module that isn't loaded (its extension is not installed) adds none
  defp extra_webfinger_links(id) do
    (Application.get_env(:activity_pub, :instance, [])[:webfinger_link_modules] || [])
    |> Enum.flat_map(fn module ->
      if Code.ensure_loaded?(module) and function_exported?(module, :gather_webfinger_links, 1),
        do: module.gather_webfinger_links(id),
        else: []
    end)
  end

  def local_hostname,
    do: ActivityPub.Federator.Adapter.base_url() |> Utils.authority()

  defp remote_base_url(account) do
    {name, domain} =
      case String.split(account, "@") do
        [name, domain] ->
          {name, domain}

        ["", name, domain] ->
          {name, domain}

        _e ->
          #  TODO: can we parse the name?
          {nil, Utils.authority(account)}
      end
      |> debug()

    local = local_hostname()

    # also match bare hostname when local runs on a non-standard port (e.g. "localhost" matches "localhost:4000")
    local_host = local |> String.split(":") |> List.first()

    if local == domain or local_host == domain or domain == "localhost" do
      {:error, {:local_user, name}}
    else
      {:ok, Utils.base_url(domain)}
    end
  end

  @doc """
  Formats gathered data into a JRD format.
  """
  def represent_user(actor) do
    id = actor.data["id"]

    %{
      "subject" => "acct:#{Actor.format_username(actor.data)}",
      "aliases" => [id],
      "links" => gather_links(id)
    }
  end

  @doc """
  FEP-d556: Discover the server actor for a host via WebFinger.
  Queries `resource=https://host/` and extracts the `self` link.
  """
  def finger_host(uri, opts \\ [])

  def finger_host(%URI{} = uri, opts) do
    base_url = Utils.base_url(uri)
    host = Utils.authority(uri)

    with {:ok, %{status: status, body: body, headers: headers}} when status in 200..299 <-
           HTTP.get(
             "#{base_url}/.well-known/webfinger?#{URI.encode_query(%{"resource" => base_url})}",
             [{"Accept", "application/jrd+json"}],
             # the caller's user context, so `ActivityPub.Safety.ORF` applies their blocks too
             Keyword.take(opts, ActivityPub.Safety.ORF.federation_opts_keys())
           ),
         _ <-
           ActivityPub.Safety.HTTP.Signatures.maybe_cache_accept_signature(host, headers),
         {:ok, doc} <- Jason.decode(body),
         %{"href" => service_actor_uri} <-
           Enum.find(doc["links"] || [], fn link ->
             link["rel"] == "self" and
               link["type"] in [
                 "application/activity+json",
                 "application/ld+json; profile=\"https://www.w3.org/ns/activitystreams\""
               ]
           end) do
      {:ok, service_actor_uri}
    else
      # refused by the block/allow lists: kept apart from "not found" so discovery doesn't record it as done for everyone
      {:error, :not_allowed} = refused -> refused
      _ -> {:error, :not_found}
    end
  end

  def finger_host(url, opts) when is_binary(url) do
    uri = URI.parse(url)

    if uri.host do
      finger_host(uri, opts)
    else
      # Bare hostname like "example.com" — URI.parse misparses it
      scheme = if String.starts_with?(url, "localhost"), do: "http", else: "https"
      finger_host(URI.parse("#{scheme}://#{url}"), opts)
    end
  end

  @doc "Processes an incoming webfinger JSON document into a map of useful data."
  def webfinger_from_json(doc) do
    data =
      Enum.reduce(doc["links"], %{"subject" => doc["subject"]}, fn link, data ->
        case {link["type"], link["rel"]} do
          {"application/activity+json", "self"} ->
            Map.put(data, "id", link["href"])

          {"application/ld+json; profile=\"https://www.w3.org/ns/activitystreams\"", "self"} ->
            Map.put(data, "id", link["href"])

          {_, "magic-public-key"} ->
            "data:application/magic-public-key," <> magic_key = link["href"]
            Map.put(data, "magic_key", magic_key)

          {"application/atom+xml", "http://schemas.google.com/g/2010#updates-from"} ->
            Map.put(data, "topic", link["href"])

          {_, "salmon"} ->
            Map.put(data, "salmon", link["href"])

          {_, "http://ostatus.org/schema/1.0/subscribe"} ->
            Map.put(data, "subscribe_address", link["template"])

          _ ->
            warn(link["type"], "Unhandled webfinger link type")
            data
        end
      end)

    {:ok, data}
  end
end
