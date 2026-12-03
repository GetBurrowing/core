defmodule PlatformWeb.AdminHeadquartersLive do
  @moduledoc """
  `/admin/headquarters`, on a location install (task 01a23287 stage 5, ADR
  0062): the headquarters link and exactly what headquarters received,
  painted to the visual direction canvas 01a2328b rev 1 (node `md`).

    * "Headquarters": the link line ("Linked to <HQ> · linked by
      <operator> on <date>", or "Unlinked by <operator> on <date>"), the
      last update to headquarters (current, ▲ late, ✕ failing) and "Not
      sending to headquarters right now." when it is not.
    * "What headquarters receives": "All channels, pages and journal", the
      "Never sent:" line, each active limit ("ⓘ Limited: <category> · set
      by <who> on <date>", a space limit as "1 space", never its name) and
      the limit controls: "Limit" / "Remove limit" per channel and for the
      messages, journal and pages categories. Every change goes through
      `Platform.Rollup.Limits`, which refuses a non-admin.
    * "Received by headquarters": the ledger, one row per accepted push,
      "<date> · <N> items sent" with "View" (the exact bytes POSTed), and
      "Export what headquarters received", the screen's one primary action.

  The route exists only on a location install (`RollupRoleGate`). The
  `:admin` ModuleGate admits it; this view also re-checks
  `Platform.Tenancy.root_admin?/1` on mount and on every event, as
  `PlatformWeb.AdminUpdatesLive` does. Shape and `assign_async` after
  `AdminUpdatesLive`.
  """

  use PlatformWeb, :live_view

  import PlatformWeb.Components.RollupComponents

  alias Platform.Chat
  alias Platform.Repo
  alias Platform.Rollup.{Limits, Status}
  alias Platform.Tenancy

  @categories [{"messages", "Messages"}, {"journal", "Journal"}, {"pages", "Pages"}]

  @never_sent "direct messages, group messages, private notes, meeting transcripts, vault and credentials, mail and calendar, files"

  @doc "The \"Never sent:\" classes, verbatim."
  def never_sent, do: @never_sent

  @impl true
  def mount(_params, _session, socket) do
    if root?(socket) do
      {:ok,
       socket
       |> assign(:page_title, "Headquarters")
       |> assign(:categories, @categories)
       |> assign(:never_sent, @never_sent)
       |> load()}
    else
      {:ok,
       socket
       |> put_flash(:error, "Only this install's admin can manage headquarters.")
       |> redirect(to: ~p"/admin")}
    end
  end

  @impl true
  def handle_event(event, params, socket) do
    if root?(socket) do
      handle_admin_event(event, params, socket)
    else
      {:noreply, put_flash(socket, :error, "Only this install's admin can change limits.")}
    end
  end

  defp handle_admin_event("limit", %{"category" => category} = params, socket) do
    actor = socket.assigns[:current_user_record]

    case Limits.set(actor, category, Map.get(params, "target_id")) do
      {:ok, _} -> {:noreply, load(socket)}
      {:error, _} -> {:noreply, put_flash(socket, :error, "That limit couldn't be set.")}
    end
  end

  defp handle_admin_event("remove_limit", %{"id" => id}, socket) do
    case Limits.clear(socket.assigns[:current_user_record], id) do
      {:ok, _} -> {:noreply, load(socket)}
      {:error, _} -> {:noreply, put_flash(socket, :error, "That limit couldn't be removed.")}
    end
  end

  defp handle_admin_event(_event, _params, socket), do: {:noreply, socket}

  @impl true
  def handle_info(_msg, socket), do: {:noreply, socket}

  defp load(socket) do
    now = DateTime.utc_now()
    hq = Status.headquarters(now: now)
    limits = (hq && hq.limits) || []

    socket
    |> assign(:now, now)
    |> assign(:hq, hq)
    |> assign(:limits, limits)
    |> assign(:channels, channels(limits))
    |> assign(
      :category_limits,
      Map.new(Enum.filter(limits, &(&1.category != "space")), &{&1.category, &1})
    )
    |> assign_async(:ledger, fn -> {:ok, %{ledger: Status.received()}} end)
  end

  # The channels the feed carries, by name, each with its active limit.
  defp channels(limits) do
    by_target = Map.new(Enum.filter(limits, &(&1.category == "space")), &{&1.target_id, &1})

    Chat.rollup_eligible_spaces_query()
    |> Repo.all()
    |> Enum.sort_by(&String.downcase(&1.name || ""))
    |> Enum.map(&%{id: &1.id, name: &1.name, limit: Map.get(by_target, &1.id)})
  end

  @doc "A limit's category in words: a space limit is \"1 space\", never its name."
  def category_words("space"), do: "1 space"
  def category_words(category), do: category

  defp root?(socket), do: Tenancy.root_admin?(socket.assigns[:current_user_record])
end
