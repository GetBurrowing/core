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

  # Canvases to show come from the page's query (`?c1=<id>&c2=<id>&c3=<id>`):
  # the fixture creates nothing, so the test or the person checking the page
  # names the canvases.
  @canvas_keys ~w(c1 c2 c3)

  @impl true
  def mount(_params, session, socket) do
    query = if is_map(session["query"]), do: session["query"], else: %{}

    canvases =
      for key <- @canvas_keys, id = query[key], is_binary(id), do: {key, id}

    {:ok,
     socket
     |> assign(:notes, @notes)
     |> assign(:user_id, session["user_id"])
     |> assign(:canvases, canvases)}
  end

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
      <section :for={{key, id} <- @canvases} id={"kit-probe-canvas-" <> key} class="kit-probe-section">
        <Platform.Plugins.Kit.canvas
          socket={@socket}
          id={key}
          canvas_id={id}
          user_id={@user_id}
          class="kit-probe-canvas"
        />
      </section>
    </div>
    """
  end
end
