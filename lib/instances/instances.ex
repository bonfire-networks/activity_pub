defmodule ActivityPub.Instances do
  @moduledoc "Instances context."
  import Untangle

  @adapter ActivityPub.Instances.Instance

  alias ActivityPub.Federator.HTTP
  alias ActivityPub.Federator.WebFinger
  alias ActivityPub.Instances.Instance
  alias ActivityPub.Safety.HTTP.Signatures, as: SignaturesAdapter
  alias ActivityPub.Utils
  # alias ActivityPub.Config

  @host_cache :ap_host_cache

  @as_application_rel "https://www.w3.org/ns/activitystreams#Application"

  defdelegate filter_reachable(urls_or_hosts), to: @adapter
  defdelegate reachable?(url_or_host), to: @adapter
  defdelegate set_reachable(url_or_host), to: @adapter

  defdelegate set_unreachable(url_or_host, unreachable_since \\ nil),
    to: @adapter

  def set_consistently_unreachable(url_or_host),
    do: set_unreachable(url_or_host, reachability_datetime_threshold())

  @doc """
  Called after successful contact with a remote host.
  Marks the host as reachable.
  """
  def handle_successful_contact(url_or_host) do
    set_reachable(url_or_host)
  end

  @doc """
  How long to leave a failing host alone, given how many seconds it has been failing.

  Proportional rather than counted, because `set_unreachable/2` keeps the OLDEST timestamp: elapsed IS the length of the outage, so no separate failure counter is needed to make the wait grow. Capped, since the whole point of still probing is to notice a host coming back.

  Answers only "how long between attempts". Whether to give up on a host entirely stays with `reachability_datetime_threshold/0`.

  Tuned by `:federation_backoff_grace_sec` (below which a host is not paced at all, so a single failure throttles nothing and the success that normally follows clears the flag first), `:federation_backoff_fraction` (what share of the outage so far to wait) and `:federation_backoff_cap_sec`.
  """
  def backoff_sec(seconds_failing) do
    if seconds_failing < instance_config(:federation_backoff_grace_sec, 60) do
      0
    else
      min(
        div(seconds_failing, instance_config(:federation_backoff_fraction, 4)),
        instance_config(:federation_backoff_cap_sec, 3600)
      )
    end
  end

  defp instance_config(key, default),
    do: Application.get_env(:activity_pub, :instance, [])[key] || default

  @doc """
  Seconds to wait before trying this host again, or nil to try it now.

  Without this, Oban's per-job backoff means every queued delivery discovers the same outage for itself, so a host with hundreds of them waiting gets the same herd it just failed under. Here the host's own record decides: `unreachable_since` says how long it has been failing, `updated_at` says when we last tried, and everything else queued for it is put back to sleep.
  """
  def pacing_snooze_sec(url_or_host) do
    with host when is_binary(host) <- host(url_or_host),
         %Instance{unreachable_since: since, updated_at: last_attempt}
         when not is_nil(since) <- Instance.get_by_host(host) do
      now = NaiveDateTime.utc_now(Calendar.ISO)

      case NaiveDateTime.diff(now, since)
           |> backoff_sec()
           |> then(&NaiveDateTime.add(last_attempt, &1))
           |> NaiveDateTime.diff(now) do
        remaining when remaining > 0 -> remaining
        _ -> nil
      end
    else
      _ -> nil
    end
  end

  @doc """
  How long to wait after a delivery to this host just failed, or nil if the host is not known to be failing.

  Separate from `pacing_snooze_sec/1` because the two answer different questions. Pacing decides whether to try at all, and stays silent during the grace so that one blip does not throttle a healthy host. This decides how a failure is REPORTED: with a number the caller returns `{:snooze, n}`, which does not spend one of the job's three attempts, and without one it returns an error, which does.

  That distinction is what makes the backoff curve reachable. Erroring three times takes about three minutes of Oban's default backoff, so a delivery queued when a host goes down would otherwise die long before the hours-long part of the curve, while one queued an hour later would ride it for days.

  Never less than the grace period, since there is no snoozing for zero seconds.
  """
  def failure_snooze_sec(url_or_host) do
    with host when is_binary(host) <- host(url_or_host),
         %Instance{unreachable_since: since} when not is_nil(since) <- Instance.get_by_host(host) do
      max(pacing_snooze_sec(host) || 0, instance_config(:federation_backoff_grace_sec, 60))
    else
      _ -> nil
    end
  end

  @doc """
  How long to leave a host we have given up on before probing it again, given how many seconds it has been failing.

  Giving up stops deliveries and fetches, which are the only things that would notice a host coming back, so without a probe a host that failed long enough once stays blocked forever. The probe is the next real delivery or fetch for the host, never a scheduled request. The wait grows with the outage, since the longer a host has been down the more likely it is gone for good.

  Tuned by `:federation_dead_probe_fraction` (what share of the outage so far to wait) and `:federation_dead_probe_cap_sec` (the longest wait, which is also the longest a recovered host can go unnoticed).
  """
  def dead_probe_sec(seconds_failing) do
    min(
      div(seconds_failing, dead_probe_fraction()),
      dead_probe_cap_sec()
    )
  end

  @doc "Whether a host we have given up on is due a probe, from when it started failing and when we last tried it."
  def dead_probe_due?(
        %NaiveDateTime{} = unreachable_since,
        %NaiveDateTime{} = last_attempt,
        now \\ NaiveDateTime.utc_now(Calendar.ISO)
      ) do
    NaiveDateTime.diff(now, last_attempt) >=
      dead_probe_sec(NaiveDateTime.diff(now, unreachable_since))
  end

  @doc "Why requests to a host we have given up on are refused: which host, since when, and when it will next be probed."
  def written_off_reason(url_or_host) do
    with host when is_binary(host) <- host(url_or_host),
         %Instance{unreachable_since: %NaiveDateTime{} = since, updated_at: last_attempt} <-
           Instance.get_by_host(host) do
      now = NaiveDateTime.utc_now(Calendar.ISO)
      failing = NaiveDateTime.diff(now, since)
      next_probe = max(dead_probe_sec(failing) - NaiveDateTime.diff(now, last_attempt), 0)

      "#{host} has been unreachable since #{NaiveDateTime.to_date(since)} (#{div(failing, 86_400)} days), next probe in #{about(next_probe)}"
    else
      _ -> "Instance is not reachable"
    end
  end

  defp about(seconds) when seconds >= 2 * 86_400, do: "~#{div(seconds, 86_400)} days"
  defp about(seconds), do: "~#{max(div(seconds, 3600), 1)}h"

  def dead_probe_fraction, do: instance_config(:federation_dead_probe_fraction, 10)
  def dead_probe_cap_sec, do: instance_config(:federation_dead_probe_cap_sec, 7 * 86_400)

  def reachability_datetime_threshold do
    federation_reachability_timeout_days =
      Application.get_env(:activity_pub, :instance, [])[
        :federation_reachability_timeout_days
      ] || 0

    if federation_reachability_timeout_days > 0 do
      NaiveDateTime.add(
        NaiveDateTime.utc_now(Calendar.ISO),
        -federation_reachability_timeout_days * 24 * 3600,
        :second
      )
    else
      ~N[0000-01-01 00:00:00]
    end
  end

  def host(%URI{} = uri), do: Utils.authority(uri)

  def host(url_or_host) when is_binary(url_or_host) do
    if url_or_host =~ ~r/^http/i do
      Utils.authority(url_or_host)
    else
      url_or_host
    end
    |> case do
      "" -> nil
      host -> host
    end
  end

  def host(_), do: nil

  @doc "What we learned about a remote host under `key` (eg. `:signature_format`, `:discovery`, `:tls_compat`), or nil. Kept in a cache rather than the database, so it is learned again once it expires."
  def get_host_cache(url_or_host, key) do
    with true <- Utils.cache_running?(@host_cache),
         host when is_binary(host) <- host(url_or_host),
         {:ok, value} <- Cachex.get(@host_cache, host_cache_key(host, key)) do
      value
    else
      _ -> nil
    end
  end

  @doc "Remembers `value` about a remote host under `key` (see `get_host_cache/2`), for the cache's default lifetime unless `opts` set one (`expire:`, in milliseconds, as `Cachex.put/4` takes it). Does nothing when the cache isn't running."
  def put_host_cache(url_or_host, key, value, opts \\ []) do
    with true <- Utils.cache_running?(@host_cache),
         host when is_binary(host) <- host(url_or_host) do
      Cachex.put(@host_cache, host_cache_key(host, key), value, Keyword.take(opts, [:expire]))
    else
      _ -> nil
    end
  end

  @doc "Forgets what we learned about a remote host under `key` (see `get_host_cache/2`). Does nothing when the cache isn't running."
  def delete_host_cache(url_or_host, key) do
    with true <- Utils.cache_running?(@host_cache),
         host when is_binary(host) <- host(url_or_host) do
      Cachex.del(@host_cache, host_cache_key(host, key))
    else
      _ -> nil
    end
  end

  defp host_cache_key(host, key), do: "#{key}:#{host}"

  @doc """
  What software a remote host runs, as `%{name:, version:}` with the name lowercased (eg. `%{name: "mbin", version: "1.8.0"}`), or `nil` when its nodeinfo doesn't say or can't be read.

  Answered from what any earlier nodeinfo fetch learned (`scrape_nodeinfo/2` remembers it, whatever it was fetched for), else fetched once. A host whose nodeinfo gave nothing is remembered as such for a shorter time (`config :activity_pub, :nodeinfo_unknown_expiry`), so it isn't asked on every call, and one that was briefly down is asked again later.
  """
  def software(url_or_host, opts \\ []) do
    host = host(url_or_host)

    case host && get_host_cache(host, :software) do
      nil when is_binary(host) ->
        # asked at the scheme and port the URL names (a peer on plain HTTP, eg. in development), else HTTPS (`Utils.base_url/1`)
        # scrape_nodeinfo("https://#{host}", opts)
        nodeinfo = scrape_nodeinfo(Utils.base_url(url_or_host), opts)

        # what the fetch learned, from the cache, else from the document itself when the cache isn't running (eg. `config :activity_pub, :disable_cache`)
        case get_host_cache(host, :software) || software_from_nodeinfo(nodeinfo) do
          %{} = software ->
            software

          _ ->
            put_host_cache(host, :software, :unknown, expire: nodeinfo_unknown_expiry())
            nil
        end

      %{} = software ->
        software

      _ ->
        nil
    end
  end

  defp nodeinfo_unknown_expiry,
    do: Application.get_env(:activity_pub, :nodeinfo_unknown_expiry, to_timeout(day: 1))

  def scrape_nodeinfo(instance_uri, opts \\ [])

  def scrape_nodeinfo(%URI{} = instance_uri, opts) do
    host = Utils.authority(instance_uri)
    # the caller's user context, so `ActivityPub.Safety.ORF` applies their blocks too
    http_opts = Keyword.take(opts, ActivityPub.Safety.ORF.federation_opts_keys())

    # with true <- Config.get([:instances_nodeinfo, :enabled]),
    with {_, true} <- {:reachable, reachable?(host)},
         {:ok, %Tesla.Env{status: 200, body: body, headers: headers}} <-
           HTTP.get(
             "#{Utils.base_url(instance_uri)}/.well-known/nodeinfo",
             [{"Accept", "application/json"}],
             http_opts
           ),
         _ <-
           ActivityPub.Safety.HTTP.Signatures.maybe_cache_accept_signature(host, headers),
         {:ok, json} <- Jason.decode(body),
         {:ok, %{"links" => links}} <- {:ok, json},
         # FEP-2677: extract application actor from JRD links
         _ <- maybe_store_application_actor(host, links),
         {:ok, %{"href" => href}} <-
           {:ok,
            Enum.find(links, fn link ->
              link["rel"] in [
                "http://nodeinfo.diaspora.software/ns/schema/2.1",
                "http://nodeinfo.diaspora.software/ns/schema/2.0"
              ]
            end)},
         {:ok, %Tesla.Env{body: data, headers: _headers}} <-
           HTTP.get(href, [{"accept", "application/json"}], http_opts),
         #  _ <- ActivityPub.Safety.HTTP.Signatures.maybe_cache_accept_signature(href, headers),
         {:length, true} <- {:length, String.length(data) < 50_000},
         {:ok, nodeinfo} <- Jason.decode(data) do
      learn_from_nodeinfo(host, nodeinfo)
      nodeinfo
    else
      {:reachable, false} ->
        info(
          instance_uri,
          "ignored unreachable host"
        )

        nil

      {:length, false} ->
        info(
          instance_uri,
          "ignored too long body"
        )

        nil

      _ ->
        nil
    end
  end

  def scrape_nodeinfo(instance_uri, opts), do: URI.parse(instance_uri) |> scrape_nodeinfo(opts)

  @doc """
  Returns the signature format for a host, running discovery first if needed.

  Checks cache first, then runs discovery (WebFinger, nodeinfo, FEP-844e) if the format is unknown and discovery hasn't been attempted recently.
  Always returns `:rfc9421` or `:cavage`.
  """
  def get_or_discover_signature_format(uri_or_host, opts \\ [])

  def get_or_discover_signature_format(%URI{} = uri, opts) do
    host = Utils.authority(uri)

    case SignaturesAdapter.get_signature_format(host) do
      format when format in [:rfc9421, :cavage] ->
        format

      nil ->
        unless Process.get(:ap_discovery_in_progress) || discovery_attempted?(host) do
          try do
            # Prevents re-entrant discovery (when handle_incoming during discovery triggers another fetch) and suppresses Tesla retries
            Process.put(:ap_discovery_in_progress, true)
            mark_discovery_attempted(host)

            case discover_service_actor(uri, opts) do
              # refused for this caller (e.g. a user who blocked the instance): not a finished discovery, so another caller can still run it
              :refused -> unmark_discovery_attempted(host)
              _ -> discover_signature_format(host, opts)
            end
          rescue
            e -> warn(e, "Signature format discovery failed for #{host}, using default")
          after
            Process.delete(:ap_discovery_in_progress)
          end
        end

        SignaturesAdapter.determine_signature_format(host)
    end
  end

  def get_or_discover_signature_format(host, opts) when is_binary(host) do
    get_or_discover_signature_format(%URI{host: host}, opts)
  end

  def get_or_discover_signature_format(_, _), do: :cavage

  defp discovery_attempted?(host), do: get_host_cache(host, :discovery) == true

  defp mark_discovery_attempted(host), do: put_host_cache(host, :discovery, true)

  defp unmark_discovery_attempted(host), do: delete_host_cache(host, :discovery)

  # Step 1: Find the service actor URI via WebFinger (FEP-d556) or nodeinfo (FEP-2677),
  # and infer signature format from nodeinfo software version.
  # Returns `:refused` if the block/allow lists don't let this caller contact the host.
  defp discover_service_actor(%URI{} = uri, opts) do
    host = Utils.authority(uri)
    wf_result = WebFinger.finger_host(uri, opts)
    info("#{host} — finger_host result: #{inspect(wf_result)}")

    case wf_result do
      {:ok, service_actor_uri} ->
        Instance.set_service_actor_uri(host, service_actor_uri)
        discover_service_actor_via_nodeinfo(uri, host, opts)

      {:error, :not_allowed} ->
        :refused

      _ ->
        discover_service_actor_via_nodeinfo(uri, host, opts)
    end
  end

  defp discover_service_actor(host, opts) when is_binary(host) do
    # Parse host string to URI for proper URL construction
    uri =
      if host =~ ~r/^http/i do
        URI.parse(host)
      else
        scheme = if String.starts_with?(host, "localhost"), do: "http", else: "https"
        URI.parse("#{scheme}://#{host}")
      end

    discover_service_actor(uri, opts)
  end

  defp discover_service_actor_via_nodeinfo(uri, host, opts) do
    service_actor = Instance.get_service_actor_uri(host)
    cached_format = SignaturesAdapter.get_signature_format(host)

    info(
      "#{host} — after WebFinger: service_actor=#{inspect(service_actor)}, cached_format=#{inspect(cached_format)}"
    )

    # If WebFinger didn't already give us enough, try nodeinfo for
    # FEP-2677 application actor and software version-based format inference.
    if is_nil(service_actor) or is_nil(cached_format) do
      nodeinfo = scrape_nodeinfo(uri, opts)
      info("#{host} — nodeinfo result: #{inspect(nodeinfo && nodeinfo["software"])}")

      info(
        "#{host} — after nodeinfo: cached_format=#{inspect(SignaturesAdapter.get_signature_format(host))}"
      )
    end
  end

  # Step 2: Determine signature format from what we know about the host.
  # Passes signature_format: :cavage to skip discovery in the Fetcher, which would otherwise call get_or_discover_signature_format again (infinite loop).
  defp discover_signature_format(host, opts) do
    cached = SignaturesAdapter.get_signature_format(host)
    info("#{host} — discover_signature_format: cached=#{inspect(cached)}")

    unless cached do
      service_actor_uri = Instance.get_service_actor_uri(host)
      info("#{host} — fetching service actor: #{inspect(service_actor_uri)}")

      with uri when is_binary(uri) <- service_actor_uri do
        case ActivityPub.Federator.Fetcher.fetch_object_from_id(
               uri,
               [signature_format: :cavage] ++
                 Keyword.take(opts, ActivityPub.Safety.ORF.federation_opts_keys())
             ) do
          {:ok, %{data: data}} ->
            SignaturesAdapter.maybe_extract_generator_info(host, data)

          _ ->
            :ok
        end
      end
    end
  end

  defp rfc9421_software do
    Application.get_env(:activity_pub, :rfc9421_software, %{})
  end

  # everything a host's nodeinfo tells us, learned in one place whatever it was fetched for: its software, kept so `software/1` needn't fetch it again, and the signature format that software implies
  defp learn_from_nodeinfo(host, nodeinfo) when is_binary(host) do
    case software_from_nodeinfo(nodeinfo) do
      %{} = software ->
        put_host_cache(host, :software, software)
        maybe_infer_format_from_software(host, software)

      _ ->
        :ok
    end
  end

  defp learn_from_nodeinfo(_, _), do: :ok

  # a nodeinfo document's software, as `software/2` answers it
  defp software_from_nodeinfo(%{"software" => %{"name" => name} = software})
       when is_binary(name),
       do: %{name: String.downcase(name), version: software["version"]}

  defp software_from_nodeinfo(_), do: nil

  defp maybe_infer_format_from_software(host, software) do
    # Skip if format is already cached
    if is_nil(SignaturesAdapter.get_signature_format(host)) do
      if version_supported?(software, rfc9421_software()),
        do: SignaturesAdapter.maybe_put_signature_format(host, :rfc9421),
        else: :ok
    end
  end

  @doc """
  Whether a server's software, as `software/2` answers it, is in a map of software name to the minimum version, or `:any` for all versions (such as `config :activity_pub, :rfc9421_software`). As in semver, a pre-release comes before its release: a minimum of "1.2.0" leaves out "1.2.0-rc.1", and one of "1.2.0-rc.2" takes that, later ones and "1.2.0". When either isn't semver, they are compared by their numbers, however many ("26.12", "v1.2.3", "1.2.0.4"), then by the pre-release named after them ("4.3.0beta1", "1.2.0_rc1"). One with no version number in it ("develop", a commit) counts only for `:any`.
  """
  def version_supported?(%{name: name} = software, supported) do
    case Map.get(supported, name) do
      :any -> true
      min_version when is_binary(min_version) -> version_gte?(software[:version], min_version)
      _ -> false
    end
  end

  def version_supported?(_, _), do: false

  defp version_gte?(version, min_version) when is_binary(version) do
    with {:ok, semver} <- Version.parse(version),
         {:ok, min_semver} <- Version.parse(min_version) do
      Version.compare(semver, min_semver) != :lt
    else
      _ -> loose_version_gte?(loose_version(version), loose_version(min_version))
    end
  end

  defp version_gte?(_version, _min_version), do: false

  defp loose_version_gte?(nil, _min_version), do: false
  defp loose_version_gte?(_version, nil), do: false
  defp loose_version_gte?(version, min_version), do: version >= min_version

  # the first version number at the start or after a space (a release name can come first), as what sorts in order: its numbers, then 0 for a pre-release or 1 for a release, then what the pre-release is called. A lone number run into letters is a commit rather than a version
  defp loose_version(version) do
    case Regex.run(
           ~r/(?:^|\s)v?(\d++(?:\.\d++)++|\d++(?![a-z]))(?:[-_~.]?((?:alpha|beta|rc|pre|dev|snapshot|nightly)[^\s+]*))?/,
           String.downcase(version)
         ) do
      [_, numbers] -> {version_numbers(numbers), 1, []}
      [_, numbers, pre] -> {version_numbers(numbers), 0, pre_release_parts(pre)}
      nil -> nil
    end
  end

  # "26.12" is "26.12.0"
  defp version_numbers(numbers) do
    numbers
    |> String.split(".")
    |> Enum.map(&String.to_integer/1)
    |> Enum.reverse()
    |> Enum.drop_while(&(&1 == 0))
    |> Enum.reverse()
  end

  # numbers as numbers, so "rc.10" comes after "rc.2"
  defp pre_release_parts(pre) do
    ~r/\d+|[a-z]+/
    |> Regex.scan(pre)
    |> Enum.map(fn [part] ->
      case Integer.parse(part) do
        {number, ""} -> number
        _ -> part
      end
    end)
  end

  defp maybe_store_application_actor(host, links) when is_list(links) do
    case Enum.find(links, &(&1["rel"] == @as_application_rel)) do
      %{"href" => service_actor_uri} when is_binary(service_actor_uri) ->
        Instance.set_service_actor_uri(host, service_actor_uri)

      _ ->
        :ok
    end
  end

  defp maybe_store_application_actor(_, _), do: :ok
end
