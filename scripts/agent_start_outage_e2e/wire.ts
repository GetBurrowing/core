// The way from the agents to core in scripts/agent-start-outage-e2e.sh (task
// 01a29e5b): a proxy that can be cut at a chosen moment and writes down every
// request to /mcp, with the agent it came from. Bodies are read, never kept.
import { readFileSync } from "node:fs";
import { createServer, connect, type Server, type Socket } from "node:net";

export type Mode = "up" | "down" | "no_mcp";
export interface Hit {
  at: number;
  /** The Unix user that asked, one per agent. */
  uid: number;
  method: string;
  /** For tools/call. */
  tool: string;
  /** Marked by burrow-cli as a question, not an engine. */
  probe: boolean;
  agent: string;
  /** Whether core was there to answer it. */
  passed: boolean;
}
export const hits: Hit[] = [];

const CORE = { host: "core-real", port: 4000 };
let mode: Mode = "up";
let server: Server | null = null;
const open = new Set<Socket>();
let trap: { when: (h: Hit) => boolean; then: () => void } | null = null;

/** The user behind a local connection, from the kernel's own table. */
function uidOf(port: number): number {
  const hex = port.toString(16).toUpperCase().padStart(4, "0");
  for (const f of ["/proc/net/tcp", "/proc/net/tcp6"]) {
    for (const line of readFileSync(f, "utf8").split("\n").slice(1)) {
      const c = line.trim().split(/\s+/);
      if (c.length > 7 && c[1]!.endsWith(`:${hex}`) && c[2]!.endsWith(":0FA0")) return Number(c[7]);
    }
  }
  return -1;
}

/** Calls `on` for each complete HTTP/1.1 request on a connection; for /mcp only, others are not parsed. */
function requests(on: (head: string, body: string) => void): (chunk: Buffer) => void {
  let buffer = Buffer.alloc(0);
  let skip = false;
  return (chunk) => {
    if (skip) return;
    buffer = Buffer.concat([buffer, chunk]);
    for (;;) {
      const end = buffer.indexOf("\r\n\r\n");
      if (end < 0) return;
      const head = buffer.subarray(0, end).toString("latin1");
      if (!/^\S+ \/mcp[ ?]/.test(head)) {
        skip = true;
        return;
      }
      const length = Number(/^content-length: *(\d+)/im.exec(head)?.[1] ?? "0");
      let from = end + 4;
      let body = "";
      if (/^transfer-encoding: *chunked/im.test(head)) {
        const last = buffer.indexOf("0\r\n\r\n", from);
        if (last < 0) return;
        body = buffer.subarray(from, last).toString("utf8");
        from = last + 5;
      } else {
        if (buffer.length < from + length) return;
        body = buffer.subarray(from, from + length).toString("utf8");
        from += length;
      }
      buffer = buffer.subarray(from);
      on(head, body);
    }
  };
}

function handle(client: Socket): void {
  const uid = uidOf(client.remotePort ?? 0);
  open.add(client);
  let up: Socket | null = null;
  let mcp = false;
  let after: (() => void) | null = null;
  const close = () => {
    open.delete(client);
    client.destroy();
    up?.destroy();
  };
  client.on("error", close).on("close", close);
  const parse = requests((head, body) => {
    mcp = true;
    let m: any = {};
    try {
      m = JSON.parse(/\{[\s\S]*\}/.exec(body)?.[0] ?? "{}");
    } catch {
      // counted without a method
    }
    const hit: Hit = { at: Date.now(), uid, method: m.method ?? head.split(" ")[0]!, tool: m.params?.name ?? "", probe: m.params?._meta?.["burrow/probe"] === true, agent: /^user-agent: *(.*)$/im.exec(head)?.[1]?.trim() ?? "", passed: mode === "up" };
    hits.push(hit);
    if (trap !== null && hit.passed && trap.when(hit)) {
      after = trap.then;
      trap = null;
    }
  });
  client.on("data", (chunk: Buffer) => {
    parse(chunk);
    if (mode === "no_mcp" && (mcp || /^\S+ \/mcp[ ?]/.test(chunk.toString("latin1", 0, 64)))) {
      client.end("HTTP/1.1 503 Service Unavailable\r\ncontent-length: 0\r\nconnection: close\r\n\r\n");
      return;
    }
    if (up === null) {
      up = connect(CORE);
      up.on("error", close).on("close", close);
      up.on("data", (d: Buffer) => {
        client.write(d, () => {
          const then = after;
          after = null;
          if (then !== null) setTimeout(then, 20); // the answer has gone out
        });
      });
    }
    up.write(chunk);
  });
}

function listen(): Promise<void> {
  return new Promise((ok, no) => {
    server = createServer(handle).on("error", no).listen(4000, "127.0.0.1", ok);
  });
}

/**
 * `down`: no connection survives and no new one is taken, as with core's
 * container stopped. `no_mcp`: everything but /mcp works. Real core keeps running.
 */
export async function set(to: Mode): Promise<void> {
  mode = to;
  if (to !== "up") for (const s of open) s.destroy();
  if (to === "down") {
    server?.close();
    server = null;
  } else if (server === null) await listen();
}

/** Run `then` once, right after core has answered the first request `when` is true for. */
export function trapOn(when: (h: Hit) => boolean, then: () => void): void {
  trap = { when, then };
}
export const isUp = () => mode === "up";
