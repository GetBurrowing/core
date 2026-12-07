defmodule Plugins.KitProbe.Page do
  @moduledoc false
  use Phoenix.LiveView

  @notes """
  # Keeping bees

  A colony needs a dry spot, morning sun and water nearby. Read the guide at https://example.com/a/very/long/path/about/keeping/bees/and/harvesting/honey/without/stings/in/the/first/season.html before you start.

  ## Frames and supers

  Check each frame for brood, pollen and capped honey.

  ### Inspection notes

  #### Spring

  ##### Early spring

  ###### First warm day

  | Colony | Frames of brood | Frames of honey | Queen seen | Temperament | Mites per 300 bees | Next inspection |
  |------|-----------------|-----------------|------------|-------------|--------------------|-----------------|
  | North | 6 | 4 | yes | calm | 2 | in seven days, weather permitting |
  | South | 3 | 7 | no | defensive | 5 | in three days, check for a new queen |

  ```elixir
  def honey_yield(frames, kilograms_per_frame), do: frames * kilograms_per_frame # a deliberately long line so the block scrolls sideways inside itself
  ```

  <script>window.kitProbeScriptRan = true</script>
  """

  @impl true
  def mount(_params, _session, socket), do: {:ok, assign(socket, :notes, @notes)}

  @impl true
  def render(assigns) do
    ~H"""
    <div id="kit-probe-root" class="kit-probe">
      <h1 class="kit-probe-title">Kit probe</h1>
      <section id="kit-probe-reading" class="kit-probe-section">
        <Platform.Plugins.Kit.markdown id="kit-probe-md-reading" text={@notes} density={:reading} />
      </section>
      <section id="kit-probe-compact" class="kit-probe-section">
        <Platform.Plugins.Kit.markdown id="kit-probe-md-compact" text={@notes} />
      </section>
    </div>
    """
  end
end
