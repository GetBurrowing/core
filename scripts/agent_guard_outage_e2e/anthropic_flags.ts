// Runs inside the agents' container for scripts/agent-guard-outage-e2e.sh (task
// 01a29bff). Claude Code asks api.anthropic.com whether channels are switched on
// before it takes messages over one. That name is 127.0.0.1 here, so this answers
// yes, with a throwaway CA in this container's bundle. Model calls never come
// here: they go to core's relay. Everything else gets an empty answer.
import { appendFileSync, mkdirSync, readFileSync } from "node:fs";

const DIR = "/run/outage-rig";
mkdirSync(DIR, { recursive: true, mode: 0o700 });
Bun.spawnSync(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", `${DIR}/k.pem`, "-out", `${DIR}/c.pem`, "-days", "2",
  "-subj", "/CN=stub", "-addext", "subjectAltName=DNS:api.anthropic.com", "-addext", "basicConstraints=critical,CA:TRUE"]);
appendFileSync("/etc/ssl/certs/ca-certificates.crt", `\n${readFileSync(`${DIR}/c.pem`, "utf8")}`);
const on = { defaultValue: true };
Bun.serve({
  port: 443,
  hostname: "127.0.0.1",
  tls: { key: readFileSync(`${DIR}/k.pem`), cert: readFileSync(`${DIR}/c.pem`) },
  fetch: (req) =>
    Response.json(new URL(req.url).pathname.startsWith("/api/eval/") ? { features: { tengu_harbor: on, tengu_harbor_permissions: on } } : {}),
});
console.log("ready");
