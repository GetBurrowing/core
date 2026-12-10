defmodule PlatformWeb.CoreComponentsFlashTest do
  @moduledoc """
  The server flash toast in the iOS app (task 01a23377 stage 2). The root
  viewport is `viewport-fit=cover`, so a toast pinned at daisyUI's
  `toast-top` sat under the status bar, where its close control could not
  be tapped, and nothing ever cleared a server flash.

    * every flash container sits `env(safe-area-inset-top)` plus daisyUI's
      1rem below the top, and `env(safe-area-inset-right)` plus 1rem in;
    * the server flashes (#flash-info, #flash-error) carry the
      FlashAutoDismiss hook, which runs their own phx-click after a delay;
    * the reconnect toasts (#client-error, #server-error) do not: the app.js
      reconnect controller owns them.
  """
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest, only: [rendered_to_string: 1]

  @top "top-[calc(env(safe-area-inset-top)+1rem)]"
  @end_ "end-[calc(env(safe-area-inset-right)+1rem)]"

  defp flash_group(flash) do
    %{flash: flash}
    |> PlatformWeb.Layouts.flash_group()
    |> rendered_to_string()
    |> LazyHTML.from_fragment()
  end

  defp container(doc, id) do
    [node] = doc |> LazyHTML.query("##{id}") |> Enum.to_list()
    node
  end

  defp attr(node, name), do: node |> LazyHTML.attribute(name) |> List.first()

  test "a server flash sits inside the top safe area and carries the auto-dismiss hook" do
    doc = flash_group(%{"info" => "Saved", "error" => "Event is no longer available."})

    for id <- ~w(flash-info flash-error client-error server-error) do
      classes = doc |> container(id) |> attr("class") |> String.split()
      assert @top in classes, "##{id} is not offset by the top safe area: #{inspect(classes)}"
      assert @end_ in classes, "##{id} is not offset by the right safe area: #{inspect(classes)}"
    end

    for id <- ~w(flash-info flash-error) do
      assert doc |> container(id) |> attr("phx-hook") == "FlashAutoDismiss",
             "##{id} does not carry the auto-dismiss hook"
    end

    for id <- ~w(client-error server-error) do
      assert doc |> container(id) |> attr("phx-hook") == nil,
             "##{id} must stay with the reconnect controller"
    end
  end

  # On iPad (lg) the calendar's details column is a flex item with
  # `z-index: 60` (app.css `.cal-details`), and a flex item's z-index stacks
  # even while it is `position: static`, so it covered the toast and its
  # close control. The toast must stack above that column.
  test "the toast stacks above the calendar details column" do
    css = File.read!(Path.expand("../../../assets/css/app.css", __DIR__))
    [_, details_z] = Regex.run(~r/\.cal-details \{[^}]*?z-index: (\d+);/s, css)

    classes =
      flash_group(%{"error" => "Event is no longer available."})
      |> container("flash-error")
      |> attr("class")
      |> String.split()

    toast_z =
      Enum.find_value(classes, fn class ->
        case Regex.run(~r/^z-(?:\[(\d+)\]|(\d+))$/, class) do
          [_, n] -> String.to_integer(n)
          [_, "", n] -> String.to_integer(n)
          _ -> nil
        end
      end)

    assert toast_z > String.to_integer(details_z),
           "the toast's z (#{inspect(toast_z)}) must exceed .cal-details' #{details_z}"
  end
end
