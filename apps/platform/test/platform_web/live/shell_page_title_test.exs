defmodule PlatformWeb.ShellPageTitleTest do
  @moduledoc """
  Every routed page has a title written for people in the shell's phone top
  bar, and a page without one shows nothing instead of its module's name
  (task 01a2a064).

  The two lists below are written out by hand on purpose. A list built from
  `PlatformWeb.ShellPageTitle.for_view/1` would accept whatever it returns.

  Adding a page: give it a clause in `PlatformWeb.ShellPageTitle`, and add its
  title to `@known_titles` if the title is new.
  """
  use ExUnit.Case, async: true

  alias PlatformWeb.ShellPageTitle

  # Every title a routed page may show.
  @known_titles [
    "Access",
    "Adding an install",
    "Admin",
    "Agents",
    "Agents across organisations",
    "Booking links",
    "Calendar",
    "Canvas",
    "Changelog",
    "Chat",
    "Connect your AI",
    "Custom roles",
    "Email",
    "Experiments",
    "Files",
    "Get started",
    "Getting started",
    "Headquarters",
    "Inbox",
    "Locations",
    "Meetings",
    "More",
    "Org memory",
    "Pipeline",
    "Plugins",
    "Recovery",
    "Settings",
    "Skills",
    "Studio",
    "Tasks",
    "Terminal",
    "Updates",
    "Usage",
    "Voice"
  ]

  # Routed pages that have no title here on purpose.
  @no_title [
    # A plugin's page: it assigns the plugin page's own title when it mounts.
    PlatformWeb.ExtensionPageLive,
    # The public booking page renders without a layout, so without the bar.
    PlatformWeb.PublicBookingLive,
    # The holding page's layout has no phone top bar.
    PlatformWeb.ExternalHoldingLive
  ]

  # `{path, module}` for every LiveView route in the compiled router.
  defp live_routes do
    for %{path: path, metadata: %{phoenix_live_view: {view, _action, _opts, _extra}}} <-
          Phoenix.Router.routes(PlatformWeb.Router) do
      {path, view}
    end
  end

  defp describe_routes(routes) do
    Enum.map_join(routes, "\n", fn {path, view} -> "  #{path} (#{inspect(view)})" end)
  end

  test "the router has LiveView routes to check" do
    views = live_routes() |> Enum.map(&elem(&1, 1)) |> Enum.uniq()

    assert length(views) > 40
    assert PlatformWeb.AgentClaudeLoginLive in views

    assert {"/control/:agent_slug/claude-login", PlatformWeb.AgentClaudeLoginLive} in live_routes()
  end

  test "every routed page shows one of the known titles" do
    untitled =
      for {_path, view} = route <- live_routes(),
          view not in @no_title,
          ShellPageTitle.for_view(view) not in @known_titles,
          do: route

    assert untitled == [], """
    These routes have no title for the phone top bar, or one that is not in
    @known_titles. Add a clause to PlatformWeb.ShellPageTitle:
    #{describe_routes(untitled)}
    """
  end

  test "a page on the no-title list shows nothing" do
    for view <- @no_title do
      assert ShellPageTitle.for_view(view) == "", "#{inspect(view)} should have no title"
    end
  end

  test "the routed pages without a title are exactly the no-title list" do
    empty =
      for {_path, view} = route <- live_routes(), ShellPageTitle.for_view(view) == "", do: route

    unexpected = Enum.reject(empty, fn {_path, view} -> view in @no_title end)

    assert unexpected == [], """
    These routes show an empty phone top bar and are not on @no_title:
    #{describe_routes(unexpected)}
    """

    routed = live_routes() |> Enum.map(&elem(&1, 1)) |> Enum.uniq()
    stale = Enum.reject(@no_title, &(&1 in routed))

    assert stale == [], "on @no_title but no longer routed: #{inspect(stale)}"

    assert empty |> Enum.map(&elem(&1, 1)) |> Enum.uniq() |> Enum.sort() == Enum.sort(@no_title)
  end

  test "a module the lookup does not know shows nothing" do
    assert ShellPageTitle.for_view(PlatformWeb.NoSuchPageLive) == ""
    assert ShellPageTitle.for_view(nil) == ""
  end

  test "no title contains its page's module name" do
    offenders =
      for {_path, view} = route <- live_routes(),
          name = view |> Module.split() |> List.last() |> String.replace("Live", ""),
          # More than one capitalised word run together, such as "OrgMemory".
          name =~ ~r/[a-z][A-Z]/,
          String.contains?(ShellPageTitle.for_view(view), name),
          do: route

    assert offenders == [], """
    These routes show their module's name in the phone top bar:
    #{describe_routes(offenders)}
    """
  end

  test "both agent sign-in pages are titled Agents" do
    assert ShellPageTitle.for_view(PlatformWeb.AgentClaudeLoginLive) == "Agents"
    assert ShellPageTitle.for_view(PlatformWeb.AgentChatgptLoginLive) == "Agents"
  end
end
