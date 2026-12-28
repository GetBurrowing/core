/**
 * For scripts/deleted-agent-stop-e2e.sh (task 01a29e24): an agent that core has
 * never heard of, as a host that belonged to another install would still run.
 * The agent host's own code writes its user, env file and unit, and starts it.
 */
import { startAgent } from "/opt/burrow/agent-host/src/agents.ts";
import { SecretRegistry, liveRunner } from "/opt/burrow/agent-host/src/exec.ts";
import { PACKAGED_RUNNER } from "/opt/burrow/agent-host/src/units.ts";

const agentId = process.argv[2] ?? "";
const secrets = new SecretRegistry();
await startAgent(
  { runner: liveRunner(secrets), secrets, runnerCommand: PACKAGED_RUNNER, log: (l) => console.error(l) },
  {
    agent_id: agentId,
    runtime_id: "another-install",
    runtime_token: `fake-${crypto.randomUUID()}`,
    harness: "claude_code",
    core_url: "http://another-install.invalid",
    env: {},
    files: null,
    force_keys: [],
    endpoint: null,
  },
);
