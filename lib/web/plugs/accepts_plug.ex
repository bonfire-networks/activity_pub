# SPDX-License-Identifier: AGPL-3.0-only

defmodule ActivityPub.Web.Plugs.AcceptsPlug do
  @moduledoc """
  Picks the format for routes that serve both ActivityPub JSON and HTML, as `Phoenix.Controller.accepts/2` does, except that a request listing a JSON type first gets JSON even when it also accepts `*/*`.

  Phoenix takes any `Accept` header containing `*/*` for a browser's when the route can serve HTML, whatever is listed first. Friendica, for one, sends `application/activity+json, */*`: it was redirected to the HTML page, which redirected it back here, forever. So this has to agree with what the app's pages do with the same header (in Bonfire, `Bonfire.UI.Common.Plugs.MaybeActivityRedirectPlug`, which also goes by the start of the header).
  """
  import Plug.Conn, only: [get_req_header: 2]

  @json_types ["application/activity+json", "application/ld+json", "application/json"]

  def init(accepted), do: accepted

  def call(conn, accepted) do
    if json_first?(get_req_header(conn, "accept")) do
      Phoenix.Controller.accepts(conn, List.delete(accepted, "html"))
    else
      Phoenix.Controller.accepts(conn, accepted)
    end
  end

  defp json_first?([header | _]), do: String.starts_with?(header, @json_types)
  defp json_first?(_), do: false
end
