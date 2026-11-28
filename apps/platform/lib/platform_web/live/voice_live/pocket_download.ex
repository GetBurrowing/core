defmodule PlatformWeb.VoiceLive.PocketDownload do
  @moduledoc """
  The natural (Pocket) voice on the Voice tab's device path, beyond picking
  it (task 01a22398 stage 4):

    * the one-time offer: shown while the phone lists Pocket voices, the
      chosen voice is a system one, and the person has not answered it on
      this device (`offer_done`, kept by the hook in ClientState). Showing
      it changes nothing; only "download" picks the default Pocket voice,
      through the same path as a pick in the sheet;
    * download state for the chosen Pocket voice: progress from
      `voice_native_model`, a short "ready" moment when it finishes, and a
      stopped state (`failed`, or the hook's `voice_native_model_stalled`
      after 30 s with no bytes) with a retry that calls `prepareModel` again;
    * sizes and removal: the engine's size and each Pocket voice's, and
      removing a downloaded voice or the whole engine. A removed choice
      falls to the first system voice the phone lists (the picker's best,
      never a novelty voice).

  Pure socket helpers, called from `PlatformWeb.VoiceLive`.
  """

  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [push_event: 3]

  @ready_ms 4_000

  @doc "The assigns this module owns."
  def mount(socket) do
    socket
    |> assign(:native_engine, nil)
    |> assign(:native_offer_done?, false)
    |> assign(:native_pocket_ready, nil)
    |> assign(:native_pocket_stalled?, false)
    |> assign(:native_ready_ref, nil)
  end

  @doc "The engine entry from `voice_native_voices`, or nil."
  def engine_entry(%{"size" => size} = engine) when is_integer(size) and size >= 0,
    do: %{size: size, downloaded: engine["downloaded"] == true}

  def engine_entry(_engine), do: nil

  @doc "A neural row's size and what is on the phone, when the phone sent them."
  def footprint(%{quality: "neural"} = entry, %{"size" => size} = v)
      when is_integer(size) and size >= 0 do
    Map.merge(entry, %{
      size: size,
      downloaded: v["downloaded"] == true,
      removable: v["removable"] == true
    })
  end

  def footprint(entry, _v), do: entry

  @doc "`voice_native_voices`: the engine and whether the offer was answered."
  def voices_listed(socket, params) do
    socket
    |> assign(:native_engine, engine_entry(params["engine"]))
    |> assign(:native_offer_done?, params["offer_done"] == true)
  end

  @doc "The chosen voice's row when it is a Pocket voice."
  def current_pocket(%{assigns: assigns}) do
    Enum.find(assigns.native_voices, &(&1.id == assigns.native_voice and &1.quality == "neural"))
  end

  @doc """
  `voice_native_model` arrived with `model`: the stall clears on any news, and
  a download or load that finishes shows "ready" for a few seconds.
  """
  def model_changed(socket, model) do
    before = socket |> current_pocket() |> model_state()
    socket = assign(socket, :native_pocket_stalled?, false)

    if model.state == "ready" and before in ~w(downloading compiling),
      do: flash_ready(socket),
      else: socket
  end

  defp model_state(%{model: %{state: state}}), do: state
  defp model_state(_row), do: nil

  defp flash_ready(socket) do
    ref = make_ref()
    Process.send_after(self(), {:pocket_ready_clear, ref}, ready_ms())

    socket
    |> assign(:native_pocket_ready, socket.assigns.native_voice)
    |> assign(:native_ready_ref, ref)
  end

  defp ready_ms, do: Application.get_env(:platform, :voice_pocket_ready_ms, @ready_ms)

  @doc "The ready moment's timer."
  def ready_cleared(%{assigns: %{native_ready_ref: ref}} = socket, ref),
    do: socket |> assign(:native_pocket_ready, nil) |> assign(:native_ready_ref, nil)

  def ready_cleared(socket, _stale), do: socket

  @doc "The hook saw no bytes for 30 s while the chosen Pocket voice downloads."
  def stalled(socket) do
    case current_pocket(socket) do
      %{model: %{state: "downloading"}} -> assign(socket, :native_pocket_stalled?, true)
      _ -> socket
    end
  end

  @doc "Retry a stopped or failed download of the chosen Pocket voice."
  def retry(socket) do
    case current_pocket(socket) do
      %{id: id} ->
        socket
        |> assign(:native_pocket_stalled?, false)
        |> push_event("voice_native_prepare", %{id: id})

      nil ->
        socket
    end
  end

  @doc """
  A pick (from the sheet or the offer): the picked voice is sent to the
  phone; a Pocket pick also answers the offer for good.
  """
  def pick(socket, id) do
    socket =
      socket
      |> assign(:native_voice, id)
      |> assign(:native_voice_missing?, false)
      |> assign(:native_pocket_missing?, false)
      |> assign(:native_pocket_stalled?, false)
      |> push_event("voice_native_voice", %{id: id})

    if neural?(socket, id), do: offer_done(socket, "accepted"), else: socket
  end

  @doc "The offer's buttons: `download` picks the default Pocket voice; `dismiss` hides it."
  def offer(socket, "download") do
    case default_pocket(socket) do
      %{id: id} -> pick(socket, id)
      nil -> socket
    end
  end

  def offer(socket, "dismiss"), do: offer_done(socket, "dismissed")
  def offer(socket, _choice), do: socket

  defp offer_done(socket, choice) do
    if socket.assigns.native_offer_done? do
      socket
    else
      socket
      |> assign(:native_offer_done?, true)
      |> push_event("voice_native_offer_done", %{choice: choice})
    end
  end

  @doc "Remove one downloaded Pocket voice the phone marked removable."
  def remove_voice(socket, id) do
    case Enum.find(socket.assigns.native_voices, &(&1.id == id and &1[:removable] == true)) do
      nil ->
        socket

      _row ->
        socket
        |> fall_back_if(&(&1 == id))
        |> push_event("voice_native_remove_voice", %{id: id})
    end
  end

  @doc "Remove the whole engine, when it is on the phone."
  def remove_engine(%{assigns: %{native_engine: %{downloaded: true}}} = socket) do
    socket
    |> fall_back_if(&neural?(socket, &1))
    |> assign(:native_engine, %{socket.assigns.native_engine | downloaded: false})
    |> push_event("voice_native_remove_engine", %{})
  end

  def remove_engine(socket), do: socket

  # The chosen voice is going: the first system voice reads from now on.
  defp fall_back_if(socket, going?) do
    with true <- going?.(socket.assigns.native_voice),
         %{id: id} <- Enum.find(socket.assigns.native_voices, &(&1.quality != "neural")) do
      pick(socket, id)
    else
      _ -> socket
    end
  end

  defp neural?(socket, id),
    do: Enum.any?(socket.assigns.native_voices, &(&1.id == id and &1.quality == "neural"))

  @doc "The Pocket voice the offer plays and downloads: the first listed (the default)."
  def default_pocket(%{assigns: assigns}), do: default_pocket(assigns.native_voices)

  def default_pocket(voices) when is_list(voices),
    do: Enum.find(voices, &(&1.quality == "neural"))
end
