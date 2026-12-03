defmodule ActivityPub.UtilsAuthorityTest do
  use ExUnit.Case, async: true
  @moduletag :ap_lib

  alias ActivityPub.Utils

  test "authority of a URI without a host is nil, so the signature plug can fall back to localhost" do
    # a `base_url` such as "localhost:4002" parses with the scheme "localhost" and no host
    assert %URI{host: nil} = uri = URI.parse("localhost:4002")
    assert Utils.authority(uri) == nil
    assert Utils.authority(%URI{}) == nil
  end

  test "authority keeps non-default ports and drops default ones" do
    assert Utils.authority(URI.parse("https://example.com")) == "example.com"
    assert Utils.authority(URI.parse("https://example.com:443")) == "example.com"
    assert Utils.authority(URI.parse("http://example.com:4002")) == "example.com:4002"
  end
end
