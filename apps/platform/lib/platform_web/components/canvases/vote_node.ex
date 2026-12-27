defmodule PlatformWeb.Components.Canvases.VoteNode do
  @moduledoc """
  The rendered body of a `vote` canvas node (task 01a2b8c9;
  `Platform.Chat.Canvas.Kinds.Vote` renders this and nothing else).

  ## Why a LiveComponent

  The node shows rows from `canvas_responses`, not from the document: the
  tally per choice, the viewer's own choice and the attributed feedback. A
  function component re-runs on every canvas patch, so loading those in
  `render/1` would query per patch per node, and threading a preload through
  every call site that renders a canvas document is the alternative
  `Kinds.Prototype` already rejected. `update/2` loads once, and again only
  when the node's `proposal_key`, the canvas or the actor changes, or when a
  refresh arrives.

  It also handles its own `vote` and `feedback` events (`phx-target={@myself}`),
  so the write path is the same in a chat space and on the standalone
  `/canvases/:id` page, and neither host's `canvas_action_click` /
  `canvas_form_submit` handling changes. Authority comes from `@canvas_id`,
  which the host's renderer set from the canvas it rendered, and the node id;
  `Platform.Chat.CanvasResponses` reads the proposal key and choices off the
  stored document and re-checks access on every write.

  ## Live refresh across viewers

  A write broadcasts `{:canvas_responses_changed, canvas_id, proposal_key}` on
  the canvas topic. Every host that renders canvases is subscribed to that
  topic and calls `refresh/1`, which `send_update`s every instance of this
  component the LiveView process has mounted for that canvas. The instances
  are recorded in the process dictionary in `update/2` (a component always
  runs inside its LiveView's process); an id whose component has since gone
  costs one debug log line in `send_update`, nothing else.
  """

  use PlatformWeb, :live_component

  alias Platform.Chat.CanvasResponse
  alias Platform.Chat.CanvasResponses
  alias PlatformWeb.Components.ChatHelpers

  @doc """
  Reload every vote node the calling LiveView process renders for
  `canvas_id`. Call from a host's `handle_info` for
  `{:canvas_responses_changed, canvas_id, _proposal_key}`.
  """
  @spec refresh(binary()) :: :ok
  def refresh(canvas_id) when is_binary(canvas_id) do
    for id <- Process.get(registry_key(canvas_id), MapSet.new()) do
      send_update(__MODULE__, id: id, refresh: true)
    end

    :ok
  end

  def refresh(_canvas_id), do: :ok

  defp registry_key(canvas_id), do: {__MODULE__, :instances, canvas_id}

  defp register(id, canvas_id) when is_binary(canvas_id) do
    key = registry_key(canvas_id)
    Process.put(key, MapSet.put(Process.get(key, MapSet.new()), id))
  end

  defp register(_id, _canvas_id), do: :ok

  @impl true
  def mount(socket) do
    {:ok,
     assign(socket,
       load_key: nil,
       summary: empty_summary(),
       can_respond?: false,
       feedback_error: nil
     )}
  end

  @impl true
  def update(%{refresh: true}, socket), do: {:ok, load(socket)}

  def update(assigns, socket) do
    node = assigns.node
    props = node["props"] || %{}
    canvas_id = assigns[:canvas_id]
    actor = assigns[:actor]
    key = {canvas_id, props["proposal_key"], actor}

    register(assigns.id, canvas_id)

    socket =
      socket
      |> assign(:id, assigns.id)
      |> assign(:node, node)
      |> assign(:props, props)
      |> assign(:canvas_id, canvas_id)
      |> assign(:actor, actor)
      |> assign_new(:feedback_form, fn -> blank_form(assigns.id) end)

    socket =
      if socket.assigns.load_key == key do
        socket
      else
        socket
        |> assign(:load_key, key)
        |> assign(:can_respond?, CanvasResponses.can_respond?(actor, canvas_id))
        |> load()
      end

    {:ok, socket}
  end

  defp load(socket) do
    %{canvas_id: canvas_id, props: props, actor: actor} = socket.assigns

    summary =
      if is_binary(canvas_id) and is_binary(props["proposal_key"]),
        do: CanvasResponses.proposal_summary(canvas_id, props["proposal_key"], user_id(actor)),
        else: empty_summary()

    assign(socket, :summary, summary)
  end

  defp empty_summary, do: %{tallies: %{}, total_votes: 0, my_choice: nil, feedback: []}

  defp user_id({:user, id}) when is_binary(id), do: id
  defp user_id(_), do: nil

  defp blank_form(id), do: to_form(%{"body" => ""}, as: :feedback, id: "#{id}-feedback")

  @impl true
  def handle_event("vote", %{"choice" => choice}, socket) do
    %{actor: actor, canvas_id: canvas_id, node: node} = socket.assigns

    case CanvasResponses.cast_vote(actor, canvas_id, node["id"], choice) do
      {:ok, _response} -> {:noreply, load(socket)}
      {:error, _reason} -> {:noreply, socket}
    end
  end

  def handle_event("feedback", %{"feedback" => %{"body" => body}}, socket) do
    %{actor: actor, canvas_id: canvas_id, node: node, id: id} = socket.assigns

    case CanvasResponses.add_feedback(actor, canvas_id, node["id"], body) do
      {:ok, _response} ->
        {:noreply, socket |> assign(feedback_form: blank_form(id), feedback_error: nil) |> load()}

      {:error, reason} ->
        {:noreply,
         assign(socket,
           feedback_form: to_form(%{"body" => body}, as: :feedback, id: "#{id}-feedback"),
           feedback_error: feedback_error(reason)
         )}
    end
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  defp feedback_error(%Ecto.Changeset{} = changeset) do
    if Keyword.has_key?(changeset.errors, :body) and
         String.length(to_string(Ecto.Changeset.get_change(changeset, :body) || "")) > 0,
       do: "Feedback can be at most #{CanvasResponse.max_body()} characters.",
       else: "Write something before sending."
  end

  defp feedback_error(:feedback_closed), do: "Feedback is closed on this proposal."
  defp feedback_error(_), do: "You can't leave feedback here."

  @impl true
  def render(assigns) do
    props = assigns.props
    summary = assigns.summary

    choices =
      props
      |> Map.get("choices")
      |> List.wrap()
      |> Enum.filter(&match?(%{"value" => v} when is_binary(v), &1))
      |> Enum.map(fn choice ->
        count = Map.get(summary.tallies, choice["value"], 0)

        %{
          label: choice["label"] || choice["value"],
          value: choice["value"],
          count: count,
          percent: percent(count, summary.total_votes),
          selected?: summary.my_choice == choice["value"]
        }
      end)

    assigns =
      assigns
      |> assign(:choices, choices)
      |> assign(:feedback_open?, CanvasResponses.feedback_open?(props))
      |> assign(:viewer_id, user_id(assigns.actor))

    ~H"""
    <section
      id={@id}
      class={[
        "rounded-xl border border-edge bg-base-100 p-4 space-y-3",
        @props["class_overrides"]
      ]}
      data-role="canvas-vote"
      data-proposal-key={@props["proposal_key"]}
      data-can-respond={to_string(@can_respond?)}
    >
      <header :if={@props["title"] || @props["description"]} class="space-y-1">
        <h3 :if={@props["title"]} class="text-sm font-semibold text-base-content">
          {@props["title"]}
        </h3>
        <%!-- pre-line on an inner span: the formatter puts the text on its
             own line, and pre-line on the <p> would render that newline. --%>
        <p :if={@props["description"]} class="text-sm text-base-content">
          <span class="whitespace-pre-line">{@props["description"]}</span>
        </p>
      </header>

      <div class="flex flex-col gap-2" role="group" aria-label={@props["title"] || "Vote"}>
        <button
          :for={choice <- @choices}
          type="button"
          phx-click="vote"
          phx-value-choice={choice.value}
          phx-target={@myself}
          disabled={not @can_respond?}
          aria-pressed={to_string(choice.selected?)}
          data-role="canvas-vote-choice"
          data-choice={choice.value}
          data-selected={to_string(choice.selected?)}
          class={[
            "relative flex min-h-11 w-full items-center gap-3 overflow-hidden rounded-field border px-3 py-2 text-left text-sm transition",
            choice.selected? && "border-primary text-base-content",
            !choice.selected? && "border-edge text-base-content",
            @can_respond? && "cursor-pointer hover:bg-base-200",
            !@can_respond? && "cursor-default"
          ]}
        >
          <span
            class={[
              "absolute inset-y-0 left-0 transition-[width]",
              choice.selected? && "bg-primary/10",
              !choice.selected? && "bg-base-200"
            ]}
            style={"width: #{choice.percent}%"}
            aria-hidden="true"
          >
          </span>
          <span
            class={[
              "relative size-4 shrink-0",
              choice.selected? && "hero-check-circle-solid text-primary",
              !choice.selected? && "hero-stop-circle text-subtle"
            ]}
            aria-hidden="true"
          >
          </span>
          <span class="relative min-w-0 flex-1 truncate font-medium">{choice.label}</span>
          <span
            class="relative shrink-0 font-mono text-xs text-base-content"
            data-role="canvas-vote-tally"
            data-choice={choice.value}
            data-count={choice.count}
          >
            {choice.count}
          </span>
        </button>
      </div>

      <p class="text-xs text-neutral" data-role="canvas-vote-total">
        {vote_count_label(@summary.total_votes)}<span :if={@summary.my_choice}> · you voted <span class="font-medium text-base-content">{label_for(@choices, @summary.my_choice)}</span></span>
        <span :if={not @can_respond?}>
          · you can't vote here
        </span>
      </p>

      <div
        :if={@feedback_open? or @summary.feedback != []}
        class="space-y-2 border-t border-edge pt-3"
      >
        <p class="text-xs font-semibold uppercase tracking-widest text-base-content">
          Feedback
        </p>
        <ul :if={@summary.feedback != []} class="space-y-2" data-role="canvas-vote-feedback-list">
          <li
            :for={item <- @summary.feedback}
            id={"#{@id}-fb-#{item.id}"}
            class="rounded-field bg-base-200 px-3 py-2"
            data-role="canvas-vote-feedback-item"
            data-author-id={item.author_id}
          >
            <p class="flex items-baseline gap-2 text-xs">
              <span class="font-semibold text-base-content" data-role="canvas-vote-feedback-author">
                {item.author_name}<span
                  :if={item.author_id == @viewer_id}
                  class="font-normal text-neutral"
                > (you)</span>
              </span>
              <time class="text-neutral" datetime={DateTime.to_iso8601(item.inserted_at)}>
                {ChatHelpers.relative_time(item.inserted_at)}
              </time>
            </p>
            <p
              class="mt-0.5 text-sm text-base-content"
              data-role="canvas-vote-feedback-body"
            >
              <span class="whitespace-pre-line">{item.body}</span>
            </p>
          </li>
        </ul>

        <.form
          :if={@feedback_open?}
          for={@feedback_form}
          id={"#{@id}-feedback-form"}
          phx-submit="feedback"
          phx-target={@myself}
          class="space-y-2"
          data-role="canvas-vote-feedback-form"
        >
          <.input
            field={@feedback_form[:body]}
            type="textarea"
            rows="2"
            maxlength={CanvasResponse.max_body()}
            placeholder={@props["feedback_placeholder"] || "Leave feedback on this proposal"}
            disabled={not @can_respond?}
            aria-label="Feedback"
          />
          <p :if={@feedback_error} class="text-xs text-error" role="alert">{@feedback_error}</p>
          <div class="flex justify-end">
            <button
              type="submit"
              class="btn btn-sm btn-primary rounded-field"
              disabled={not @can_respond?}
              data-role="canvas-vote-feedback-submit"
            >
              Send feedback
            </button>
          </div>
        </.form>
      </div>
    </section>
    """
  end

  defp percent(_count, 0), do: 0
  defp percent(count, total), do: round(count * 100 / total)

  defp vote_count_label(1), do: "1 vote"
  defp vote_count_label(n), do: "#{n} votes"

  defp label_for(choices, value) do
    case Enum.find(choices, &(&1.value == value)) do
      %{label: label} -> label
      nil -> value
    end
  end
end
