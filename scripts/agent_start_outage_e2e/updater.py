"""One nightly agent restart, by the updater's own code (case 9 of
scripts/agent-start-outage-e2e.sh). Prints what it noted."""

import json
import sys
import time

sys.path.insert(0, "/rig")
sys.dont_write_bytecode = True
import burrow_update as upd  # noqa: E402

updater = upd.Updater.__new__(upd.Updater)
updater.cfg = {"restart_hour": time.localtime().tm_hour, "health_timeout": 20, "stale_hours": 12}
updater.status = {"agent_host": {"agents_restart_pending": "a" * 40}}
updater.restart_agents()
print(json.dumps(updater.status["agent_host"]))
