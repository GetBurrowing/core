/**
 * Prints which login a Codex agent has, one word (codex_login.ts
 * `currentLoginKind`), for the daemon (agents.ts `codexLoginKind`). Run AS THE
 * AGENT with its work dir as the only argument: what is read stays in here.
 */
import { codexEnv, codexHomeFor, currentLoginKind, runLoginStatus } from "./codex_login.ts";

const workDir = process.argv[2] ?? process.cwd();
const codexHome = codexHomeFor(workDir);
const loginStatus = (argv: string[], env: Record<string, string>) => runLoginStatus(argv, env, workDir);
console.log(await currentLoginKind({ loginStatus }, { codexBin: "codex", codexHome, env: codexEnv(process.env, codexHome) }));
