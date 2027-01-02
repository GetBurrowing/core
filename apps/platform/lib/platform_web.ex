defmodule PlatformWeb do
  @moduledoc """
  The entrypoint for defining your web interface, such
  as controllers, components, channels, and so on.

  This can be used in your application as:

      use PlatformWeb, :controller
      use PlatformWeb, :html

  The definitions below will be executed for every controller,
  component, etc, so keep them short and clean, focused
  on imports, uses and aliases.

  Do NOT define functions inside the quoted expressions
  below. Instead, define additional modules and import
  those modules here.
  """

  # `manifest.json` and `favicon.ico` are deliberately NOT here (task
  # 01a0879a stage 6): both are routes now — `ManifestController` renders
  # the manifest from the branding record and `/favicon.ico` 302s to the
  # current favicon — and `Plug.Static` runs before the router, so listing
  # either here would shadow the route with a file (or, with
  # `raise_on_missing_only`, raise at boot once the file is gone). The
  # shipped `.ico` moved under `images/`, which still serves it.
  def static_paths, do: ~w(assets audio fonts images robots.txt sw.js)

  # Where they are. Looked up once: `Plug.Static` asks for every file, and with
  # `from: :platform` that question goes to the one process that loads code, which can be
  # waiting for the drive (task 01a2ad41).
  def static_dir do
    key = {__MODULE__, :static_dir}

    with nil <- :persistent_term.get(key, nil) do
      dir = Application.app_dir(:platform, "priv/static")
      :persistent_term.put(key, dir)
      dir
    end
  end

  def router do
    quote do
      use Phoenix.Router, helpers: false

      # Import common connection and controller functions to use in pipelines
      import Plug.Conn
      import Phoenix.Controller
      import Phoenix.LiveView.Router
    end
  end

  def channel do
    quote do
      use Phoenix.Channel
    end
  end

  def controller do
    quote do
      use Phoenix.Controller, formats: [:html, :json]

      import Plug.Conn

      unquote(verified_routes())
    end
  end

  def live_view do
    quote do
      use Phoenix.LiveView

      # Full reload when the client's app.css/app.js predate a deploy, so a
      # page left open never renders new markup with an old stylesheet.
      on_mount PlatformWeb.StaticReload

      unquote(html_helpers())

      # Route-resume signal helper (`handle_route_stale/2`). Imported here
      # so every LiveView can clear a stale saved URL from the client
      # store without an explicit alias/import at the call site
      # (task 019f3e9a stage 2). See `PlatformWeb.RouteResume`.
      import PlatformWeb.RouteResume
    end
  end

  def live_component do
    quote do
      use Phoenix.LiveComponent

      unquote(html_helpers())
    end
  end

  def html do
    quote do
      use Phoenix.Component

      # Import convenience functions from controllers
      import Phoenix.Controller,
        only: [get_csrf_token: 0, view_module: 1, view_template: 1]

      # Include general helpers for rendering HTML
      unquote(html_helpers())
    end
  end

  defp html_helpers do
    quote do
      # HTML escaping functionality
      import Phoenix.HTML
      # Core UI components
      import PlatformWeb.CoreComponents
      import PlatformWeb.AvatarComponents
      import PlatformWeb.Components.ActionPatterns
      import PlatformWeb.Components.EmptyState
      import PlatformWeb.Components.FileDeleteUI
      import PlatformWeb.Components.LifecycleControls
      # `only:` because the module also exports `entries/2` and `visible?/2`,
      # names generic enough to collide with a local def in any of the ~40
      # modules that `use PlatformWeb, :live_view`. Templates reach the
      # predicate through the `PlanningStepExtension` alias below.
      import PlatformWeb.Components.PlanningStepExtension, only: [planning_step_extension: 1]
      import PlatformWeb.Components.ScopePill
      import PlatformWeb.Components.Sheet

      # Common modules used in templates
      alias Phoenix.LiveView.JS
      alias PlatformWeb.Components.PlanningStepExtension
      alias PlatformWeb.Layouts

      # Routes generation with the ~p sigil
      unquote(verified_routes())
    end
  end

  def verified_routes do
    quote do
      use Phoenix.VerifiedRoutes,
        endpoint: PlatformWeb.Endpoint,
        router: PlatformWeb.Router,
        statics: PlatformWeb.static_paths()
    end
  end

  @doc """
  When used, dispatch to the appropriate controller/live_view/etc.
  """
  defmacro __using__(which) when is_atom(which) do
    apply(__MODULE__, which, [])
  end
end
