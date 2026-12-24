defmodule PlatformWeb.Components.TimedJobRow do
  @moduledoc """
  The report of a timed job's run in a space (task 01a2a5fc stage 3): a
  `content_type: "system"` message with metadata kind `timed_job_report`,
  posted by `Platform.AgentJobs.Report`.

  A system row, not a chat bubble (design canvas
  01a2a5fd-6448-7000-b299-3d058d3f1c8f): an outcome rail on the left, the
  outcome as an icon AND a word, the job's name, whose job it is, when it was
  due and what happened. The details open in the row for everybody who can read
  the space.

  It is rendered from the run row. When that is gone (the agent was deleted,
  or the run is older than the ones core keeps), it is rendered from the
  message's own text, which says everything but the details.

  Every sentence is from `Platform.AgentJobs.Words`. What the agent wrote
  (names, summary, notes) is only ever put in as text. The job's instructions
  are not here: they are for the agent and those who manage it.
  """
  use Phoenix.Component

  alias Phoenix.LiveView.JS
  alias Platform.AgentJobs.{Report, Run, Words}

  # {icon, colour of the icon, colour of the rail}
  @looks %{
    "passed" => {"hero-check-circle", "text-success", "border-l-success"},
    "failed" => {"hero-x-circle", "text-error", "border-l-error"},
    "empty" => {"hero-minus-circle", "text-error", "border-l-error"},
    "missed" => {"hero-clock", "text-error", "border-l-error"}
  }

  attr :msg, :map, required: true

  def row(assigns) do
    view =
      case Report.read(assigns.msg) do
        {run, job, name} -> from_run(run, job, name)
        nil -> from_text(assigns.msg)
      end

    {icon, icon_class, rail_class} = Map.fetch!(@looks, view.status)
    assigns = assign(assigns, view: view, icon: icon, icon_class: icon_class, rail: rail_class)

    ~H"""
    <div
      data-role="timed-job-report"
      data-status={@view.status}
      class={[
        "my-1 rounded-box border border-l-4 border-edge bg-base-100 px-3 py-3 text-sm leading-5 text-base-content",
        @rail
      ]}
    >
      <div class="flex flex-wrap items-start gap-x-2 gap-y-1">
        <span class="inline-flex shrink-0 items-center gap-1.5 font-semibold">
          <span class={[@icon, @icon_class, "size-5 shrink-0"]} aria-hidden="true" />
          <span data-role="timed-job-outcome">{Words.label(@view.status)}</span>
        </span>
        <span data-role="timed-job-title" class="min-w-0 max-w-full font-semibold wrap-anywhere">
          {@view.title}
        </span>
      </div>

      <div class="mt-1 space-y-1 wrap-anywhere">
        <p :if={@view.due} data-role="timed-job-due">
          {@view.agent} · {Words.ui(:due)} <span class="font-mono">{@view.due}</span>
          · {@view.sentence}
        </p>
        <p :for={line <- @view.lines}>{line}</p>
        <p :if={@view.summary} data-role="timed-job-summary" class="whitespace-pre-line" phx-no-format>{@view.summary}</p>
        <p :if={@view.links != []} data-role="timed-job-output"><.links links={@view.links} /></p>
      </div>

      <details
        :if={@view.details}
        id={"timed-job-details-#{@msg.id}"}
        phx-mounted={JS.ignore_attributes(["open"])}
        class="mt-1"
      >
        <summary class="inline-flex min-h-11 cursor-pointer items-center rounded font-medium text-primary hover:underline focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-primary sm:min-h-8">
          {Words.ui(:view_details)}
        </summary>
        <dl class="mt-1 grid gap-x-4 gap-y-1 grid-cols-[max-content_minmax(0,1fr)]">
          <.time label={Words.ui(:due)} value={@view.details.due} />
          <.time label={Words.ui(:started)} value={@view.details.started} />
          <.time label={Words.ui(:finished)} value={@view.details.finished} />
          <.detail label={Words.ui(:output)}>
            <.links :if={@view.links != []} links={@view.links} />
            <span :if={@view.links == []} class="line-clamp-3 whitespace-pre-line" phx-no-format>{@view.summary || Words.ui(:not_recorded)}</span>
          </.detail>
          <.detail label={Words.ui(:check)}>
            <p :for={line <- @view.details.check} class="whitespace-pre-line">{line}</p>
          </.detail>
        </dl>
      </details>
    </div>
    """
  end

  attr :label, :string, required: true
  attr :value, :string, default: nil

  defp time(assigns) do
    ~H"""
    <.detail label={@label}>
      <span class={@value && "font-mono"}>{@value || Words.ui(:not_recorded)}</span>
    </.detail>
    """
  end

  attr :label, :string, required: true
  slot :inner_block, required: true

  defp detail(assigns) do
    ~H"""
    <dt class="font-semibold">{@label}</dt>
    <dd class="min-w-0 wrap-anywhere">{render_slot(@inner_block)}</dd>
    """
  end

  attr :links, :list, required: true

  defp links(assigns) do
    ~H"""
    <span class="flex flex-wrap gap-x-3">
      <.link
        :for={{name, url} <- @links}
        href={url}
        class="min-w-0 max-w-full font-medium text-primary underline wrap-anywhere"
      >
        {name}
      </.link>
    </span>
    """
  end

  defp from_run(run, job, name) do
    %{
      status: run.status,
      title: run.job_name,
      agent: name,
      due: Words.date_time(run.due_at, job),
      sentence: Words.sentence(run, job, name),
      lines:
        Enum.reject([Words.reason(run, name) | Words.extra_lines(run, job, name)], &is_nil/1),
      summary: text(run.summary),
      links: Report.links(run),
      details: %{
        due: Words.date_time(run.due_at, job),
        started: run.started_at && Words.date_time(run.started_at, job),
        finished: finished_at(run) && Words.date_time(run.finished_at, job),
        check: check(run, name)
      }
    }
  end

  # Core stamps the end of a run nobody finished as well.
  defp finished_at(%Run{status: "missed"}), do: nil
  defp finished_at(%Run{cause: "no_result"}), do: nil
  defp finished_at(%Run{finished_at: at}), do: at

  defp check(run, name) do
    case Words.check_lines(run, name) do
      [] -> [text((run.agent_check || %{})["notes"]) || Words.ui(:not_recorded)]
      lines -> lines
    end
  end

  # The message is what core posted: "Label · job", then a line for each thing
  # there was to say.
  defp from_text(msg) do
    [first | rest] = String.split(msg.content || "", "\n")
    status = msg.metadata["status"]
    status = if Words.labelled?(status), do: status, else: "failed"

    %{
      status: status,
      title: String.replace_prefix(first, "#{Words.label(status)} · ", ""),
      agent: nil,
      due: nil,
      sentence: nil,
      lines: Enum.map(rest, &without_links/1),
      summary: nil,
      links: [],
      details: nil
    }
  end

  # "[name](address)" to "name".
  defp without_links(line), do: Regex.replace(~r/\[([^\]]*)\]\([^)\s]*\)/, line, "\\1")

  defp text(text) when is_binary(text) do
    if String.trim(text) != "", do: String.trim(text)
  end

  defp text(_text), do: nil
end
