# Claude Code sign-in output, captured (task 01a22883 stage 1)

Raw bytes the Claude Code CLI writes when it asks you to sign in, so the
agent-detail terminal's link code (`assets/js/terminal/links.js`,
`assets/js/terminal_island.js`) can be tested against the real layout.
Checked by `assets/test/terminal_login_fixture_test.mjs`.

## Files

| File | CLI | Cols | URL form | URI length | OSC 8 segments |
| --- | --- | --- | --- | --- | --- |
| `terminal_claude_login_40col.bin` | 2.1.330 | 40 | `https://claude.ai/oauth/authorize?<opaque>` | 78 | 2 (40 + 38) |
| `terminal_claude_login_48col.bin` | 2.1.330 | 48 | `https://claude.ai/oauth/authorize?<opaque>` | 78 | 2 (48 + 30) |
| `terminal_claude_login_long_40col.bin` | 2.1.300 | 40 | `https://claude.com/cai/oauth/authorize?code=...&client_id=...&response_type=...&redirect_uri=...&scope=...&code_challenge=...&code_challenge_method=...&state=...` | 346 | 9 (8 x 40 + 26) |

Each file is the byte span from the start of the line holding
`Browser didn't open?` through the end of the line holding `Paste code here`,
and on 2.1.330 through the three-row input box the CLI draws under it (stage
3 re-cut, so the fake CLI's `/login` can be rebuilt from these bytes;
`dev_support/terminal_fake_cli.ex`). 2.1.300 draws no box.

## How they were captured

On a macOS dev machine, 2026-11-29, each in its own `mktemp -d` config dir, on its own
tmux socket, with `pipe-pane -o` started before the CLI execs:

```sh
D=$(mktemp -d)
tmux -L <own-socket> -f /dev/null new-session -d -s s -x 40 -y 50 \
  "sleep 2; exec env CLAUDE_CONFIG_DIR=$D/cfg BROWSER=/usr/bin/true claude setup-token"
tmux -L <own-socket> pipe-pane -o -t s "cat > $D/raw.bin"
# wait for the Paste prompt, then
tmux -L <own-socket> capture-pane -J -p -t s > $D/pane-J.txt
tmux -L <own-socket> kill-server
```

The 2.1.300 capture ran `npm install @anthropic-ai/claude-code@2.1.300` in the
mktemp dir and `DISABLE_AUTOUPDATER=1 <dir>/node_modules/.bin/claude setup-token`.
Sign-in was never completed. Interactive `claude` (theme, then "Claude account
with subscription") on 2.1.330 at 40 cols was also captured and has the same
layout (79-char URI, 2 OSC 8 segments, CR CR LF rows); it is not committed.

## Redaction

Every query value (the opaque query on 2.1.330; every `name=value` value on
2.1.300, including the public `client_id` and `redirect_uri`) and the OSC 8
`id=` value are replaced by runs of `A` of the same length, in the OSC 8 URI
and in the visible row text alike. Escape sequences, `\r\r\n` and the OSC 8
framing are byte-for-byte as captured. The fixture test fails if any query value
or the id holds a character other than `A`.

## Findings (re-measured)

1. **The CLI hard-breaks the URL.** Ink ends each row with `\r\r\n` (CR CR LF).
   Row 1 is filled to exactly the terminal width (40 of 40, 48 of 48) and the
   next rows hold the rest. `tmux capture-pane -J` did not rejoin them (the
   joined pane still shows a 40-char row then a 38-char row), so these are not
   soft-wrapped rows: replayed into xterm 6.0.0 no row has `isWrapped` set.
2. **Every row segment is its own OSC 8 hyperlink carrying the full URL:**
   `ESC ]8;id=<6-7 chars>;<FULL URL> BEL`, `ESC[38;5;246m`, the row text,
   `ESC[39m`, `ESC ]8;; BEL`. All segments share one id and one URI, and the
   row texts concatenate exactly to that URI.
3. **The URL form depends on the CLI version; the hard break does not.**
   2.1.330 prints the short `https://claude.ai/oauth/authorize?<opaque>`
   (78-79 chars). 2.1.150 and 2.1.300 print the long
   `https://claude.com/cai/oauth/authorize?code=true&...` (346 chars), which is
   the form seen on a production install. Both hard-break and wrap in OSC 8 the same
   way. For contrast, 2.0.62 and 2.1.0 print the long `claude.ai/oauth/...`
   form as ONE plain line (no OSC 8, single `\r\n`), which xterm soft-wraps;
   there `isWrapped` is set and main's code returns the whole URL.

## Main at 5dbce6f7 on these bytes

Replaying each fixture into `@xterm/headless` 6.0.0 at its width and running
the island's `lastUrl` logic (`bufferRows` + `joinWrappedRows` +
`findLastUrl`) returns only row 1: 40 of 78 chars (40 cols), 48 of 78
(48 cols), and `https://claude.com/cai/oauth/authorize?c` (40 of 346) for the
long form. The same holds on the unredacted captures. On the 2.0.62 capture
(soft-wrapped) it returns all 343 chars.

## 47 columns behind tmux (deploy fix)

The folded iPhone Duo's web view (382x678) is 47 columns. These are the
bytes tmux sent the browser for CLI 2.1.300 run inside tmux at 47 x 28, in a
fresh `mktemp -d` config dir. tmux strips OSC 8, so only the rows are left.
Replayed by `assets/test/terminal/tmux_47col_replay.test.js` into
`@xterm/headless` 6.0.0.

| File | What it shows |
| --- | --- |
| `terminal_claude_prompt_screen_47col_tmux.bin` | The first prompt. The startup notice's `https://code.claude.com/docs/en/permission-modes` (48 chars) sits in a quote block: row 1 fills 47 columns, row 2 starts with the gutter `▎ `. |
| `terminal_claude_prompt_to_picker_47col_tmux.bin` | The same bytes, then the redraw to the login method picker, which leaves no link on screen. |
| `terminal_claude_login_47col_tmux_masked.bin` | Through the sign-in URL screen and `c` pressed: the 465-char URL over 10 hard-broken rows, the last padded by tmux with real spaces, then OSC 52 (`ESC ] 52 ; ; <base64> BEL`) carrying the whole URL. |

| `terminal_claude_login_47x19_tmux_masked.bin` | The same sign-in screen as the bridge sent it to a 382x678 browser view (47 x 19, the live harness), through `c`, cut before Escape. Only the URL's last 8 rows are on screen: its first two are above the top and never reach xterm, so the rows alone give no link and only the OSC 52 copy carries it. |

The prompt screen file is a byte prefix of the picker and 47 x 28 login files.

Redaction: every query value of the URL is a run of `A` of the same length,
in the drawn rows, in partial redraws and in the OSC 52 payload. Before
commit, no 5-char fragment of the real `state` or `code_challenge` was found
in any of the four files.

At 52a44753 (before the fix) the replay gave a 45-char cut docs link on the
prompt screen (a 404), kept offering it after the picker redraw, and took 423
of the 465 chars on the sign-in screen.
