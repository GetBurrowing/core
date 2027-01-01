defmodule Platform.Design.SpaceGoalContrastGuardTest do
  @moduledoc """
  The paint of the goal form and its clear dialog (task 01a2cdeb-95e6) in every
  variant of every shipped preset. The form is the same one on the Goal page and
  in the admin page's Edit dialog, and so is the clear dialog.

  | pair                                                       | floor |
  |------------------------------------------------------------|-------|
  | selected "Check progress" choice: primary on its tint      | 4.5   |
  | its outline: primary on base-100, base-200                 | 3     |
  | Clear goal, outlined: error on base-100                    | 4.5   |
  | Clear goal, hovered: error-content on error                | 4.5   |
  | the clear dialog's text: --subtle on base-100 (painted)    | 4.5   |

  The tint is an opaque mix over base-100. `bg-primary/10` would look the same on
  base-100, but the phone page's form stands on base-200, where it does not reach
  4.5 in three light variants.
  """
  use ExUnit.Case, async: true

  alias Platform.Design.PaintedComposite
  alias Platform.Design.PaintedMix
  alias Platform.Design.WcagContrast, as: W
  alias Platform.Theming.ContrastPairs
  alias Platform.Theming.Presets

  @source Path.expand(
            "../../../lib/platform_web/live/chat/partials/space_goal_page.ex",
            __DIR__
          )
  @tint ~r/has-checked:bg-\[color-mix\(in_srgb,var\(--color-primary\)_(\d+)%,var\(--color-base-100\)\)\]/

  defp variants do
    for preset <- Presets.all(), {mode, variant} <- preset.variants do
      c = fn slot -> variant.colors |> Map.fetch!(slot) |> W.hex() end
      {"#{preset.id} #{mode}", c, variant.subtle}
    end
  end

  test "the selected choice is tinted, and its text and outline can be read on it" do
    source = File.read!(@source)
    assert [[_, strength]] = Regex.scan(@tint, source)

    assert source =~
             "has-checked:border-primary has-checked:font-semibold has-checked:text-primary"

    for {name, c, _subtle} <- variants() do
      primary = c.("--color-primary")
      bytes = &PaintedMix.bytes/1
      ground = bytes.(c.("--color-base-100"))

      for pixel <- PaintedMix.candidates(bytes.(primary), ground, String.to_integer(strength)) do
        ratio = W.contrast(primary, PaintedMix.from_bytes(pixel))
        assert ratio >= ContrastPairs.aa_text(), "#{name}: #{ratio} on the tint"
      end

      for around <- ~w(--color-base-100 --color-base-200),
          do: assert(W.contrast(primary, c.(around)) >= ContrastPairs.non_text(), name)
    end
  end

  test "the clear dialog's button and text can be read" do
    for {name, c, subtle} <- variants() do
      base = c.("--color-base-100")
      assert W.contrast(c.("--color-error"), base) >= ContrastPairs.aa_text(), name

      assert W.contrast(c.("--color-error-content"), c.("--color-error")) >=
               ContrastPairs.aa_text(),
             name

      {ratio, _} = PaintedComposite.contrast_min(c.("--color-base-content"), base, subtle)
      assert ratio >= ContrastPairs.aa_text(), "#{name}: #{ratio}"
    end
  end
end
