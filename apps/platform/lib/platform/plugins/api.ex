defmodule Platform.Plugins.Api do
  @moduledoc """
  The runtime plugin API version and the notes that say what each version
  removed or deprecated (task 01a25b38,
  `0065-runtime-plugins.md § 14. Plugin API version`).

  ## The version

  `current/0` is one integer. Version 1 is the plugin API as of task
  01a25b38: the `Platform.Extension` callbacks a runtime plugin may
  implement (`Platform.Plugins.Contract.plugin_callbacks/0`) together with
  the `Platform.Plugins.*` functions a plugin calls. A plugin declares the
  version it was written for with the optional `plugin_api/0` callback; a
  plugin that omits it is treated as written for version 1, so every plugin
  that loaded before the callback existed keeps loading.

  The check is one comparison of two integers at load
  (`Platform.Plugins.Loader.Checks.check_api/2`). It keys on the declared
  number only, never on who wrote the plugin or how it arrived, so it works
  unchanged for a plugin written on the install, pushed from another
  install or, later, taken from a shared directory.

  ## The notes

  `notes/0` lists one entry per version that changed something a plugin may
  use:

    * `:version` — the plugin API version the change arrived in;
    * `:removed` — what that version removed: a callback as `{name, arity}`,
      or a core function as the string `"Module.fun/arity"` (for example
      `"Platform.Plugins.Store.put/4"`). Any other string is a description
      for people and never matches a plugin;
    * `:deprecated` — what still works in that version and is removed by the
      next, in the same shapes;
    * `:what_breaks` — one line in plain words for an agent and an owner
      ("the inbox call changed"), never a signature. It is the text after
      `Off since the update to <version>:` on the plugin's row.

  A plugin written for version D on a core at version C is switched off when
  a note with D < version <= C removes something it implements or calls. A
  deprecation in any note up to C only warns: the plugin stays on, with one
  `Uses <thing>, which the next plugin API removes.` line per hit in its
  status. Version 1 has no notes.

  ## Raising the version

  Raise `@current` only when a change would break a plugin written for the
  previous version, and add the note for the new version in the same
  change. Adding an optional callback or a new function breaks nobody and
  needs no new version.

  ## Test seams

  `:plugins_api_current` and `:plugins_api_notes` (application env of
  `:platform`) replace `current/0` and `notes/0` in tests only, so a test can
  stand in for a core one version ahead. Production never sets them.
  """

  @current 1

  @typedoc "A removed or deprecated thing: a callback `{name, arity}` or a `\"Module.fun/arity\"` string."
  @type thing :: {atom(), arity()} | String.t()

  @typedoc "What one plugin API version removed and deprecated (see the moduledoc)."
  @type note :: %{
          version: pos_integer(),
          removed: [thing()],
          deprecated: [thing()],
          what_breaks: String.t()
        }

  @doc "The plugin API version this core implements."
  @spec current() :: pos_integer()
  def current, do: Application.get_env(:platform, :plugins_api_current, @current)

  @doc "The notes for every plugin API version that changed something (empty for version 1)."
  @spec notes() :: [note()]
  def notes, do: Application.get_env(:platform, :plugins_api_notes, [])

  @doc """
  The version a plugin's extension module declares through `plugin_api/0`,
  or 1 when it does not implement it. Returns `{:error, text}` when the
  callback raises or returns anything but a positive integer.
  """
  @spec declared(module()) :: {:ok, pos_integer()} | {:error, String.t()}
  def declared(module) do
    if function_exported?(module, :plugin_api, 0) do
      case module.plugin_api() do
        version when is_integer(version) and version > 0 ->
          {:ok, version}

        other ->
          {:error,
           "#{inspect(module)}.plugin_api/0 returned #{inspect(other, limit: 5)}, " <>
             "not a positive integer."}
      end
    else
      {:ok, 1}
    end
  rescue
    error -> {:error, "#{inspect(module)}.plugin_api/0 raised: " <> Exception.message(error)}
  catch
    kind, reason -> {:error, "#{inspect(module)}.plugin_api/0 #{kind}: #{inspect(reason)}"}
  end

  @doc "How a removed or deprecated thing is named to people: `name/arity`, or the string as is."
  @spec label(thing()) :: String.t()
  def label({name, arity}) when is_atom(name) and is_integer(arity), do: "#{name}/#{arity}"
  def label(text) when is_binary(text), do: text
end
