defmodule PlatformWeb.TerminalFakeCliLoginTest do
  @moduledoc """
  The fake terminal CLI's `/login` (task 01a22883 stage 3). It must lay the
  sign-in URL out the way the real Claude Code CLI does (captured in
  test/fixtures/terminal_claude_login_40col.bin): a HARD break at the
  terminal's width, every row ending CR CR LF, every row its own OSC 8 link
  carrying the full URL. The 01a225af check passed against a URL that did not
  break like that, which is how the one-row Open/Copy bug shipped.

  The fake is driven here as the browser drives it: open, hello, an encrypted
  `in` frame, and the `out` frames decrypted with the browser's keys.
  """
  use PlatformWeb.ChannelCase, async: false

  import Platform.TenancyFixtures

  alias Phoenix.Socket.Message
  alias Platform.Agents.Agent
  alias Platform.Federation
  alias Platform.Federation.RuntimePresence
  alias Platform.Repo
  alias PlatformWeb.TerminalFakeCli, as: Fake

  @fixture Path.expand("../fixtures/terminal_claude_login_40col.bin", __DIR__)
  @osc8_open ~r/\e\]8;([^;\a]*);([^\a]*)\a/

  # ── the browser, against the pure state machine ──

  defp session(opts \\ []) do
    sid = "sid-" <> Integer.to_string(System.unique_integer([:positive]))

    {fake, [{:push, "hello", %{"pub" => cli_pub}}]} =
      Fake.handle_event(Fake.new(opts), "open", %{"session_id" => sid})

    browser = Fake.generate_keypair()

    {send_key, recv_key} =
      Fake.derive_keys(:browser, browser.private, Base.decode64!(cli_pub), sid)

    {fake, _} = Fake.handle_event(fake, "hello", %{"pub" => Base.encode64(browser.public)})
    # the cwd record and the ready banner took counters 0 and 1
    %{fake: fake, send_key: send_key, recv_key: recv_key, counter: 0, out: 2}
  end

  defp resize(s, cols),
    do: %{s | fake: elem(Fake.handle_event(s.fake, "resize", %{"cols" => cols, "rows" => 30}), 0)}

  # Types `text` as one frame. Returns the session, the decrypted out bytes and the actions.
  defp type(s, text) do
    frame = Fake.seal(s.send_key, 2, s.counter, <<0, text::binary>>)
    {fake, actions} = Fake.handle_binary(s.fake, "in", frame)

    {out, next} =
      Enum.reduce(actions, {"", s.out}, fn
        {:push_binary, "out", f}, {acc, n} ->
          {:ok, ^n, <<0, body::binary>>} = Fake.open(s.recv_key, 1, f)
          {acc <> body, n + 1}

        _, acc ->
          acc
      end)

    {%{s | fake: fake, counter: s.counter + 1, out: next}, out, actions}
  end

  defp login(s, cmd \\ "/login") do
    {_s, out, actions} = type(s, cmd <> "\r")
    {out, actions}
  end

  # ── reading the bytes ──

  # Each OSC 8 link segment: params, uri, visible text (SGR stripped), raw body, and the 3 bytes after the close.
  defp segments(bytes) do
    Regex.scan(~r/\e\]8;([^;\a]+);([^\a]+)\a(.*?)\e\]8;;\a(\r\r\n)?/s, bytes)
    |> Enum.map(fn [_, params, uri, body | rest] ->
      %{
        params: params,
        uri: uri,
        body: body,
        visible: Regex.replace(~r/\e\[[0-9;]*m/, body, ""),
        after: List.first(rest, "")
      }
    end)
  end

  defp head(bytes), do: bytes |> :binary.split("\e]8;") |> hd()

  # Everything after the last link row.
  defp tail(bytes), do: bytes |> :binary.split("\e]8;;\a\r\r\n", [:global]) |> List.last()

  defp fixture, do: File.read!(@fixture)

  # ── /login at the capture's width: the fixture's framing ──

  test "/login at 40 cols is framed byte for byte like the captured CLI output" do
    {out, _} = session() |> resize(40) |> login()
    fx = fixture()
    [fseg | _] = segments(fx)
    segs = segments(out)

    # the same lines before the link (after a newline so the CLI's cursor-up lands on a blank row)
    assert out =~ "Browser didn't open?"
    assert head(out) == "\r\n" <> head(fx)

    # every row: the same OSC 8 params and the same SGR wrapping, CR CR LF after the close
    assert length(segs) >= 3
    [%{uri: url} | _] = segs
    assert url =~ ~r{\Ahttps://claude\.com/cai/oauth/authorize\?code=true&client_id=}
    assert String.length(url) >= 300

    for seg <- segs do
      assert seg.params == fseg.params
      assert seg.uri == url
      assert seg.after == "\r\r\n"

      assert String.replace(seg.body, seg.visible, "") ==
               String.replace(fseg.body, fseg.visible, "")
    end

    # hard break at the width: row 1 (and every row but the last) filled to 40
    assert Enum.map(segs, & &1.visible) |> Enum.join() == url
    assert hd(segs).visible |> String.length() == 40
    for seg <- Enum.drop(segs, -1), do: assert(String.length(seg.visible) == 40)

    # then the prompt and the box, exactly as captured at 40 cols
    assert tail(out) == tail(fx)
    assert tail(out) =~ "Paste"
  end

  test "/login at 44 cols breaks the URL over 3+ rows that join to the full URL" do
    {out, _} = session() |> resize(44) |> login()
    segs = segments(out)
    url = hd(segs).uri

    assert length(segs) >= 3
    assert Enum.map_join(segs, & &1.visible) == url
    assert String.length(hd(segs).visible) == 44
    refute Regex.match?(~r/[^\x20-\x7e]/, url)
    # the box is drawn to the new width
    assert tail(out) =~ "\e[44G"
    assert tail(out) =~ "╭" <> String.duplicate("─", 41) <> "╮"
  end

  test "before any resize /login lays out at 44 cols, and a resize after open is used" do
    {out, _} = login(session())
    assert String.length(hd(segments(out)).visible) == 44

    s = session() |> resize(52)
    {out, _} = login(s)
    assert String.length(hd(segments(out)).visible) == 52
  end

  test "line mode: /login typed one key per frame, then Enter" do
    s = session(line_mode: true) |> resize(40)

    {s, outs} =
      Enum.reduce(String.graphemes("/login") ++ ["\r"], {s, ""}, fn key, {s, acc} ->
        {s, out, _} = type(s, key)
        {s, acc <> out}
      end)

    assert String.length(hd(segments(outs)).visible) == 40
    assert tail(outs) == tail(fixture())
    # other lines still echo
    {_s, out, _} = type(s, "x")
    assert out == ""
  end

  # ── variants for the e2e cases ──

  test "/login soft writes the URL as one line with no OSC 8 and no breaks, for xterm to soft-wrap" do
    {out, _} = session() |> resize(40) |> login("/login soft")
    {full, _} = session() |> resize(40) |> login()
    url = hd(segments(full)).uri

    refute out =~ "\e]8;"
    assert out =~ url
    assert [_, after_url] = :binary.split(out, url)
    assert String.starts_with?(after_url, "\e[39m\r\r\n")
    assert out =~ "Paste"
  end

  test "/login edge writes a URL exactly cols long, CR CR LF, then the plain prompt row" do
    for cols <- [40, 44] do
      {out, _} = session() |> resize(cols) |> login("/login edge")
      assert [seg] = segments(out)
      assert String.length(seg.visible) == cols
      assert seg.visible == seg.uri
      assert seg.after == "\r\r\n"
      [_, rest] = :binary.split(out, "\e]8;;\a\r\r\n")
      assert String.starts_with?(rest, "Paste code here if prompted\r\r\n")
    end
  end

  test "/login short writes a one-row URL" do
    {out, _} = session() |> resize(44) |> login("/login short")
    assert [seg] = segments(out)
    assert seg.visible == seg.uri
    assert String.length(seg.uri) < 44
    assert out =~ "Paste"
  end

  test "other input still echoes, and /login with an unknown word is echoed" do
    s = session()
    {s, out, _} = type(s, "ls\r")
    assert out == "echo:ls\r"
    {_s, out, _} = type(s, "/login nope\r")
    assert out == "echo:/login nope\r"
  end

  test "the URL is only ever sent as an out frame: no print action carries it" do
    for cmd <- ["/login", "/login soft", "/login edge", "/login short"] do
      {out, actions} = session() |> resize(40) |> login(cmd)
      [uri] = Regex.run(~r/https:[^\e\a\r]+/, out)

      for {:print, line} <- actions do
        refute line =~ "oauth"
        refute line =~ uri
      end

      assert Enum.any?(actions, &match?({:push_binary, "out", _}, &1))
    end
  end

  test "the fake's URLs are fixed placeholders" do
    {a, _} = session() |> resize(44) |> login()
    {b, _} = session() |> resize(44) |> login()
    assert hd(segments(a)).uri == hd(segments(b)).uri
    assert hd(segments(a)).uri =~ "PLACEHOLDER"

    assert Regex.scan(@osc8_open, a)
           |> Enum.reject(fn [_, p, _] -> p == "" end)
           |> Enum.all?(fn [_, p, _] -> p == "id=AAAAAA" end)
  end

  # ── the browser's resize reaches the fake through the real relay ──

  describe "through the relay" do
    setup do
      owner = root_admin!()
      n = System.unique_integer([:positive])

      {:ok, agent} =
        %Agent{}
        |> Agent.changeset(%{slug: "login-agent-#{n}", name: "Login Agent", status: "active"})
        |> Repo.insert()

      {:ok, runtime} = Federation.register_runtime(owner.id, %{runtime_id: "login-rt-#{n}"})
      {:ok, active, token} = Federation.activate_runtime(runtime)
      {:ok, _} = Federation.link_agent(active, agent)
      on_exit(fn -> RuntimePresence.untrack("login-rt-#{n}") end)
      %{owner: owner, runtime_id: "login-rt-#{n}", token: token}
    end

    test "a browser resize is forwarded to the CLI and /login lays out at that width", ctx do
      {:ok, sock} =
        connect(PlatformWeb.RuntimeSocket, %{"runtime_id" => ctx.runtime_id, "token" => ctx.token})

      {:ok, _, cli} = subscribe_and_join(sock, "terminal:" <> ctx.runtime_id, %{})

      {:ok, vsock} =
        connect(PlatformWeb.TerminalSocket, %{
          "token" => PlatformWeb.TerminalSocket.mint_token(ctx.owner.id)
        })

      {:ok, _, view} = subscribe_and_join(vsock, "terminal_view:" <> ctx.runtime_id, %{})

      assert_push "open", %{"session_id" => sid}

      {fake, [{:push, "hello", cli_hello}]} =
        Fake.handle_event(Fake.new(), "open", %{"session_id" => sid})

      push(cli, "hello", cli_hello)
      assert_push "hello", %{"pub" => cli_pub}
      browser = Fake.generate_keypair()

      {send_key, recv_key} =
        Fake.derive_keys(:browser, browser.private, Base.decode64!(cli_pub), sid)

      push(view, "hello", %{"pub" => Base.encode64(browser.public)})

      assert %Message{payload: b_hello} =
               assert_receive(%Message{topic: "terminal:" <> _, event: "hello"})

      {fake, _} = Fake.handle_event(fake, "hello", b_hello)

      push(view, "resize", %{"cols" => 47, "rows" => 30})

      assert %Message{payload: size} =
               assert_receive(%Message{topic: "terminal:" <> _, event: "resize"})

      assert size == %{"cols" => 47, "rows" => 30}
      {fake, []} = Fake.handle_event(fake, "resize", size)

      frame = Fake.seal(send_key, 2, 0, <<0, "/login\r">>)
      {_fake, actions} = Fake.handle_binary(fake, "in", frame)
      [{:push_binary, "out", out}] = for {:push_binary, _, _} = a <- actions, do: a
      {:ok, 2, <<0, bytes::binary>>} = Fake.open(recv_key, 1, out)
      assert String.length(hd(segments(bytes)).visible) == 47
    end
  end
end
