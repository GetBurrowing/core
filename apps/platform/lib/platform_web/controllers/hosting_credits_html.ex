defmodule PlatformWeb.HostingCreditsHTML do
  @moduledoc "The page a signed-out browser reads after a purchase. It names nothing about the install."
  use PlatformWeb, :html

  attr :to, :string, required: true

  def returned(assigns) do
    ~H"""
    <!DOCTYPE html>
    <html lang="en" data-theme="dark">
      <head>
        <meta charset="utf-8" />
        <meta name="viewport" content="width=device-width, initial-scale=1" />
        <title>Burrow</title>
        <link rel="stylesheet" href={~p"/assets/css/app.css"} />
      </head>
      <body class="bg-base-100 text-base-content">
        <main id="credits-returned" class="mx-auto max-w-md space-y-6 px-6 py-10">
          <img src={~p"/images/burrow-mark.svg"} alt="Burrow" width="48" height="48" />
          <p class="text-base">You can close this page and go back to Burrow.</p>
          <a href={@to} class="link inline-flex min-h-11 items-center text-base">
            Sign in here instead
          </a>
        </main>
      </body>
    </html>
    """
  end
end
