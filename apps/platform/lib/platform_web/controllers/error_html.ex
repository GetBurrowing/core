defmodule PlatformWeb.ErrorHTML do
  @moduledoc """
  This module is invoked by your endpoint in case of errors on HTML requests.

  See config/config.exs.
  """
  use PlatformWeb, :html

  embed_templates "error_html/*"

  # A page that met a missing database waits and comes back by itself (task 01a2aa81
  # stage 4), in both ways into it: opened during the outage, or reloaded by LiveView.
  # Only for GET, because it is loaded again. Every other 500 is a real fault: it keeps
  # the plain text and is not loaded again. The endpoint renders this without a layout,
  # so it is a whole document, with nothing in it that needs the database.
  def render("500.html", %{kind: kind, reason: reason, conn: %{method: "GET"}} = assigns) do
    if Platform.DatabaseAway.away?(kind, reason),
      do: waiting(assigns),
      else: Phoenix.Controller.status_message_from_template("500.html")
  end

  # The default is to render a plain text page based on
  # the template name. For example, "404.html" becomes
  # "Not Found".
  def render(template, _assigns) do
    Phoenix.Controller.status_message_from_template(template)
  end

  # `page_retry.js` is asked for by its plain name: its digested one isn't in
  # `PlatformWeb.static_paths/0`.
  defp waiting(assigns) do
    ~H"""
    <!DOCTYPE html>
    <html lang="en">
      <head>
        <meta charset="utf-8" />
        <meta name="viewport" content="width=device-width, initial-scale=1" />
        <meta name="color-scheme" content="light dark" />
        <title>Burrow</title>
        <script src="/page_retry.js" defer>
        </script>
      </head>
      <body>
        <p>Burrow isn't available right now. This page will come back by itself.</p>
      </body>
    </html>
    """
  end
end
