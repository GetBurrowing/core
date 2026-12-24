/**
 * Runs ONE command with no way to open a connection:
 *
 *   bun run nonet.ts <absolute program> <args...>
 *
 * WHY THIS EXISTS (core task 01a29d2c). The host asks `claude auth status
 * --json` whether an agent is still signed in (claude_login.ts
 * `statusOffline`). That command can refresh the agent's token by itself. A
 * refresh token works once, and the command gives up waiting after about
 * 8.5 s, so with a slow answer the new token is lost and the live session is
 * signed out (measured on Claude Code 2.1.354: 10 of 10 with an answer that
 * took 14 s). The answer we need is in the agent's own files, so the command
 * gets no network.
 *
 * DO NOT REPLACE THIS WITH A PROXY VARIABLE. An `env` block in the agent's
 * Claude settings, in ~/.claude.json or in the managed settings beats the
 * process environment, so a dead HTTPS_PROXY is undone by them (measured: the
 * live session was signed out). A network namespace needs CAP_SYS_ADMIN, which
 * the `contained` profile does not have, and systemd's PrivateNetwork= does
 * nothing there without saying so.
 *
 * HOW. A seccomp filter this process puts on itself, which needs no privilege
 * and cannot be taken off, by the program or by anything it starts. It
 * refuses (EACCES):
 *   - socket, socketpair and connect, for every family: an open Unix socket
 *     would be a way out through a local program that forwards;
 *   - io_uring, which opens sockets without those calls;
 *   - every call made through another ABI (i386 and x32 on x86-64), whose
 *     numbers this filter does not know.
 * Everything open except stdin, stdout and stderr is closed as the program
 * starts, so no connection is passed in.
 *
 * FAILS CLOSED. If any step fails the program is not started and this exits
 * {@link NONET_FAILED}. There is no path that starts it without the filter.
 */
import { dlopen, ptr } from "bun:ffi";

/** "The block could not be set up, nothing was started". */
export const NONET_FAILED = 125;

/** Call numbers and the audit architecture, per machine this host is built for. */
export const MACHINES: Record<string, { audit: number; socket: number; socketpair: number; connect: number }> = {
  x64: { audit: 0xc000003e, socket: 41, socketpair: 53, connect: 42 },
  arm64: { audit: 0xc00000b7, socket: 198, socketpair: 199, connect: 203 },
};
/** io_uring_setup, _enter, _register: the same numbers on both machines. */
const IO_URING = [425, 426, 427];
/** x32 calls carry this bit; no arm64 call number reaches it. */
const X32_BIT = 0x40000000;

const LOAD = 0x20; // BPF_LD | BPF_W | BPF_ABS
const JEQ = 0x15; // BPF_JMP | BPF_JEQ | BPF_K
const JGE = 0x35; // BPF_JMP | BPF_JGE | BPF_K
const RET = 0x06; // BPF_RET | BPF_K
const ALLOW = 0x7fff0000;
const REFUSE = 0x00050000 | 13; // SECCOMP_RET_ERRNO, EACCES

/** The filter for one machine as `struct sock_filter[]`, or null for a machine it does not know. Pure. */
export function filterFor(arch: string): Buffer | null {
  const m = Object.hasOwn(MACHINES, arch) ? MACHINES[arch] : undefined;
  if (m === undefined) return null;
  const calls = [m.socket, m.socketpair, m.connect, ...IO_URING];
  // Jumps count the instructions to skip; REFUSE is the last one.
  const program: [code: number, jt: number, jf: number, k: number][] = [
    [LOAD, 0, 0, 4], // seccomp_data.arch
    [JEQ, 0, calls.length + 3, m.audit],
    [LOAD, 0, 0, 0], // seccomp_data.nr
    [JGE, calls.length + 1, 0, X32_BIT],
    ...calls.map((nr, i): [number, number, number, number] => [JEQ, calls.length - i, 0, nr]),
    [RET, 0, 0, ALLOW],
    [RET, 0, 0, REFUSE],
  ];
  const out = Buffer.alloc(program.length * 8);
  program.forEach(([code, jt, jf, k], i) => {
    out.writeUInt16LE(code, i * 8);
    out.writeUInt8(jt, i * 8 + 2);
    out.writeUInt8(jf, i * 8 + 3);
    out.writeUInt32LE(k, i * 8 + 4);
  });
  return out;
}

const PR_SET_NO_NEW_PRIVS = 38;
const PR_SET_SECCOMP = 22;
const SECCOMP_MODE_FILTER = 2;
const CLOSE_RANGE_CLOEXEC = 4;

/** Become `argv` with `filter` on. Returns only when that failed, with the step that did. */
export function execBlocked(argv: string[], env: Record<string, string>, filter: Buffer | null): string {
  if (filter === null || filter.length === 0) return `no filter for ${process.arch}`;
  if (argv[0] === undefined || !argv[0].startsWith("/")) return "the program must be an absolute path";
  const c = dlopen("libc.so.6", {
    prctl: { args: ["i32", "u64", "u64", "u64", "u64"], returns: "i32" },
    close_range: { args: ["u32", "u32", "i32"], returns: "i32" },
    execve: { args: ["ptr", "ptr", "ptr"], returns: "i32" },
  }).symbols;
  // Every buffer stays referenced until execve has read it.
  const held: Buffer[] = [];
  const text = (s: string): Buffer => {
    const b = Buffer.from(`${s}\0`);
    held.push(b);
    return b;
  };
  const vector = (items: string[]): Buffer => {
    const v = Buffer.alloc((items.length + 1) * 8);
    items.forEach((s, i) => v.writeBigUInt64LE(BigInt(ptr(text(s))), i * 8));
    held.push(v);
    return v;
  };
  const args = vector(argv);
  const vars = vector(Object.entries(env).map(([k, v]) => `${k}=${v}`));
  const path = text(argv[0]);
  const program = Buffer.alloc(16); // struct sock_fprog
  program.writeUInt16LE(filter.length / 8, 0);
  program.writeBigUInt64LE(BigInt(ptr(filter)), 8);

  if (c.close_range(3, 0xffffffff, CLOSE_RANGE_CLOEXEC) !== 0) return "open files could not be closed";
  if (c.prctl(PR_SET_NO_NEW_PRIVS, 1n, 0n, 0n, 0n) !== 0) return "no_new_privs was refused";
  if (c.prctl(PR_SET_SECCOMP, BigInt(SECCOMP_MODE_FILTER), BigInt(ptr(program)), 0n, 0n) !== 0) return "the filter was refused";
  c.execve(ptr(path), ptr(args), ptr(vars));
  return "the program could not be started";
}

if (import.meta.main) {
  let why: string;
  try {
    why = execBlocked(process.argv.slice(2), process.env as Record<string, string>, filterFor(process.arch));
  } catch (error) {
    why = error instanceof Error ? error.name : "error";
  }
  console.error(`nonet: not started: ${why}`);
  process.exit(NONET_FAILED);
}
