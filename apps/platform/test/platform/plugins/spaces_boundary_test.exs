defmodule Platform.Plugins.SpacesBoundaryTest do
  @moduledoc """
  The context boundary of background spaces (task 01a246e2 stage 2): chat
  storage lives in `Platform.Chat.OwnedSpaces`, keyed by an owner string, and
  `Platform.Plugins.Spaces` / `Platform.Plugins.Removal` only map a plugin to
  `"plugin:<name>"` and delegate. A second owner then reuses the Chat module
  instead of copying queries out of Plugins.

  A source check, because the property is about where code lives: neither
  plugin module may call the Repo or name a Chat schema.
  """
  use ExUnit.Case, async: true

  @plugin_files ~w(lib/platform/plugins/spaces.ex lib/platform/plugins/removal.ex)

  for file <- @plugin_files do
    test "#{file} runs no query and names no Chat schema" do
      source = File.read!(Path.join(File.cwd!(), unquote(file)))

      refute source =~ "Repo.", "#{unquote(file)} calls the Repo"
      refute source =~ "Platform.Repo"
      refute source =~ ~r/Chat\.Space\b/
      refute source =~ ~r/Chat\.\{[^}]*\bSpace\b/
      refute source =~ ~r/\bParticipant\b/
      refute source =~ "import Ecto.Query"
      refute source =~ ~r/\bfrom\(/
    end
  end

  test "the storage module is in the Chat context and owns the queries" do
    source = File.read!(Path.join(File.cwd!(), "lib/platform/chat/owned_spaces.ex"))
    assert source =~ "defmodule Platform.Chat.OwnedSpaces"
    assert source =~ "on_conflict: :nothing"
    assert source =~ "Repo.update_all"
  end
end
