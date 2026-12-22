// nonet.ts from a process that holds an open file a program would inherit: dup() clears close-on-exec.
import { dlopen } from "bun:ffi";
import { execBlocked, filterFor } from "../../src/nonet.ts";
const fd = dlopen("libc.so.6", { dup: { args: ["i32"], returns: "i32" } }).symbols.dup(0);
if (process.argv[2] === "plain") {
  console.log(Bun.spawnSync(["/bin/sh", "-c", `ls /proc/${process.pid}/fd`]).stdout.toString().split("\n").includes(String(fd)) ? "open" : "not open");
} else {
  console.log(execBlocked(["/bin/ls", "/proc/self/fd"], {}, filterFor(process.arch)));
}
