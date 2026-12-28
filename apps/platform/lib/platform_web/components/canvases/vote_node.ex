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

  ## Native radios, an explicit Save vote, and unsaved input

  The choices are native `<input type="radio">`s in a `<fieldset>` whose
  `<legend>` is the proposal title, inside a form with a "Save vote" submit
  button, so the browser supplies the radio keyboard model (Tab in and out,
  arrows move the local selection) with no JS hook. Changing the selection
  writes nothing: only Save vote casts or changes the vote.

  Unsaved input lives in this component's assigns, never only in the DOM:
  both forms carry `phx-change`, so the pending selection (`:selected`) and
  the feedback draft (`:draft`) are on the server. A live refresh caused by
  someone else's vote re-renders from them, so it cannot put the radio back
  to the saved choice (and make Save vote save the wrong one) or drop draft
  text. The saved line keeps showing the SAVED vote until the server confirms
  a new one; a refused save keeps the pending selection for a retry.

  The radios' ids and `name` carry this component's id, which includes the
  host's render scope, so two rendered copies of one canvas (chat's panel
  and overlay) never share an id or a radio group. The vote and feedback
  forms are siblings, never nested.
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

  @feedback_failed "Couldn't send your feedback. Your text is kept; try again."
  @visibility "Everyone who can open this canvas sees your name and feedback, and agents can read it."

  @doc "The visibility line at the feedback box."
  def visibility_text, do: @visibility

  @doc "The line shown when a save was refused; names the vote still saved."
  @spec vote_error_text(String.t() | nil) :: String.t()
  def vote_error_text(nil), do: "Couldn't save your vote. Try again."

  def vote_error_text(previous),
    do: "Couldn't save your vote. Your previous vote (#{previous}) is still saved. Try again."

  @impl true
  def mount(socket) do
    {:ok,
     assign(socket,
       load_key: nil,
       summary: empty_summary(),
       can_respond?: false,
       selected: nil,
       draft: "",
       vote_error: nil,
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

  # The radio group's `name`; unique per rendered copy (see the moduledoc).
  defp radio_name(id), do: "choice-" <> id

  defp offered(socket, choice),
    do: is_binary(choice) and choice in CanvasResponses.choice_values(socket.assigns.props)

  # Pending selection only: writes nothing.
  @impl true
  def handle_event("vote_change", params, socket) do
    choice = params[radio_name(socket.assigns.id)]

    if offered(socket, choice),
      do: {:noreply, assign(socket, selected: choice, vote_error: nil)},
      else: {:noreply, socket}
  end

  def handle_event("vote", params, socket) do
    %{actor: actor, canvas_id: canvas_id, node: node, id: id} = socket.assigns
    choice = params[radio_name(id)] || socket.assigns.selected

    case choice && CanvasResponses.cast_vote(actor, canvas_id, node["id"], choice) do
      {:ok, _response} ->
        {:noreply, socket |> assign(selected: nil, vote_error: nil) |> load()}

      {:error, _reason} ->
        previous = label_for(socket.assigns.props, socket.assigns.summary.my_choice)

        {:noreply,
         assign(socket,
           selected: if(offered(socket, choice), do: choice, else: socket.assigns.selected),
           vote_error: vote_error_text(previous)
         )}

      nil ->
        {:noreply, socket}
    end
  end

  def handle_event("feedback_draft", %{"feedback" => %{"body" => body}}, socket),
    do: {:noreply, assign(socket, :draft, body)}

  def handle_event("feedback", %{"feedback" => %{"body" => body}}, socket) do
    %{actor: actor, canvas_id: canvas_id, node: node} = socket.assigns

    case CanvasResponses.add_feedback(actor, canvas_id, node["id"], body) do
      {:ok, _response} ->
        {:noreply, socket |> assign(draft: "", feedback_error: nil) |> load()}

      {:error, reason} ->
        # The typed text stays as the draft, so a failed send never loses it.
        {:noreply, assign(socket, draft: body, feedback_error: feedback_error(reason, body))}
    end
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  defp feedback_error(%Ecto.Changeset{} = changeset, body) do
    cond do
      not Keyword.has_key?(changeset.errors, :body) ->
        @feedback_failed

      String.trim(to_string(body)) == "" ->
        "Write something before sending."

      true ->
        "Feedback can be at most #{CanvasResponse.max_body()} characters. Your text is kept."
    end
  end

  defp feedback_error(_reason, _body), do: @feedback_failed

  @impl true
  def render(assigns) do
    props = assigns.props
    summary = assigns.summary
    checked = assigns.selected || summary.my_choice

    choices =
      props
      |> Map.get("choices")
      |> List.wrap()
      |> Enum.filter(&match?(%{"value" => v} when is_binary(v), &1))
      |> Enum.with_index()
      |> Enum.map(fn {choice, index} ->
        count = Map.get(summary.tallies, choice["value"], 0)

        %{
          input_id: "#{assigns.id}-choice-#{index}",
          label: choice["label"] || choice["value"],
          value: choice["value"],
          count: count,
          percent: percent(count, summary.total_votes),
          checked?: checked == choice["value"],
          saved?: summary.my_choice == choice["value"]
        }
      end)

    pending = assigns.selected && assigns.selected != summary.my_choice && assigns.selected

    assigns =
      assigns
      |> assign(:choices, choices)
      |> assign(:pending, pending)
      |> assign(:can_save?, assigns.can_respond? and is_binary(pending))
      |> assign(:radio_name, radio_name(assigns.id))
      # The radios carry their own per-copy `name`; the form struct is only
      # the vote form's identity.
      |> assign(:vote_form, to_form(%{}, as: :vote, id: "#{assigns.id}-vote"))
      |> assign(:feedback_open?, CanvasResponses.feedback_open?(props))
      |> assign(:viewer_id, user_id(assigns.actor))
      |> assign(:help, props["feedback_help"] || "What works, or what would you change?")
      |> assign(
        :feedback_form,
        to_form(%{"body" => assigns.draft}, as: :feedback, id: "#{assigns.id}-feedback")
      )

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
      <.form
        for={@vote_form}
        id={"#{@id}-vote-form"}
        phx-change="vote_change"
        phx-submit="vote"
        phx-target={@myself}
        class="space-y-3"
        data-role="canvas-vote-form"
      >
        <fieldset
          class="space-y-2"
          disabled={not @can_respond?}
          aria-describedby={@props["description"] && "#{@id}-description"}
          data-role="canvas-vote-choices"
        >
          <legend
            id={"#{@id}-title"}
            class={["mb-1 text-sm font-semibold text-base-content", !@props["title"] && "sr-only"]}
          >
            {@props["title"] || "Vote"}
          </legend>
          <%!-- pre-line on an inner span: the formatter puts the text on its
               own line, and pre-line on the <p> would render that newline. --%>
          <p
            :if={@props["description"]}
            id={"#{@id}-description"}
            class="mb-2 text-sm text-base-content"
          >
            <span class="whitespace-pre-line">{@props["description"]}</span>
          </p>
          <label
            :for={choice <- @choices}
            for={choice.input_id}
            data-role="canvas-vote-choice"
            data-choice={choice.value}
            data-selected={to_string(choice.checked?)}
            data-saved={to_string(choice.saved?)}
            class={[
              "relative flex min-h-11 w-full items-center gap-3 overflow-hidden rounded-field border px-3 py-2 text-sm text-base-content transition",
              "has-[:focus-visible]:outline-2 has-[:focus-visible]:outline-offset-2 has-[:focus-visible]:outline-primary",
              choice.checked? && "border-primary",
              !choice.checked? && "border-edge",
              @can_respond? && "cursor-pointer hover:bg-base-200",
              !@can_respond? && "cursor-default"
            ]}
          >
            <span
              class={[
                "absolute inset-y-0 left-0 transition-[width]",
                choice.checked? && "bg-primary/10",
                !choice.checked? && "bg-base-200"
              ]}
              style={"width: #{choice.percent}%"}
              aria-hidden="true"
            >
            </span>
            <input
              type="radio"
              id={choice.input_id}
              name={@radio_name}
              value={choice.value}
              checked={choice.checked?}
              class="radio radio-sm radio-primary relative shrink-0"
            />
            <span class="relative min-w-0 flex-1 truncate font-medium">{choice.label}</span>
            <span
              class="relative shrink-0 font-mono text-xs text-base-content"
              data-role="canvas-vote-tally"
              data-choice={choice.value}
              data-count={choice.count}
            >
              {choice.count}<span class="sr-only"> {if choice.count == 1, do: "vote", else: "votes"}</span>
            </span>
          </label>
        </fieldset>

        <%!-- Always rendered, so a screen reader is already watching it when
             "Saved" or the error line arrives. The saved line names the vote
             the SERVER holds; it changes only once a save is confirmed. --%>
        <div id={"#{@id}-status"} role="status" aria-live="polite" class="space-y-0.5 text-sm">
          <p :if={@summary.my_choice} class="text-base-content" data-role="canvas-vote-saved">
            Your vote: <span class="font-semibold">{label_for(@props, @summary.my_choice)}</span>
            · Saved
          </p>
          <p :if={@vote_error} class="font-medium text-error" data-role="canvas-vote-error">
            {@vote_error}
          </p>
        </div>
        <p :if={@pending} class="text-sm text-base-content" data-role="canvas-vote-pending">
          Not saved yet: <span class="font-semibold">{label_for(@props, @pending)}</span>
        </p>
        <p
          :if={@can_respond? && !@pending}
          class="text-xs text-subtle"
          data-role="canvas-vote-change-hint"
        >
          Choose an option, then Save vote
        </p>

        <div class="flex items-center justify-between gap-3">
          <p class="text-xs text-subtle" data-role="canvas-vote-total">
            {vote_count_label(@summary.total_votes)}<span :if={not @can_respond?}> · you can't vote here</span>
          </p>
          <button
            :if={@can_respond?}
            type="submit"
            class="btn btn-sm btn-primary rounded-field"
            disabled={not @can_save?}
            data-role="canvas-vote-save"
          >
            Save vote
          </button>
        </div>
      </.form>

      <div
        :if={@feedback_open? or @summary.feedback != []}
        class="space-y-2 border-t border-edge pt-3"
      >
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
                  class="font-normal text-subtle"
                > (you)</span>
              </span>
              <time class="text-subtle" datetime={DateTime.to_iso8601(item.inserted_at)}>
                {ChatHelpers.relative_time(item.inserted_at)}
              </time>
            </p>
            <p class="mt-0.5 text-sm text-base-content" data-role="canvas-vote-feedback-body">
              <span class="whitespace-pre-line">{item.body}</span>
            </p>
          </li>
        </ul>

        <.form
          :if={@feedback_open?}
          for={@feedback_form}
          id={"#{@id}-feedback-form"}
          phx-change="feedback_draft"
          phx-submit="feedback"
          phx-target={@myself}
          class="space-y-2"
          data-role="canvas-vote-feedback-form"
        >
          <.input
            field={@feedback_form[:body]}
            type="textarea"
            label="Feedback"
            rows="3"
            maxlength={CanvasResponse.max_body()}
            disabled={not @can_respond?}
            aria-describedby={"#{@id}-feedback-help #{@id}-feedback-visibility"}
            class="w-full textarea focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-primary"
          />
          <p
            id={"#{@id}-feedback-help"}
            class="text-xs text-subtle"
            data-role="canvas-vote-feedback-help"
          >
            {@help}
          </p>
          <p
            id={"#{@id}-feedback-visibility"}
            class="text-xs text-base-content"
            data-role="canvas-vote-feedback-visibility"
          >
            {visibility_text()}
          </p>
          <div role="status" aria-live="polite">
            <p
              :if={@feedback_error}
              class="text-sm font-medium text-error"
              data-role="canvas-vote-feedback-error"
            >
              {@feedback_error}
            </p>
          </div>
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

  defp label_for(_props, nil), do: nil

  defp label_for(props, value) do
    props
    |> Map.get("choices")
    |> List.wrap()
    |> Enum.find_value(value, fn
      %{"value" => ^value, "label" => label} when is_binary(label) -> label
      _ -> nil
    end)
  end
end
