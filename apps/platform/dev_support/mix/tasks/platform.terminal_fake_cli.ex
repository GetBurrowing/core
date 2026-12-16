defmodule Mix.Tasks.Platform.TerminalFakeCli do
  @shortdoc "Dev/test only: a fake terminal CLI that echoes what the relay sends it"

  @moduledoc """
  Connects to `ws://localhost:4000/runtime/ws` as a runtime and joins
  `runtime:<id>` (what the agent's channel plugin does, so the runtime reads as
  online) and `terminal:<id>` (what the CLI bridge does). With `--no-terminal`
  it joins only `runtime:<id>`, which simulates the opt-in being off. It runs
  the v1 handshake, writes
  `fake-cli ready` when a session opens, echoes what it receives as
  `echo:<text>`, one line at a time once Enter completes it (a browser sends one
  frame per key, so typing `xyz` and Enter reads `echo:xyz`) and prints `in frames received: N` on every frame and on exit.

  Sign-in output for the phone terminal's link handling (task 01a22883). Type
  one of these and Enter; each writes what the Claude Code CLI writes when it
  asks you to sign in, rebuilt from the captured bytes in
  `test/fixtures/terminal_claude_login_40col.bin`, at the terminal's current
  width (the browser's last resize; 44 columns before one arrives):

    * `/login` - the long `https://claude.com/cai/oauth/authorize?code=true&...`
      URL (388 chars), HARD-broken at the width: each row ends `\r\r\n` and is
      its own OSC 8 link to the whole URL, then the paste prompt and input box.
      This is the layout that took Open and Copy to the first row only.
    * `/login soft` - the same URL as one line, no OSC 8 and no breaks, so the
      terminal soft-wraps it (xterm marks the rows `isWrapped`).
    * `/login edge` - a URL exactly as long as the width, `\r\r\n`, then the
      plain row `Paste code here if prompted` (which must not join the link).
    * `/login short` - a URL that fits on one row.

  Every URL is a fixed placeholder. It is sent only as terminal output and is
  never printed by this task.

      mix platform.terminal_fake_cli --runtime-id ID --token T [--no-terminal]
        [--url ws://localhost:4000] [--seconds N]

  The token is taken from the command line and never written anywhere. Exit
  with SIGTERM or `--seconds`.
  """
  use Mix.Task

  alias PlatformWeb.TerminalFakeCli.Client

  @impl Mix.Task
  def run(args) do
    {opts, _, _} =
      OptionParser.parse(args,
        strict: [
          runtime_id: :string,
          token: :string,
          no_terminal: :boolean,
          url: :string,
          seconds: :integer
        ]
      )

    runtime_id = opts[:runtime_id] || Mix.raise("--runtime-id is required")
    token = opts[:token] || Mix.raise("--token is required")

    Mix.Task.run("loadpaths")
    Mix.Task.run("compile")
    {:ok, _} = Application.ensure_all_started(:websockex)
    {:ok, _} = Application.ensure_all_started(:jason)

    base = opts[:url] || "ws://localhost:4000"
    query = URI.encode_query(%{"runtime_id" => runtime_id, "token" => token, "vsn" => "2.0.0"})
    url = base <> "/runtime/ws/websocket?" <> query

    {:ok, pid} = Client.start(url, runtime_id, not Keyword.get(opts, :no_terminal, false))
    ref = Process.monitor(pid)
    parent = self()

    System.trap_signal(:sigterm, fn ->
      send(parent, :stop)
      :ok
    end)

    if opts[:seconds], do: Process.send_after(parent, :stop, opts[:seconds] * 1000)

    receive do
      :stop -> :ok
      {:DOWN, ^ref, _, _, _} -> :ok
    end

    IO.puts("in frames received: #{Client.in_count()}")
  end
end
