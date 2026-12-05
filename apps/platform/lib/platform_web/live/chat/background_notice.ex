defmodule PlatformWeb.ChatLive.BackgroundNotice do
  @moduledoc """
  What a person sees when a link leads to a background space (task 01a246e2
  stage 2, states X1-X3 of the plugins-and-agents direction).

  A background space belongs to a runtime plugin (`Platform.Plugins.Spaces`)
  and is never opened as a chat. `PlatformWeb.ChatLive.handle_params/3` asks
  `landing/3` before it subscribes, seats or reads anything:

    * `:hidden` (X3) - an external session, a space no known plugin owns, or
      a viewer who may not open the plugin's first live page, whether the
      plugin is on or not. ChatLive then takes exactly the
      missing-conversation path, so neither the plugin's name nor that the
      space is a plugin's is revealed.
    * `%{state: :open, ...}` (X1) - the plugin is on and the viewer holds its
      first live page's permission: "This conversation belongs to <Plugin>."
      with one button, "Open <Plugin>", to that page's `/m/<prefix>`.
    * `%{state: :unavailable}` (X2) - the plugin is known but not on (off or
      switched off) and the viewer holds the page permission recorded at its
      last successful load (`Platform.Plugins.page_access/1`): "This
      conversation belongs to a plugin that isn't available." with "Back to
      Chat". With no permission recorded the answer is `:hidden` (fail
      closed).

  The plugin's display name is its first live page's title, else its folder
  name humanized (`"summaries"` -> `"Summaries"`).

  Hidden is a people-surface rule, not a security boundary.
  """

  use PlatformWeb, :html

  alias Phoenix.LiveView.JS
  alias Platform.Access
  alias Platform.Plugins
  alias Platform.Plugins.Spaces

  @type notice ::
          %{state: :open, plugin: String.t(), path: String.t()}
          | %{state: :unavailable}

  @doc """
  The landing decision for `space` and a viewer with `access_scope`;
  `external?` is true for an external session. `nil` for anything but a
  background space (ChatLive opens it as usual). See the moduledoc.
  """
  @spec landing(map() | nil, Access.Scope.t() | nil, boolean()) :: nil | :hidden | notice()
  def landing(space, access_scope, external?)

  def landing(%{kind: "background"}, _access_scope, true), do: :hidden

  def landing(%{kind: "background"} = space, access_scope, _external?) do
    with name when is_binary(name) <- Spaces.owner_plugin(space),
         true <- Plugins.known?(name) do
      if Plugins.on?(name),
        do: open_notice(name, access_scope),
        else: unavailable_notice(name, access_scope)
    else
      _ -> :hidden
    end
  end

  def landing(_space, _access_scope, _external?), do: nil

  @doc """
  `socket` showing `notice` in place of the chat template (`render_with/2`):
  nothing is subscribed, seated or read for the space.
  """
  @spec show(Phoenix.LiveView.Socket.t(), notice()) :: Phoenix.LiveView.Socket.t()
  def show(socket, notice) do
    socket
    |> Phoenix.Component.assign(:background_notice, notice)
    |> Phoenix.Component.assign(:page_title, page_title(notice))
    |> Phoenix.Component.assign(:current_participant, nil)
    |> Phoenix.LiveView.render_with(&page/1)
  end

  @doc """
  `socket` back on its own template (`render`, the LiveView's `render/1`)
  after a notice was shown; unchanged when none was.
  """
  @spec clear(Phoenix.LiveView.Socket.t(), (map() -> term())) :: Phoenix.LiveView.Socket.t()
  def clear(%{assigns: %{background_notice: notice}} = socket, render) when not is_nil(notice) do
    socket
    |> Phoenix.Component.assign(:background_notice, nil)
    |> Phoenix.LiveView.render_with(render)
  end

  def clear(socket, _render), do: socket

  defp open_notice(name, access_scope) do
    case Plugins.live_pages(name) do
      [%{prefix: prefix, module: key, permission: permission} = page | _]
      when is_binary(prefix) and is_atom(key) and is_binary(permission) ->
        if Access.module_access?(access_scope, key, permission) do
          %{state: :open, plugin: page_title(page, name), path: "/m/" <> prefix}
        else
          :hidden
        end

      _ ->
        :hidden
    end
  end

  # X2 only for a viewer who could have used the plugin: its live pages are
  # gone while it is off, so the permission comes from its last load.
  defp unavailable_notice(name, access_scope) do
    with %{permission: permission, guest_admissible: guest_ok} <- Plugins.page_access(name),
         %Access.Scope{} <- access_scope,
         true <- Access.holds_anywhere?(access_scope, permission),
         true <- guest_ok or not Access.Scope.guest?(access_scope) do
      %{state: :unavailable}
    else
      _ -> :hidden
    end
  end

  defp page_title(%{title: title}, _name) when is_binary(title) and title != "", do: title
  defp page_title(_page, name), do: Spaces.humanize(name)

  @doc "The browser title while a notice shows."
  @spec page_title(notice()) :: String.t()
  def page_title(%{state: :open, plugin: plugin}), do: plugin
  def page_title(%{state: :unavailable}), do: "Chat"

  @doc """
  The whole page ChatLive renders (through `render_with/2`) while a notice
  shows, in place of the chat template: no chat of the space is rendered.
  """
  def page(assigns) do
    ~H"""
    <.notice notice={@background_notice} />
    """
  end

  attr(:notice, :map, required: true)

  @doc "The X1 / X2 page: one heading, focused on arrival, and one button."
  def notice(assigns) do
    ~H"""
    <section
      class="flex w-full min-w-0 justify-center overflow-x-hidden px-4 py-10 sm:py-16"
      data-role="background-notice"
      data-state={@notice.state}
    >
      <div class="w-full min-w-0 max-w-md">
        <h1
          id="background-notice-heading"
          tabindex="-1"
          phx-mounted={JS.focus()}
          class="text-lg font-semibold text-base-content break-words focus:outline-none"
        >
          {heading(@notice)}
        </h1>
        <.link
          :if={@notice.state == :open}
          navigate={@notice.path}
          class="btn btn-primary mt-6 h-auto min-h-11 max-w-full whitespace-normal break-words"
          data-role="background-notice-open"
        >
          Open {@notice.plugin}
        </.link>
        <.link
          :if={@notice.state == :unavailable}
          navigate="/chat"
          class="btn mt-6 h-auto min-h-11 max-w-full"
          data-role="background-notice-back"
        >
          Back to Chat
        </.link>
      </div>
    </section>
    """
  end

  defp heading(%{state: :open, plugin: plugin}), do: "This conversation belongs to #{plugin}."

  defp heading(%{state: :unavailable}),
    do: "This conversation belongs to a plugin that isn't available."
end
