# SPDX-License-Identifier: AGPL-3.0-only

defmodule ActivityPub.Instances.NodeinfoSoftwareTest do
  @moduledoc "What software a server runs, learned from its nodeinfo whenever that is fetched, and remembered per server so it is asked once."

  use ActivityPub.Web.ConnCase

  import Tesla.Mock

  alias ActivityPub.Instances
  alias ActivityPub.Safety.HTTP.Signatures, as: SignaturesAdapter

  # the cache is shared by every test, so each one asks about a host of its own
  defp unique_host(prefix), do: "#{prefix}-#{System.unique_integer([:positive])}.example.com"

  # serves `software` as the host's nodeinfo, or a 404 for `nil`, and tells the test about every request, so it can see whether a second one was made
  defp mock_nodeinfo(host, software) do
    test_pid = self()

    mock(fn %{url: url} = env ->
      send(test_pid, {:requested, url})

      cond do
        is_nil(software) ->
          %Tesla.Env{env | status: 404, body: ""}

        url == "https://#{host}/.well-known/nodeinfo" ->
          json(%{
            "links" => [
              %{
                "rel" => "http://nodeinfo.diaspora.software/ns/schema/2.0",
                "href" => "https://#{host}/nodeinfo/2.0"
              }
            ]
          })

        url == "https://#{host}/nodeinfo/2.0" ->
          %Tesla.Env{
            env
            | status: 200,
              body: Jason.encode!(%{"version" => "2.0", "software" => software})
          }

        true ->
          %Tesla.Env{env | status: 404, body: ""}
      end
    end)
  end

  defp flush_requests do
    receive do
      {:requested, _} -> flush_requests()
    after
      0 -> :ok
    end
  end

  test "a nodeinfo fetch for any reason remembers the server's software" do
    host = unique_host("nodeinfo-any")
    mock_nodeinfo(host, %{"name" => "Mbin", "version" => "1.8.0"})

    # the positive first: the document was fetched and read
    assert %{"software" => %{"name" => "Mbin"}} = Instances.scrape_nodeinfo("https://#{host}")
    assert_received {:requested, _}
    flush_requests()

    assert Instances.software(host) == %{name: "mbin", version: "1.8.0"}

    refute_received {:requested, _},
                    "what an earlier fetch learned should be answered from the cache"
  end

  test "the software of a server nothing has asked about yet is fetched once" do
    host = unique_host("nodeinfo-first")
    mock_nodeinfo(host, %{"name" => "lemmy", "version" => "0.19.9"})

    assert Instances.software(host) == %{name: "lemmy", version: "0.19.9"}
    assert_received {:requested, _}
    flush_requests()

    assert Instances.software("https://#{host}/c/somewhere") == %{
             name: "lemmy",
             version: "0.19.9"
           }

    refute_received {:requested, _}, "a second ask should be answered from the cache"
  end

  test "a server named by a plain HTTP URL has its nodeinfo asked over HTTP, at its port" do
    host = unique_host("nodeinfo-http")
    test_pid = self()

    mock(fn %{url: url} = env ->
      send(test_pid, {:requested, url})

      cond do
        url == "http://#{host}:4002/.well-known/nodeinfo" ->
          json(%{
            "links" => [
              %{
                "rel" => "http://nodeinfo.diaspora.software/ns/schema/2.0",
                "href" => "http://#{host}:4002/nodeinfo/2.0"
              }
            ]
          })

        url == "http://#{host}:4002/nodeinfo/2.0" ->
          %Tesla.Env{
            env
            | status: 200,
              body:
                Jason.encode!(%{
                  "version" => "2.0",
                  "software" => %{"name" => "bonfire", "version" => "1.0.0"}
                })
          }

        true ->
          %Tesla.Env{env | status: 404, body: ""}
      end
    end)

    assert Instances.software("http://#{host}:4002/pub/groups/garden") == %{
             name: "bonfire",
             version: "1.0.0"
           }

    assert_received {:requested, "http://" <> _}
  end

  test "a server with no nodeinfo answers nil, and isn't asked again" do
    host = unique_host("nodeinfo-none")
    mock_nodeinfo(host, nil)

    assert Instances.software(host) == nil
    assert_received {:requested, _}
    flush_requests()

    assert Instances.software(host) == nil
    refute_received {:requested, _}, "a server without nodeinfo shouldn't be asked on every post"
  end

  describe "version_supported?/2" do
    for {version, minimum, supported?} <- [
          {"1.2.0", "1.2.0", true},
          {"1.10.0", "1.2.0", true},
          {"1.1.2", "1.2.0", false},
          # a pre-release comes before its release
          {"1.2.0-rc.1", "1.2.0", false},
          {"1.2.1-beta.1", "1.2.0", true},
          {"1.2.0-beta.7", "1.2.0-rc.2", false},
          {"1.2.0-rc.1", "1.2.0-rc.2", false},
          {"1.2.0-rc.2", "1.2.0-rc.2", true},
          {"1.2.0-rc.10", "1.2.0-rc.2", true},
          {"1.2.0", "1.2.0-rc.2", true},
          # build details, as Mastodon's forks add, don't count
          {"4.5.0+glitch", "4.5.0", true},
          # fewer or more numbers than semver has
          {"26.12", "26.11.0", true},
          {"26.03", "26.11.0", false},
          {"1.2.0.4", "1.2.0", true},
          {"1.2.0.4", "1.2.0.5", false},
          {"26.12", "26.12.0", true},
          # other ways to write a version, or a pre-release
          {"v1.2.3", "1.2.0", true},
          {"v1.1.9", "1.2.0", false},
          {"4.3.0beta1", "4.3.0", false},
          {"4.3.0beta1", "4.2.0", true},
          {"1.2.0_rc1", "1.2.0", false},
          {"1.2.0-rc.01", "1.2.0-rc.2", false},
          {"1.2.0-rc.03", "1.2.0-rc.2", true},
          {"26.12-dev", "26.12", false},
          # a number or name after the version that says nothing of a pre-release
          {"2024.12-1571", "2024.12", true},
          {"Giant Rhubarb 2024.12", "2024.11", true},
          {"Giant Rhubarb 2024.12", "2025.1", false},
          {nil, "1.2.0", false},
          {"", "1.2.0", false},
          {"develop", "1.2.0", false},
          # a commit
          {"3f2a1bc", "1.2.0", false},
          {"unknown", "1.2.0", false},
          {"unknown", :any, true},
          {nil, :any, true}
        ] do
      test "#{inspect(version)} is #{if !supported?, do: "not "}enough for #{inspect(minimum)}" do
        assert Instances.version_supported?(
                 %{name: "bonfire", version: unquote(version)},
                 %{"bonfire" => unquote(minimum)}
               ) == unquote(supported?)
      end
    end

    test "software that isn't listed, or that we can't tell, is not supported" do
      refute Instances.version_supported?(%{name: "other", version: "9.0.0"}, %{"bonfire" => :any})

      refute Instances.version_supported?(nil, %{"bonfire" => :any})
    end
  end

  test "the signature format is still learned from the same document" do
    host = unique_host("nodeinfo-signature")

    # a software that `config :activity_pub, :rfc9421_software` says signs with RFC 9421 from this version on
    {name, min_version} =
      Application.get_env(:activity_pub, :rfc9421_software, %{})
      |> Enum.find(fn {_name, version} -> is_binary(version) end)

    mock_nodeinfo(host, %{"name" => name, "version" => min_version})

    assert %{name: ^name} = Instances.software(host)
    assert SignaturesAdapter.get_signature_format(host) == :rfc9421
  end
end
