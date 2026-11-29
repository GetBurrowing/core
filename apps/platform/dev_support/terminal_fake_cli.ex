defmodule PlatformWeb.TerminalFakeCli do
  @moduledoc """
  A stand-in for the agent-side terminal CLI and, for tests, for the browser
  (task 01a17b17, protocol v1). Compiled in dev and test only; it is not in
  `lib/` and never ships in a release.

  It is a pure state machine so ChannelTest and the `mix` task share it. Feed
  it what the relay pushes with `handle_event/3` and `handle_binary/3`; it
  returns the new state and a list of actions:

    * `{:push, event, payload_map}`
    * `{:push_binary, event, binary}`
    * `{:print, line}`

  Wire format, byte for byte as in the CLI's `src/terminal/crypto.ts`:

    * X25519, then HKDF-SHA256 (salt = session id, info `burrow-terminal v1
      cli->browser` / `burrow-terminal v1 browser->cli`) into two AES-256-GCM
      keys;
    * frame = `counter (8 bytes, big endian) || ciphertext || 16-byte tag`,
      nonce = `direction id (4 bytes) || counter (8 bytes)`, no AAD;
    * plaintext = `kind (1 byte) || body`, kind 0 raw bytes, kind 1 JSON.

  Unlike the real bridge, this fake does NOT drop `in` frames while read-only:
  it counts and echoes whatever reaches it, so a review agent can see whether
  the relay let one through.

  `/login` (task 01a22883) writes a sign-in block laid out the way the Claude
  Code CLI lays it out, rebuilt from the captured bytes in
  `test/fixtures/terminal_claude_login_40col.bin`: the URL HARD-broken at the
  session's current width (the last `resize`, 44 before one arrives), every row
  ending `\r\r\n` and wrapped in its own OSC 8 link carrying the full URL.
  `/login soft`, `/login edge` and `/login short` are the layouts the e2e cases
  need (see the `platform.terminal_fake_cli` task). The URL is a fixed
  placeholder and leaves only as an `out` frame, never as a `{:print, _}`.
  """

  @info_c2b "burrow-terminal v1 cli->browser"
  @info_b2c "burrow-terminal v1 browser->cli"
  @dir_c2b 1
  @dir_b2c 2

  # ── crypto, shared with tests acting as the browser ──

  def generate_keypair do
    {pub, priv} = :crypto.generate_key(:ecdh, :x25519)
    %{public: pub, private: priv}
  end

  def public_of(priv) do
    {pub, _} = :crypto.generate_key(:ecdh, :x25519, priv)
    pub
  end

  @doc "`{send_key, recv_key}` for `:cli` or `:browser`."
  def derive_keys(role, own_private, peer_public, session_id) when role in [:cli, :browser] do
    shared = :crypto.compute_key(:ecdh, peer_public, own_private, :x25519)
    c2b = hkdf(shared, session_id, @info_c2b)
    b2c = hkdf(shared, session_id, @info_b2c)
    if role == :cli, do: {c2b, b2c}, else: {b2c, c2b}
  end

  # One 32-byte block, so a single HKDF-expand round.
  defp hkdf(ikm, salt, info) do
    prk = :crypto.mac(:hmac, :sha256, salt, ikm)
    :crypto.mac(:hmac, :sha256, prk, info <> <<1>>)
  end

  def seal(key, direction, counter, plaintext) do
    nonce = <<direction::32, counter::64>>
    {ct, tag} = :crypto.crypto_one_time_aead(:aes_256_gcm, key, nonce, plaintext, <<>>, 16, true)
    <<counter::64, ct::binary, tag::binary>>
  end

  @doc "`{:ok, counter, plaintext}` or `:error`."
  def open(key, direction, <<counter::64, rest::binary>>) when byte_size(rest) >= 16 do
    ct_size = byte_size(rest) - 16
    <<ct::binary-size(^ct_size), tag::binary-size(16)>> = rest
    nonce = <<direction::32, counter::64>>

    case :crypto.crypto_one_time_aead(:aes_256_gcm, key, nonce, ct, <<>>, tag, false) do
      plain when is_binary(plain) -> {:ok, counter, plain}
      _ -> :error
    end
  end

  def open(_key, _direction, _frame), do: :error

  def direction(:cli_to_browser), do: @dir_c2b
  def direction(:browser_to_cli), do: @dir_b2c

  # ── /login, rebuilt from the captured CLI bytes ──

  @login_fixture Path.expand("../test/fixtures/terminal_claude_login_40col.bin", __DIR__)
  @external_resource @login_fixture
  @fixture_cols 40
  @default_cols 44

  # Split the capture into: the lines before the link, one row's framing (OSC 8
  # params, SGR on/off, close, row end) and what follows the last row (the
  # prompt and the input box, laid out for 40 cols).
  {head, framing, tail} =
    (fn bytes ->
       [head, _] = :binary.split(bytes, "\e]8;")

       [_, params, sgr_on, sgr_off, close, row_end] =
         Regex.run(
           ~r/\e\]8;([^;\a]+);[^\a]+\a(\e\[[0-9;]*m).*?(\e\[[0-9;]*m)(\e\]8;;\a)(\r\r\n)/s,
           bytes
         )

       tail = bytes |> :binary.split(close <> row_end, [:global]) |> List.last()

       {head, %{params: params, sgr_on: sgr_on, sgr_off: sgr_off, close: close, row_end: row_end},
        tail}
     end).(File.read!(@login_fixture))

  # The CLI moves the cursor up a row before this block (over its spinner); a
  # leading newline gives it a blank row to land on.
  @login_head "\r\n" <> head
  @login_framing framing
  # The box under the prompt is drawn to the terminal's width: its rule and
  # its right edge are the parts that depend on cols.
  @login_tail tail
              |> String.replace(String.duplicate("─", @fixture_cols - 3), "\0RULE\0")
              |> String.replace("\e[#{@fixture_cols}G", "\0EDGE\0")

  # The long sign-in URL some CLI versions print (claude.com/cai, 300+
  # chars). Fixed placeholders only.
  @login_url "https://claude.com/cai/oauth/authorize?code=true" <>
               "&client_id=PLACEHOLDER-CLIENT-ID-0000-000000000000" <>
               "&response_type=code" <>
               "&redirect_uri=https%3A%2F%2Fplatform.claude.com%2Foauth%2Fcode%2Fcallback" <>
               "&scope=org%3Acreate_api_key+user%3Aprofile+user%3Ainference" <>
               "&code_challenge=PLACEHOLDERCHALLENGE0000000000000000000000000" <>
               "&code_challenge_method=S256" <>
               "&state=PLACEHOLDERSTATE0000000000000000000000000000"
  @short_url "https://claude.ai/oauth/authorize?state=PLACEHOLDER"
  @edge_prefix "https://claude.ai/oauth/authorize?state="

  @doc false
  def login_url, do: @login_url

  @doc "The bytes `/login` (or `/login <variant>`) writes at `cols` columns."
  def login_bytes(variant \\ :full, cols)

  def login_bytes(:full, cols), do: @login_head <> link_rows(@login_url, cols) <> login_tail(cols)

  def login_bytes(:short, cols),
    do: @login_head <> link_rows(@short_url, cols) <> login_tail(cols)

  def login_bytes(:soft, cols) do
    f = @login_framing
    @login_head <> f.sgr_on <> @login_url <> f.sgr_off <> f.row_end <> login_tail(cols)
  end

  def login_bytes(:edge, cols) do
    url = edge_url(cols)
    @login_head <> link_rows(url, cols) <> "Paste code here if prompted" <> @login_framing.row_end
  end

  # A URL exactly `cols` long (placeholder state padded with P).
  defp edge_url(cols) do
    @edge_prefix <> String.duplicate("P", max(cols - byte_size(@edge_prefix), 1))
  end

  # The URL cut at `cols`, each row its own OSC 8 link to the whole URL.
  defp link_rows(url, cols) do
    f = @login_framing
    open = "\e]8;" <> f.params <> ";" <> url <> "\a" <> f.sgr_on

    url
    |> chunk(cols)
    |> Enum.map_join(fn row -> open <> row <> f.sgr_off <> f.close <> f.row_end end)
  end

  defp chunk(text, cols) when byte_size(text) <= cols, do: [text]

  defp chunk(text, cols) do
    <<row::binary-size(^cols), rest::binary>> = text
    [row | chunk(rest, cols)]
  end

  defp login_tail(cols) do
    @login_tail
    |> String.replace("\0RULE\0", String.duplicate("─", max(cols - 3, 1)))
    |> String.replace("\0EDGE\0", "\e[#{cols}G")
  end

  @login_commands %{
    "/login" => :full,
    "/login soft" => :soft,
    "/login edge" => :edge,
    "/login short" => :short
  }

  # ── the CLI state machine ──

  def new(opts \\ []) do
    %{
      keypair: Keyword.get_lazy(opts, :keypair, &generate_keypair/0),
      folder: Keyword.get(opts, :folder, "/fake/folder"),
      session_id: nil,
      send_key: nil,
      recv_key: nil,
      next_out: 0,
      last_in: -1,
      in_count: 0,
      line_mode: Keyword.get(opts, :line_mode, false),
      line: "",
      cols: Keyword.get(opts, :cols, @default_cols)
    }
  end

  def in_count(%{in_count: n}), do: n

  def handle_event(state, "open", %{"session_id" => sid}) when is_binary(sid) do
    state = %{
      new(
        keypair: state.keypair,
        folder: state.folder,
        line_mode: state.line_mode,
        cols: state.cols
      )
      | session_id: sid
    }

    {state, [{:push, "hello", %{"pub" => Base.encode64(state.keypair.public)}}]}
  end

  def handle_event(%{session_id: sid, send_key: nil} = state, "hello", %{"pub" => pub})
      when is_binary(sid) and is_binary(pub) do
    case Base.decode64(pub) do
      {:ok, peer} when byte_size(peer) == 32 ->
        {send_key, recv_key} = derive_keys(:cli, state.keypair.private, peer, sid)
        state = %{state | send_key: send_key, recv_key: recv_key}
        {state, cwd} = seal_out(state, 1, Jason.encode!(%{cwd: state.folder}))
        {state, ready} = seal_out(state, 0, "fake-cli ready\r\n")

        {state,
         [
           {:push_binary, "out", cwd},
           {:push_binary, "out", ready},
           {:print, "fake-cli ready"}
         ]}

      _ ->
        {state, [{:print, "hello rejected"}]}
    end
  end

  # The browser's size, forwarded by the relay (TerminalViewChannel -> TerminalCliChannel).
  def handle_event(state, "resize", %{"cols" => cols}) when is_integer(cols) and cols > 0 do
    {%{state | cols: cols}, []}
  end

  def handle_event(state, _event, _payload), do: {state, []}

  def handle_binary(%{recv_key: key} = state, "in", frame) when is_binary(key) do
    state = %{state | in_count: state.in_count + 1}
    counted = {:print, "in frames received: #{state.in_count}"}

    with {:ok, counter, <<0, text::binary>>} <- open(key, @dir_b2c, frame),
         true <- counter > state.last_in do
      state = %{state | last_in: counter}
      {state, replies} = echo(state, text)
      {state, [counted | Enum.map(replies, &{:push_binary, "out", &1})]}
    else
      _ -> {state, [counted]}
    end
  end

  def handle_binary(state, _event, _frame), do: {state, []}

  # Per frame by default: `echo:<text>`. In line mode (the mix task, where a
  # person types one key per frame) a line is echoed once Enter completes it, so
  # typing `xyz` and Enter reads `echo:xyz`.
  defp echo(%{line_mode: false} = state, text) do
    case Map.fetch(
           @login_commands,
           String.trim_trailing(text, "\r\n") |> String.trim_trailing("\r")
         ) do
      {:ok, variant} -> seal_out_each(state, [login_bytes(variant, state.cols)])
      :error -> seal_out_each(state, ["echo:" <> text])
    end
  end

  defp echo(%{line_mode: true} = state, text) do
    parts = String.split(state.line <> text, ["\r\n", "\r", "\n"])
    {done, [rest]} = Enum.split(parts, -1)

    lines =
      for l <- done, l != "" do
        case Map.fetch(@login_commands, l) do
          {:ok, variant} -> login_bytes(variant, state.cols)
          :error -> "echo:" <> l <> "\r\n"
        end
      end

    seal_out_each(%{state | line: rest}, lines)
  end

  defp seal_out_each(state, bodies) do
    Enum.reduce(bodies, {state, []}, fn body, {st, acc} ->
      {st, frame} = seal_out(st, 0, body)
      {st, acc ++ [frame]}
    end)
  end

  defp seal_out(state, kind, body) do
    frame = seal(state.send_key, @dir_c2b, state.next_out, <<kind, body::binary>>)
    {%{state | next_out: state.next_out + 1}, frame}
  end
end
