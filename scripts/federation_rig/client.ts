// scripts/federation_rig/client.ts (task 01a2caea stage 3)
//
// Drives the REAL Claude Code channel client (`src/index.ts` of
// burrow-channel-claude-code) the way Claude Code does, over stdio. No Claude
// Code, no model and no credential of a person is involved.
//
//   bun client.ts serve <checkout>     runs in the rig's client container
//   bun client.ts call <what> [args]   run there with `podman exec`
//
// `serve` starts the client, completes the MCP handshake and keeps what the
// client sends back. The client's connection settings are this process's own
// environment (BURROW_URL, BURROW_RUNTIME_ID, BURROW_TOKEN and, only when the
// rig sets it, BURROW_ALLOW_PERMISSION_RELAY).
//
// `call` prints one `RIG <json>` line:
//   status               the handshake's answer and the client's log lines
//   request <id>         sends notifications/claude/channel/permission_request
//                        as Claude Code does for a Bash command, then waits
//                        until the client has dealt with it
//   reply <space> <text> calls the client's reply tool
//   seen [text]          the messages delivered to the session, and all verdicts

const PORT = 4100;
const [mode, ...rest] = process.argv.slice(2);

type Json = Record<string, any>;

if (mode === "call") {
  const res = await fetch(`http://127.0.0.1:${PORT}/`, {
    method: "POST",
    body: JSON.stringify(rest),
  });
  console.log(`RIG ${await res.text()}`);
  process.exit(res.ok ? 0 : 1);
}
if (mode !== "serve" || !rest[0]) {
  console.error("usage: client.ts serve <checkout> | call <what> [args]");
  process.exit(2);
}

const child = Bun.spawn(["bun", "src/index.ts"], {
  cwd: rest[0],
  stdin: "pipe",
  stdout: "pipe",
  stderr: "pipe",
});

const notifications: Json[] = [];
const log: string[] = [];
const waiting = new Map<number, (answer: Json) => void>();

async function lines(stream: ReadableStream<Uint8Array>, each: (line: string) => void) {
  const decoder = new TextDecoder();
  let rest = "";
  for await (const chunk of stream) {
    const parts = (rest + decoder.decode(chunk, { stream: true })).split("\n");
    rest = parts.pop()!;
    for (const line of parts) if (line) each(line);
  }
}

void lines(child.stderr, (line) => {
  log.push(line);
  console.error(line);
});
void lines(child.stdout, (line) => {
  const message = JSON.parse(line) as Json;
  if (message.id !== undefined) waiting.get(message.id)?.(message);
  else notifications.push({ at: new Date().toISOString(), ...message });
});

function send(message: Json) {
  child.stdin.write(JSON.stringify({ jsonrpc: "2.0", ...message }) + "\n");
  child.stdin.flush();
}

let nextId = 1;
function ask(method: string, params?: Json): Promise<Json> {
  const id = nextId++;
  return new Promise((resolve) => {
    waiting.set(id, resolve);
    send({ id, method, ...(params ? { params } : {}) });
  });
}

const handshake = await ask("initialize", {
  protocolVersion: "2025-06-18",
  capabilities: {},
  clientInfo: { name: "federation-rig", version: "1" },
});
send({ method: "notifications/initialized" });

async function handle([what, ...args]: string[]): Promise<Json> {
  switch (what) {
    case "status":
      return {
        running: child.exitCode === null,
        declares: Object.keys(handshake.result.capabilities.experimental),
        log,
      };

    case "request": {
      const before = log.length;
      send({
        method: "notifications/claude/channel/permission_request",
        params: {
          request_id: args[0],
          tool_name: "Bash",
          description: `rig-request-${args[0]}`,
          input_preview: `rig-preview-${args[0]}`,
        },
      });
      // Read after it, so the client has read the request too. The pause is for
      // the post and its answer.
      await ask("ping");
      await Bun.sleep(2_000);
      return {
        request_id: args[0],
        log: log.slice(before),
        // The client must not log what was asked.
        logged_the_request: log.some((l) => /rig-(request|preview)-/.test(l)),
      };
    }

    case "reply": {
      const { result } = await ask("tools/call", {
        name: "burrow_reply",
        arguments: { space_id: args[0], content: args[1] },
      });
      return { error: result.isError === true, text: result.content[0].text };
    }

    case "seen": {
      const text = args[0] ?? "";
      const of = (method: string) => notifications.filter((n) => n.method === method);
      return {
        messages: of("notifications/claude/channel")
          .filter((n) => n.params.content.includes(text))
          .map((n) => ({
            at: n.at,
            space_id: n.params.meta.space_id,
            message_id: n.params.meta.message_id,
            wrapped: n.params.content.includes("<<<EXTERNAL_UNTRUSTED_CONTENT"),
            elsewhere: n.params.content.includes("Recently, elsewhere"),
          })),
        verdicts: of("notifications/claude/channel/permission").map((n) => ({
          at: n.at,
          ...n.params,
        })),
      };
    }

    default:
      throw new Error(`unknown: ${what}`);
  }
}

Bun.serve({
  hostname: "127.0.0.1",
  port: PORT,
  idleTimeout: 60,
  fetch: async (req) => {
    try {
      return Response.json(await handle(await req.json()));
    } catch (error) {
      return Response.json({ error: String(error) }, { status: 500 });
    }
  },
});

process.exit(await child.exited);
