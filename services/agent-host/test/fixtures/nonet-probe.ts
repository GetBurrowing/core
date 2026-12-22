// Makes the calls nonet.ts refuses, by number, and prints each one's errno. 13 is EACCES, the filter's.
import { dlopen, read } from "bun:ffi";
const { syscall, __errno_location } = dlopen("libc.so.6", {
  syscall: { args: ["i64", "i64", "i64", "i64", "i64"], returns: "i64" },
  __errno_location: { args: [], returns: "ptr" },
}).symbols;
const out: Record<string, number> = {};
for (const pair of process.argv.slice(2)) {
  const [name, nr, ...args] = pair.split(",") as [string, string, ...string[]];
  const a = [0, 1, 2, 3].map((i) => BigInt(args[i] ?? "0")) as [bigint, bigint, bigint, bigint];
  out[name] = Number(syscall(BigInt(nr), ...a)) >= 0 ? 0 : read.i32(__errno_location()!, 0);
}
console.log(JSON.stringify(out));
