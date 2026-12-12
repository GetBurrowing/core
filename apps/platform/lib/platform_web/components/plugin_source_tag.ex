defmodule PlatformWeb.Components.PluginSourceTag do
  @moduledoc """
  The source tag: the one mark that tells a person which runtime plugin put
  something in front of them (design canvas 01a265ab, "Signature element: the
  source tag"; task 01a25b38 stage 5).

  Core draws it, never the plugin. On an inbox item the name comes from the
  row's `source_type` (`"plugin:<name>"`, set by core when the plugin
  published, `Platform.Plugins.Inbox`) through `Platform.Plugins.display_name/1`,
  so it still names the plugin after the plugin goes off. The component takes
  no class, slot or style: a plugin cannot set, restyle or hide it.

  Look: base-200 fill, base-content text, a 1px border in core's border slot
  and the brand's badge corners (`--radius-selector`). It is not orange
  (action) and not teal (agents), and it is a `span`, never a control. It is
  `shrink-0 whitespace-nowrap`: it never truncates and never wraps away, which
  is safe because a plugin may not publish under a name over 24 characters
  (`Platform.Plugins.Inbox.check_display_name/1`).

  The same tag marks a plugin's bundled skill on the Skills page (canvas S7).

  Also here: the helpers an inbox row and the open item share for a plugin's
  item: its plugin, whether that plugin is on, the icon it may show and the
  line shown while it is off.
  """

  use Phoenix.Component

  alias Platform.Inbox.Item
  alias Platform.Plugins

  @fallback_icon "hero-puzzle-piece"

  attr(:name, :string, required: true, doc: "the plugin's display name, as core resolves it")

  @doc "The source tag for the plugin named `name`."
  def plugin_source_tag(assigns) do
    ~H"""
    <span
      class="inline-flex shrink-0 items-center whitespace-nowrap rounded-selector border border-edge bg-base-200 px-1.5 py-px text-[11px] font-medium leading-4 text-base-content"
      data-role="plugin-source-tag"
      phx-no-format
    >{@name}</span>
    """
  end

  @doc """
  The plugin folder name an inbox item belongs to (`"plugin:<name>"`), else
  nil for a core item.
  """
  @spec plugin(Item.t() | term()) :: String.t() | nil
  def plugin(%Item{source_type: "plugin:" <> name}) when name != "", do: name
  def plugin(_item), do: nil

  @doc "The plugin's display name, the tag's text."
  @spec display_name(String.t()) :: String.t()
  def display_name(name), do: Plugins.display_name(name)

  @doc "Whether plugin `name` is on right now."
  @spec on?(String.t()) :: boolean()
  def on?(name), do: Platform.Plugins.Registry.active_module(name) != nil

  @doc "The line an item shows while its plugin is off (canvas I8)."
  @spec off_line(String.t()) :: String.t()
  def off_line(name), do: "#{display_name(name)} is off, so this can't be acted on."

  @doc "The line an open item shows once its plugin deleted it (canvas I4)."
  @spec removed_line(String.t()) :: String.t()
  def removed_line(name), do: "This item was removed by #{display_name(name)}."

  @doc "The accessible name of a plugin item: `<Plugin>: <title>`."
  @spec accessible_name(String.t(), String.t() | nil) :: String.t()
  def accessible_name(name, title), do: "#{display_name(name)}: #{title}"

  @doc """
  The icon a plugin's item shows: the icon its plugin declared for the kind,
  unless that is one of core's kind icons (a plugin item may not borrow
  core's look), else a puzzle piece, which is also what an item of a plugin
  that is off shows.
  """
  @spec icon(Item.t()) :: String.t()
  def icon(%Item{kind: kind} = item) do
    name = plugin(item)

    case Platform.Extensions.inbox_kind(kind) do
      %{plugin: ^name, icon: icon} when is_binary(icon) and icon != "" ->
        if icon in core_icons(), do: @fallback_icon, else: icon

      _ ->
        @fallback_icon
    end
  end

  defp core_icons do
    ["hero-bell" | Enum.map(Item.core_kinds(), &PlatformWeb.Components.InboxItem.kind_icon/1)]
  end
end
