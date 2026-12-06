defmodule ActivityPub.FixturesLocalFetchTest do
  @moduledoc """
  The fixtures' HTTP mock serves a URL on this instance by dispatching it to the endpoint, so tests can fetch local actors and objects.
  """
  use ActivityPub.DataCase, async: false

  test "a URL on this instance is fetched from the endpoint" do
    url = ActivityPub.Web.base_url() <> "/.well-known/host-meta"

    assert %Tesla.Env{status: 200, body: body} =
             ActivityPub.Fixtures.maybe_get_local(url, [], nil, [])

    assert body =~ "webfinger"
  end
end
