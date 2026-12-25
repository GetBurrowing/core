defmodule Platform.BackgroundWorkers do
  @moduledoc """
  Each background worker of `Platform.Application` under a keeper of its own (task
  01a2aa81 stage 3), so that a worker that ends again and again never ends
  `Platform.Supervisor`, and with it the web pages: that supervisor allows three
  restarts within 5 s, all its children together.

  `keep/2` replaces a worker in the list of children by its keeper
  (`Platform.BackgroundWorkers.Keeper`), in the same place and with the same id.
  The order of start and stop stays what the list says. The keeper holds an ordinary
  supervisor with that one worker. When the worker ended too often, or could not
  start, only it rests for 30 s, with one error line that names it, and is then
  started again. The main supervisor counts nothing, and no other worker notices.

  A lost database is not handled here: that ends no worker in the first place
  (`Platform.BackgroundSweep.turn/3`). This is for the fault nobody thought of, and
  such a fault still ends the worker and shows in the log each time.

  Because the pages come up and `/health` stays green without that worker, `resting/1`
  says who had to rest. The release's boot check asks it
  (`deployment/release/boot_check.py`): a worker that can't start is a failed release.

  Every child of the main supervisor is either in `ids/0` or in `stays/0`, which gives
  the reason (`test/platform/background_workers_test.exs`), on both lists of
  `Platform.Role`. So a web node has keepers too, for the few workers it runs: the ones
  of its list whose timer does more than prune their own memory. The processes of module
  apps and of plugins don't hang under `Platform.Supervisor` at all; `places/1` lists
  them from what runs.
  """

  alias Platform.BackgroundWorkers.Keeper
  alias Platform.Role

  @ids [
    Platform.Calendar.RefreshWorker,
    Platform.Org.Wiki.Indexer,
    Platform.Orchestration.TaskRouterSupervisor,
    Platform.Chat.AttentionRouter,
    Platform.Federation.DeadLetterReplay,
    Platform.Federation.DeliveryQueue,
    Platform.Federation.Peers.Boot,
    Platform.Chat.ContextPlane,
    Platform.Chat.RecentElsewhere.Index,
    Platform.Chat.ReplyFailure.Watchdog,
    Platform.AgentHost.Reconciler,
    Platform.Hosting.CloudLink,
    Platform.Rollup.Pusher,
    Platform.Rollup.Sweeper,
    Platform.Rollup.Curation,
    Platform.Vault.RefreshWorker,
    Platform.Chat.AttachmentReaper,
    Platform.Chat.AdHocFreezeListener,
    Platform.SupportAccess.Sweeper,
    # Not in `Platform.Role`: only there while runtime plugins are on.
    Platform.Plugins.Jobs.Supervisor,
    Platform.Responsibilities.Registry,
    Platform.Responsibilities.Router,
    Platform.Responsibilities.CutoverMonitor,
    Platform.Agents.SystemEventScheduler,
    Platform.Agents.MeetingHistorianHandler,
    Platform.Meetings.MeetingNotifier,
    Platform.Meetings.IntentClassifier,
    Platform.Meetings.IntentDispatcher,
    Platform.Meetings.SummarizerSweeper,
    Platform.Meetings.CandidateSweeper,
    Platform.Meetings.MeetingSweeper,
    Platform.Feedback.IntakeSweeper,
    Platform.Updates.HoldWatcher,
    Platform.Security.Sweeper,
    Platform.Chat.SpacePurger,
    Platform.Experiments.Signals.MailSubscriber,
    Platform.Sharing.UsageBatcher,
    Platform.InstructionPacks.Poller,
    Platform.Tenancy.ContainerPurger,
    Platform.Files.Purger,
    Platform.Prototypes.Purger,
    Platform.Memory.Insights.Purger,
    Platform.Memory.Insights.Disseminator,
    Platform.Habits.Pruner,
    Platform.Calendar.DraftPruner,
    Platform.Files.CatalogEmitter,
    Platform.Tasks.DeployMergeReconciler,
    Platform.Orchestration.TaskRouterWatcher,
    Platform.Federation.NodeClient,
    Platform.Mail.Inbound.Supervisor,
    Platform.Mail.Outbox,
    Platform.Plugins.Directory.Publisher,
    # One-shot boot tasks that wait for the database, and can still end with a real
    # fault.
    :meetings_sender_seed,
    :default_space_seed,
    :cohost_profile_import,
    # On `Platform.Role`'s web list: their timers do work of their own.
    Platform.Role.PeerLink,
    Platform.Chat.ActiveAgentStore,
    Platform.Meetings.PressWindow,
    Platform.Meetings.AskFloor,
    Platform.Meetings.Readiness.Cache,
    Platform.Meetings.ServiceState,
    Platform.Meetings.TranscriberRedispatcher,
    Platform.Hosting.AgentGuard,
    Platform.ModuleAppWatch
  ]

  @memory "holds memory only, and a timer at most prunes that"
  @pages "no page works without it"
  @empty "a registry or a parent that is empty at the start and does nothing by itself"
  @parent "only a parent, its children are :temporary and never count as restarts"
  @boot_task "a one-shot boot task that catches everything"

  @stays %{
    DNSCluster => "asks DNS only, reads and writes no database",
    Platform.Role.RelayReceiver => "hands telemetry on, which catches what a handler does",
    Platform.Orchestration.LeaseManager => @memory,
    Platform.Responsibilities.StallRegistry => @memory,
    Platform.Execution.RunSupervisor => @parent,
    Platform.Federation.Peers.Supervisor => @parent,
    Platform.Meetings.IntentQueue.Supervisor => @parent,
    Platform.AgentHost.FakeHost => "a stand-in for development only",
    :canvas_search_backfill => @boot_task,
    :burrow_docs_seed => @boot_task,
    :pocket_id_email_login_code => @boot_task,
    :feedback_installation_label_log => @boot_task,
    Platform.Chat.AttachmentStorage.BootCheck => "checks once at the start and may stop it",
    Platform.Role.BootGate => "checks once at the start and may stop it",
    Platform.Vault.Encryption => @pages,
    Platform.Repo => @pages,
    Phoenix.PubSub.Supervisor => @pages,
    Platform.Chat.Presence => @pages,
    Platform.Push.APNsFinch => "a library's connection pool",
    PlatformWeb.Endpoint => @pages,
    PlatformWeb.Telemetry => "a library's poller, with nothing of ours to measure",
    Platform.Plugins.Supervisor => @parent,
    Platform.Plugins.Loader => "loads the plugins at the start, and then only when it is asked",
    Platform.Agents.ContextBroker => "works only when it is asked",
    Platform.DatabaseAway.Check => "works only when it is asked",
    Platform.CodeMode.Slots => "works only when it is asked",
    Platform.CodeMode.Permits => "works only when it is asked",
    Platform.Canvas.ScriptEngine.Slots => "works only when it is asked",
    Platform.Agents.Registry => @empty,
    Platform.Terminal.Registry => @empty,
    Platform.Execution.Registry => @empty,
    Platform.Orchestration.Registry => @empty,
    Platform.Chat.Registry => @empty,
    Platform.Meetings.Registry => @empty,
    Platform.Federation.Peers.Registry => @empty,
    Platform.Federation.RuntimeHostRegistry => @empty,
    Platform.Agents.RuntimeSupervisor => @empty,
    Platform.Chat.CanvasSupervisor => @empty,
    Platform.Meetings.VoiceAsk.Supervisor => @empty,
    Platform.Meetings.VoiceFrontDoor.TaskSupervisor => @empty,
    Platform.TaskSupervisor => @empty,
    Platform.Context.Supervisor => @memory,
    Platform.Artifacts.Store => @memory,
    Platform.Federation.NodeContext => @memory,
    Platform.Federation.RuntimePresence => @memory,
    Platform.Federation.Peers.NonceCache => @memory,
    Platform.Federation.JoinGate => @memory,
    Platform.CodeMode.Store => @memory,
    Platform.Push.RelayRateLimit => @memory,
    Platform.Calendar.BookingRateLimit => @memory,
    Platform.SignIn.EmailSetupRateLimit => @memory,
    Platform.Feedback.BrokerRateLimit => @memory,
    Platform.SupportAccess.JunkLimit => @memory,
    Platform.Chat.ContextSummaryCache => @memory,
    Platform.Chat.ReplyFailure.Dedupe => @memory,
    Platform.ExternalAgents.EphemeralCredentials => @memory,
    Platform.Meetings.State => @memory,
    Platform.Meetings.SayRegistry => @memory,
    Platform.Meetings.VoiceSeatCache => @memory,
    Platform.Meetings.AgentActivity.Store => @memory,
    Platform.Lifecycle.StepRegistry => @memory
  }

  @rests :background_worker_rests
  @recent_s 5 * 60

  @doc "The child ids that get a keeper."
  @spec ids() :: [term()]
  def ids, do: @ids

  @doc "The child ids that stay directly under the main supervisor, with the reason."
  @spec stays() :: %{term() => String.t()}
  def stays, do: @stays

  @doc """
  `children` with every worker of `ids/0` replaced by its keeper, in its place.
  `opts` (tests): `:ids`, and `Keeper`'s.
  """
  @spec keep(list(), keyword()) :: list()
  def keep(children, opts \\ []) do
    {ids, opts} = Keyword.pop(opts, :ids, @ids)

    Enum.map(children, fn child ->
      if Role.child_id(child) in ids,
        do: Keeper.child_spec({Supervisor.child_spec(child, []), opts}),
        else: child
    end)
  end

  @doc """
  Starts the worker `id` if it isn't running, as `Supervisor.restart_child/2` does
  for a child without a keeper: also one that answered `:ignore` when it was started,
  or that ended by itself. `{:error, :restarting}` while it rests.
  """
  @spec restart_child(term(), Supervisor.supervisor()) ::
          {:ok, pid() | :undefined} | {:error, term()}
  def restart_child(id, supervisor \\ Platform.Supervisor) do
    case List.keyfind(Supervisor.which_children(supervisor), id, 0) do
      {_, pid, _, [Keeper]} when is_pid(pid) -> Keeper.restart_child(pid)
      _ -> Supervisor.restart_child(supervisor, id)
    end
  end

  @doc "The process of the worker `id` itself, not of its keeper. Nil while there is none."
  @spec whereis(term(), Supervisor.supervisor()) :: pid() | nil
  def whereis(id, supervisor \\ Platform.Supervisor) do
    case List.keyfind(Supervisor.which_children(supervisor), id, 0) do
      {_, pid, _, [Keeper]} when is_pid(pid) -> Keeper.worker(pid)
      {_, pid, _, _} when is_pid(pid) -> pid
      _ -> nil
    end
  end

  @doc """
  The workers that rest, or rested within the last 5 minutes, and since when. One that
  fails again and again is in it also while it runs between two rests, and `since` is
  its first rest of that row. In memory only, but a keeper's own end forgets nothing.
  """
  @spec resting(DateTime.t()) :: [%{id: term(), since: DateTime.t(), last: DateTime.t()}]
  def resting(now \\ DateTime.utc_now()) do
    rests =
      for {id, since, last} <- :ets.tab2list(@rests),
          recent?(last, now),
          do: %{id: id, since: since, last: last}

    Enum.sort_by(rests, & &1.since, DateTime)
  end

  @doc false
  def note_rest(id, now \\ DateTime.utc_now()) do
    since =
      case :ets.lookup(@rests, id) do
        [{_, since, last}] -> if recent?(last, now), do: since, else: now
        [] -> now
      end

    :ets.insert(@rests, {id, since, now})
  end

  defp recent?(last, now), do: DateTime.diff(now, last) < @recent_s

  @doc false
  def init_rests do
    if :ets.whereis(@rests) == :undefined, do: :ets.new(@rests, [:named_table, :public])
    :ok
  end

  @doc false
  def forget_rests, do: :ets.delete_all_objects(@rests)

  @doc """
  Where every process hangs, read from what runs: `{app, child id, place}`.
  `place` is `:keeper` or the reason why there is none. Core names no module app and no
  plugin: a module's processes are the children of its own application's supervisor.
  """
  @spec places([atom()]) :: [{atom(), term(), :keeper | String.t()}]
  def places(module_apps \\ Platform.ModuleAppWatch.module_apps()) do
    core =
      for {id, _, _, mods} <- children(Process.whereis(Platform.Supervisor)),
          place = if(mods == [Keeper], do: :keeper, else: @stays[id]),
          do: {:platform, id, place}

    modules =
      for app <- module_apps, {id, _, _, _} <- children(top_supervisor(app)) do
        {app, id, "its module's own supervisor: that can stop the module, never the app"}
      end

    plugins =
      for {_, pid, _, _} <- children(Process.whereis(Platform.Plugins.Supervisor)),
          {id, _, _, _} <- children(pid) do
        {:plugin, id, "its plugin's own :temporary supervisor: that can stop the plugin only"}
      end

    core ++ modules ++ plugins
  end

  defp top_supervisor(app) do
    with master when is_pid(master) <- :application_controller.get_master(app),
         {pid, _module} when is_pid(pid) <- :application_master.get_child(master) do
      pid
    else
      _ -> nil
    end
  end

  defp children(pid) when is_pid(pid), do: Supervisor.which_children(pid)
  defp children(_none), do: []
end
