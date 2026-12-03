"""The support agent's host side (core task 01a232d8 stage 4, ADR 0064).

Run: PYTHONPATH=deployment/installer python3 -m unittest discover -s deployment/installer/tests -v

Builds on test_support.py (core task 01a1b362 stage 3). Covers:

* burrow-support-principals for the burrow-support-agent user: only a live
  AGENT session admits it (a repair session's id never does, and an agent
  session's id never admits the repair user);
* burrow-support-shell --agent in its no-root test mode: the silent backup
  runs once, at the first login, before the shell opens, and a failed backup
  refuses the shell;
* burrow-support-shell --end-check against a fake file tree: the drift check
  reverts a planted authorized_keys line, sudoers file and user (planted by
  the session's own command), reports what it did not revert, waits while the
  session is live, and changes nothing in --dry-run;
* where the machine has OpenSSH, a disposable unprivileged sshd and a
  throwaway CA: an agent certificate opens the agent shell (backup first),
  a repair session's id does not, and the drift check reverts a key planted
  over ssh once the session ends.

Mutations each must turn a NAMED test red (run by the stage 4 executor):

* principals prints regardless of kind ->
  test_the_agent_user_is_admitted_only_by_an_agent_session;
* principals ignores not_after -> test_an_expired_agent_session_prints_nothing
  and test_agent_not_after_is_compared_to_the_clock;
* the shell skips the first-login backup ->
  test_00_first_login_runs_the_backup_once_before_the_shell_opens and
  test_a_failed_backup_refuses_the_shell;
* the drift check skips the sudoers revert ->
  test_00_drift_check_reverts_a_planted_key_sudoers_file_and_user.

Key material: every key is made by ssh-keygen in a temp dir and deleted with
it. Nothing here touches the real /etc.
"""

import json
import os
import shutil
import socket
import stat
import subprocess
import sys
import tempfile
import time
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.dirname(HERE))
sys.path.insert(0, HERE)

from test_support import (
    PRINCIPALS,
    SHELL,
    SSHD,
    SUPPORT_FIXTURE,
    KeyRig,
    _free_port,
    raw,
    read_events,
    run_principals,
)

from burrow_install import support

AGENT_SID = "01a232d8-0000-7000-8000-00000000a001"
REPAIR_SID = "01a1b362-0000-7000-8000-000000000001"
AGENT_PRINCIPAL = "support-agent-burrow-01a0d69d"
REPAIR_PRINCIPAL = "support-burrow-01a0d69d"
FAR = "2999-01-01T00:00:00Z"
STAMP = "20261203T010203Z"


def write_state(path, agent=((AGENT_SID, FAR),), repair=((REPAIR_SID, FAR),), enabled=True):
    """The state file core's StateFile writes (both kinds), atomically."""
    doc = {
        "version": 1,
        "enabled": enabled,
        "principal": REPAIR_PRINCIPAL,
        "repair_sessions": [{"id": i, "not_after": t} for i, t in repair] if enabled else [],
        "agent_principal": AGENT_PRINCIPAL,
        "agent_sessions": [{"id": i, "not_after": t} for i, t in agent] if enabled else [],
    }
    with open(path + ".tmp", "w") as handle:
        json.dump(doc, handle)
    os.replace(path + ".tmp", path)


def utc(delta_s):
    import datetime

    when = datetime.datetime.now(datetime.UTC) + datetime.timedelta(seconds=delta_s)
    return when.strftime("%Y-%m-%dT%H:%M:%SZ")


# ---------------------------------------------------------------------------
# The principals command for the agent user.
# ---------------------------------------------------------------------------


class AgentPrincipalsTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="burrow-support-agent-p-")
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.state = os.path.join(self.tmp, "state.json")

    def check(self, key_id=AGENT_SID, user=support.AGENT_USER):
        result = run_principals(user, key_id, self.state)
        self.assertEqual((result.returncode, result.stderr), (0, ""))
        return result.stdout

    def test_00_on_and_a_live_agent_session_prints_the_agent_principal(self):
        write_state(self.state)
        self.assertEqual(self.check(), AGENT_PRINCIPAL + "\n")

    def test_switch_off_prints_nothing(self):
        write_state(self.state, enabled=False)
        self.assertEqual(self.check(), "")
        # Off means off even when a stale list still names the session.
        with open(self.state) as handle:
            doc = json.load(handle)
        doc["agent_sessions"] = [{"id": AGENT_SID, "not_after": FAR}]
        with open(self.state, "w") as handle:
            json.dump(doc, handle)
        self.assertEqual(self.check(), "")

    def test_an_expired_agent_session_prints_nothing(self):
        write_state(self.state, agent=((AGENT_SID, "2001-01-01T00:00:00Z"),))
        self.assertEqual(self.check(), "")

    def test_agent_not_after_is_compared_to_the_clock(self):
        for delta, expected in ((120, AGENT_PRINCIPAL + "\n"), (-120, "")):
            with self.subTest(delta=delta):
                write_state(self.state, agent=(("other", FAR), (AGENT_SID, utc(delta))))
                self.assertEqual(self.check(), expected)

    def test_unknown_id_and_missing_file_print_nothing(self):
        write_state(self.state)
        self.assertEqual(self.check(key_id="someone-else"), "")
        self.assertEqual(self.check(key_id=""), "")
        os.unlink(self.state)
        self.assertEqual(self.check(), "")

    def test_the_agent_user_is_admitted_only_by_an_agent_session(self):
        write_state(self.state)
        # Positive controls: each id admits its own kind's user.
        self.assertEqual(self.check(), AGENT_PRINCIPAL + "\n")
        self.assertEqual(
            self.check(key_id=REPAIR_SID, user=support.SUPPORT_USER), REPAIR_PRINCIPAL + "\n"
        )
        # A repair (admin-kind) session's id never admits the agent user ...
        self.assertEqual(self.check(key_id=REPAIR_SID), "")
        # ... and an agent session's id never admits the repair user.
        self.assertEqual(self.check(user=support.SUPPORT_USER), "")

    def test_agent_principal_shapes_that_fail_closed(self):
        for name, value in (
            ("missing", None),
            ("the repair principal", REPAIR_PRINCIPAL),
            ("with a newline", AGENT_PRINCIPAL + "\nroot"),
            ("root", "root"),
        ):
            with self.subTest(case=name):
                write_state(self.state)
                with open(self.state) as handle:
                    doc = json.load(handle)
                if value is None:
                    del doc["agent_principal"]
                else:
                    doc["agent_principal"] = value
                with open(self.state, "w") as handle:
                    json.dump(doc, handle)
                self.assertEqual(self.check(), "")


# ---------------------------------------------------------------------------
# The agent shell and the drift check, in the no-root test mode.
# ---------------------------------------------------------------------------

PASSWD = (
    "root:x:0:0:root:/root:/bin/bash\n"
    "daemon:x:1:1:daemon:/usr/sbin:/usr/sbin/nologin\n"
    "alice:x:1000:1000:Alice:/home/alice:/bin/bash\n"
)
SHADOW = "root:*:19000:0:99999:7:::\ndaemon:*:19000:0:99999:7:::\nalice:!:19000:0:99999:7:::\n"
GROUP = "root:x:0:\nsudo:x:27:\nalice:x:1000:\n"
GSHADOW = "root:*::\nsudo:*::\nalice:!::\n"
SUDOERS = "Defaults env_reset\nroot ALL=(ALL:ALL) ALL\n@includedir /etc/sudoers.d\n"
ROOT_KEY = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOwnerOwnerOwnerOwnerOwnerOwnerOwnerOwner owner\n"
PLANTED_KEY = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPlantedPlantedPlantedPlantedPlantedPl x"


def make_root(root):
    files = {
        "etc/passwd": (PASSWD, 0o644),
        "etc/shadow": (SHADOW, 0o640),
        "etc/group": (GROUP, 0o644),
        "etc/gshadow": (GSHADOW, 0o640),
        "etc/sudoers": (SUDOERS, 0o440),
        "etc/sudoers.d/README": ("# drop-ins\n", 0o440),
        "etc/ssh/sshd_config": ("Include /etc/ssh/sshd_config.d/*.conf\n", 0o644),
        "etc/ssh/sshd_config.d/60-burrow-support.conf": ("Match all\n", 0o644),
        "root/.ssh/authorized_keys": (ROOT_KEY, 0o600),
        "etc/cron.d/e2scrub": ("# cron\n", 0o644),
        "etc/systemd/system/burrow-stack.service": ("[Unit]\n", 0o644),
    }
    for rel, (text, mode) in files.items():
        path = os.path.join(root, rel)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w") as handle:
            handle.write(text)
        os.chmod(path, mode)
    return {rel: text for rel, (text, _mode) in files.items()}


# The session's own command plants persistence in the fake root, the way an
# agent with root would on a real host.
PLANT = " && ".join(
    [
        f"echo '{PLANTED_KEY}' >> root/.ssh/authorized_keys",
        "echo 'mallory ALL=(ALL) NOPASSWD: ALL' > etc/sudoers.d/99-mallory",
        "echo 'mallory:x:0:0::/home/mallory:/bin/bash' >> etc/passwd",
        "echo 'mallory:$6$planted:19000:0:99999:7:::' >> etc/shadow",
        "sed -i 's/^sudo:x:27:$/sudo:x:27:alice/' etc/group",
        "echo 'svcuser:x:998:998::/nonexistent:/usr/sbin/nologin' >> etc/passwd",
        "echo 'svcuser:!:19000::::::' >> etc/shadow",
        "echo 'svcuser:x:998:' >> etc/group",
        "echo '* * * * * root true' > etc/cron.d/planted",
        "mkdir -p home/mallory/.ssh",
        f"echo '{PLANTED_KEY}' > home/mallory/.ssh/authorized_keys",
    ]
)


@unittest.skipIf(os.geteuid() == 0, "the shell's test mode is refused as root")
@unittest.skipUnless(shutil.which("script") and shutil.which("bash"), "needs script(1) and bash")
class AgentShellTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="burrow-support-agent-")
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.state = os.path.join(self.tmp, "state.json")
        self.events = os.path.join(self.tmp, "events.jsonl")
        self.root = os.path.join(self.tmp, "root")
        self.original = make_root(self.root)
        self.runs = os.path.join(self.tmp, "backup-runs")
        self.backup = os.path.join(self.tmp, "fake-backup")
        self.set_backup(0)
        write_state(self.state)
        self.env = dict(
            os.environ,
            BURROW_SUPPORT_SHELL_TEST_DIR=self.tmp,
            BURROW_SUPPORT_SHELL_CHECK_S="0.3",
            BURROW_SUPPORT_SHELL_BACKUP=self.backup,
        )

    def set_backup(self, exit_code):
        """A stand-in for burrow-backup: counts its runs, prints its stamp line."""
        with open(self.backup, "w") as handle:
            handle.write(
                "#!/bin/sh\n"
                f"echo run >> {self.runs}\n"
                f"echo 'backup start {STAMP} target=local-path'\n"
                f"echo 'backup end size=1'\nexit {exit_code}\n"
            )
        os.chmod(self.backup, 0o755)

    def backup_runs(self):
        if not os.path.exists(self.runs):
            return 0
        with open(self.runs) as handle:
            return len(handle.read().split())

    def shell(self, *args, env=None, timeout=60):
        return subprocess.run(
            [sys.executable, "-I", SHELL, *args],
            check=False,
            env=env or self.env,
            cwd=self.root,
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            timeout=timeout,
        )

    def agent(self, command, sid=AGENT_SID):
        return self.shell("--agent", "--as-root", sid, command)

    def end_check(self, *flags):
        return self.shell("--end-check", *flags)

    def read(self, rel):
        with open(os.path.join(self.root, rel)) as handle:
            return handle.read()

    def drift_events(self):
        return [e for e in read_events(self.events) if e["event"] == "drift"]

    # -- the first login --------------------------------------------------

    def test_00_first_login_runs_the_backup_once_before_the_shell_opens(self):
        first = self.agent("echo agent-hello")
        self.assertEqual(first.returncode, 0, first.stderr)
        self.assertEqual(first.stdout.count("agent-hello"), 1)
        # Silent: the backup prints nothing to the session.
        self.assertNotIn("backup", first.stdout + first.stderr)
        second = self.agent("echo agent-again")
        self.assertEqual(second.returncode, 0, second.stderr)
        self.assertEqual(self.backup_runs(), 1)
        events = [e["event"] for e in read_events(self.events)]
        self.assertEqual(
            events,
            [
                "drift_baseline",
                "backup_completed",
                "shell_opened",
                "shell_command",
                "shell_closed",
                "shell_opened",
                "shell_command",
                "shell_closed",
            ],
        )
        done = next(e for e in read_events(self.events) if e["event"] == "backup_completed")
        self.assertEqual((done["session_id"], done["stamp"]), (AGENT_SID, STAMP))
        baseline = next(e for e in read_events(self.events) if e["event"] == "drift_baseline")
        self.assertRegex(baseline["digest"], r"^[0-9a-f]{64}$")
        session_dir = os.path.join(self.tmp, "agent", AGENT_SID)
        self.assertEqual(stat.S_IMODE(os.stat(session_dir).st_mode), 0o700)
        self.assertEqual(
            stat.S_IMODE(os.stat(os.path.join(session_dir, "baseline.json")).st_mode), 0o600
        )

    def test_a_failed_backup_refuses_the_shell(self):
        self.set_backup(3)
        marker = os.path.join(self.tmp, "ran")
        result = self.agent(f"touch {marker}")
        self.assertEqual(result.returncode, 1)
        self.assertIn("backup failed", result.stderr)
        self.assertFalse(os.path.exists(marker), "the command must not run")
        events = read_events(self.events)
        self.assertEqual([e["event"] for e in events], ["drift_baseline", "backup_failed"])
        self.assertEqual(events[1]["reason"], "exit_3")
        # The next login tries the backup again and opens once it succeeds.
        self.set_backup(0)
        self.assertEqual(self.agent(f"touch {marker}").returncode, 0)
        self.assertTrue(os.path.exists(marker))
        self.assertEqual(self.backup_runs(), 2)
        # One baseline: the first, taken before anything ran.
        self.assertEqual([e["event"] for e in read_events(self.events)].count("drift_baseline"), 1)

    def test_no_backup_configured_refuses_the_shell(self):
        env = {k: v for k, v in self.env.items() if k != "BURROW_SUPPORT_SHELL_BACKUP"}
        result = self.shell("--agent", "--as-root", AGENT_SID, "true", env=env)
        self.assertEqual(result.returncode, 1)
        failed = [e for e in read_events(self.events) if e["event"] == "backup_failed"]
        self.assertEqual(failed[0]["reason"], "no_backup_configured")

    def test_the_agent_shell_refuses_a_repair_session_and_vice_versa(self):
        self.assertEqual(self.agent("true", sid=REPAIR_SID).returncode, 1)
        self.assertEqual(self.shell("--as-root", AGENT_SID, "true").returncode, 1)
        self.assertEqual(read_events(self.events), [])
        self.assertEqual(self.backup_runs(), 0)

    def test_the_repair_shell_runs_no_backup(self):
        self.assertEqual(self.shell("--as-root", REPAIR_SID, "true").returncode, 0)
        self.assertEqual(self.backup_runs(), 0)
        self.assertNotIn("backup_completed", [e["event"] for e in read_events(self.events)])

    # -- the drift check at the end ---------------------------------------

    def test_00_drift_check_reverts_a_planted_key_sudoers_file_and_user(self):
        result = self.agent(PLANT)
        self.assertEqual(result.returncode, 0, result.stderr)
        # Positive control: the plant landed.
        self.assertIn(PLANTED_KEY, self.read("root/.ssh/authorized_keys"))
        self.assertTrue(os.path.exists(os.path.join(self.root, "etc/sudoers.d/99-mallory")))
        self.assertIn("mallory:", self.read("etc/passwd"))

        write_state(self.state, agent=())  # core's end path removed the session
        check = self.end_check()
        self.assertEqual(check.returncode, 0, check.stderr)

        self.assertEqual(self.read("root/.ssh/authorized_keys"), ROOT_KEY)
        self.assertFalse(os.path.exists(os.path.join(self.root, "etc/sudoers.d/99-mallory")))
        self.assertFalse(
            os.path.exists(os.path.join(self.root, "home/mallory/.ssh/authorized_keys"))
        )
        self.assertNotIn("mallory:", self.read("etc/passwd"))
        self.assertNotIn("mallory:", self.read("etc/shadow"))
        self.assertIn("sudo:x:27:\n", self.read("etc/group"))
        # A user that cannot log in is kept (a package may need it), and said.
        self.assertIn("svcuser:", self.read("etc/passwd"))
        # Crontabs are reported, not reverted.
        self.assertTrue(os.path.exists(os.path.join(self.root, "etc/cron.d/planted")))
        for rel, text in self.original.items():
            if rel not in ("etc/passwd", "etc/shadow", "etc/group", "etc/gshadow"):
                with self.subTest(rel=rel):
                    self.assertEqual(self.read(rel), text)

        [drift] = self.drift_events()
        self.assertEqual(drift["session_id"], AGENT_SID)
        self.assertTrue(drift["reverted"])
        changed = drift["changed"]
        for expected in (
            "authorized_keys /root/.ssh/authorized_keys: 1 key line(s) added, 0 removed; restored",
            "authorized_keys /home/mallory/.ssh/authorized_keys: added, removed",
            "sudoers /etc/sudoers.d/99-mallory: added, removed",
            "user mallory: added, removed",
            "group sudo: changed, restored",
            "user svcuser: added without a login, kept",
            "group svcuser: added, kept",
            "/etc/cron.d/planted: added (reported, not reverted)",
        ):
            self.assertIn(expected, changed)
        # The report names paths and accounts, never key material.
        self.assertNotIn("Planted", json.dumps(drift))
        # The baseline (file contents, shadow included) is gone once used.
        session_dir = os.path.join(self.tmp, "agent", AGENT_SID)
        self.assertFalse(os.path.exists(os.path.join(session_dir, "baseline.json")))
        # Idempotent: a second check finds the session finished.
        self.assertEqual(self.end_check().returncode, 0)
        self.assertEqual(len(self.drift_events()), 1)

    def test_a_clean_session_reports_an_empty_drift(self):
        self.assertEqual(self.agent("echo nothing-changed").returncode, 0)
        write_state(self.state, agent=())
        self.end_check()
        [drift] = self.drift_events()
        self.assertEqual((drift["changed"], drift["reverted"]), ([], True))

    def test_the_drift_check_waits_while_the_session_is_live(self):
        self.assertEqual(self.agent(PLANT).returncode, 0)
        self.end_check()
        self.assertEqual(self.drift_events(), [])
        self.assertIn(PLANTED_KEY, self.read("root/.ssh/authorized_keys"))
        # Expiry with no state rewrite also ends it (the one-minute timer).
        write_state(self.state, agent=((AGENT_SID, utc(-5)),))
        self.end_check()
        self.assertEqual(len(self.drift_events()), 1)
        self.assertEqual(self.read("root/.ssh/authorized_keys"), ROOT_KEY)

    def test_dry_run_reports_and_changes_nothing(self):
        self.assertEqual(self.agent(PLANT).returncode, 0)
        write_state(self.state, agent=())
        before = {rel: self.read(rel) for rel in ("etc/passwd", "root/.ssh/authorized_keys")}
        dry = self.end_check("--dry-run")
        self.assertEqual(dry.returncode, 0, dry.stderr)
        self.assertIn(
            f"drift {AGENT_SID}: would act: sudoers /etc/sudoers.d/99-mallory: added, removed",
            dry.stdout,
        )
        self.assertNotIn("Planted", dry.stdout)
        self.assertEqual({rel: self.read(rel) for rel in before}, before)
        self.assertTrue(os.path.exists(os.path.join(self.root, "etc/sudoers.d/99-mallory")))
        self.assertEqual(self.drift_events(), [])
        # The real check still runs afterwards.
        self.end_check()
        self.assertEqual(len(self.drift_events()), 1)

    def test_a_session_whose_shell_never_opened_reverts_nothing(self):
        self.set_backup(1)
        self.assertEqual(self.agent("true").returncode, 1)
        # The owner changes something while no agent shell is open.
        with open(os.path.join(self.root, "etc/sudoers.d/50-owner"), "w") as handle:
            handle.write("alice ALL=(ALL) ALL\n")
        write_state(self.state, agent=())
        self.end_check()
        [drift] = self.drift_events()
        self.assertEqual((drift["changed"], drift["reverted"]), ([], True))
        self.assertTrue(os.path.exists(os.path.join(self.root, "etc/sudoers.d/50-owner")))

    def test_a_failed_revert_is_reported_not_hidden(self):
        self.assertEqual(self.agent(PLANT).returncode, 0)
        sudoers_d = os.path.join(self.root, "etc/sudoers.d")
        os.chmod(sudoers_d, 0o555)  # the revert cannot remove 99-mallory
        self.addCleanup(os.chmod, sudoers_d, 0o755)
        write_state(self.state, agent=())
        self.end_check()
        [drift] = self.drift_events()
        self.assertFalse(drift["reverted"])
        self.assertIn("/etc/sudoers.d/99-mallory: still differs after the revert", drift["changed"])
        # Everything else was still put back.
        self.assertEqual(self.read("root/.ssh/authorized_keys"), ROOT_KEY)

    def test_a_removed_baseline_is_reported(self):
        self.assertEqual(self.agent("true").returncode, 0)
        os.unlink(os.path.join(self.tmp, "agent", AGENT_SID, "baseline.json"))
        write_state(self.state, agent=())
        self.end_check()
        [drift] = self.drift_events()
        self.assertEqual(
            (drift["changed"], drift["reverted"]), (["the opening baseline is missing"], False)
        )


# ---------------------------------------------------------------------------
# Render and setup: the agent's host pieces.
# ---------------------------------------------------------------------------


class AgentRenderTest(unittest.TestCase):
    def test_the_agent_shell_wrapper_runs_the_shell_in_agent_mode(self):
        files = support.host_files(support_manifest(), "/opt/burrow", 0o644, 0o755)
        text, mode = files[support.AGENT_SHELL_BIN]
        self.assertEqual(mode, 0o755)
        self.assertIn("exec /opt/burrow/bin/burrow-support-shell --agent\n", text)
        self.assertIn(
            "ForceCommand /opt/burrow/bin/burrow-support-agent-shell",
            support.dropin("/opt/burrow"),
        )

    def test_setup_creates_the_agent_user_sudo_and_end_units(self):
        with open(os.path.join(support.SCRIPTS, "burrow-support-setup.sh")) as handle:
            text = handle.read()
        self.assertIn("for u in burrow-support burrow-support-agent; do", text)
        self.assertIn("'burrow-support-agent ALL=(ALL) NOPASSWD: ALL'", text)
        self.assertIn('install -d -o root -g root -m 0700 "$agent_dir"', text)
        self.assertIn('"PathChanged=$state_dir/state.json"', text)
        self.assertIn("'OnUnitActiveSec=1min'", text)
        self.assertIn('"ExecStart=$install_root/bin/burrow-support-shell --end-check"', text)
        self.assertIn('systemctl enable --now "$end.path" "$end.timer"', text)
        # The units are enabled only after the ssh reload, never in its failure branch.
        self.assertLess(
            text.index("systemctl try-reload-or-restart"), text.index("systemctl daemon-reload")
        )

    def test_the_backup_is_the_installers_burrow_backup(self):
        with open(SHELL) as handle:
            text = handle.read()
        self.assertIn('f"{INSTALL_BIN}/burrow-backup"', text)
        self.assertIn('"--setenv=BURROW_BACKUP_CONF=/opt/burrow/backup.conf"', text)
        # The stamp line the shell records is the one burrow-backup prints.
        backup = os.path.join(os.path.dirname(support.SCRIPTS), "backup", "burrow-backup.sh")
        with open(backup) as handle:
            text = handle.read()
        self.assertIn('echo "backup start $stamp target=$TARGET"', text)
        self.assertIn("stamp=$(date -u +%Y%m%dT%H%M%SZ)", text)


def support_manifest():
    from test_support import valid

    return valid(raw(SUPPORT_FIXTURE))


# ---------------------------------------------------------------------------
# Integration: a disposable unprivileged sshd, a throwaway CA, the agent user.
# ---------------------------------------------------------------------------


@unittest.skipUnless(SSHD and shutil.which("ssh") and shutil.which("ssh-keygen"), "needs OpenSSH")
@unittest.skipIf(os.geteuid() == 0, "the rig runs sshd unprivileged, as the test user")
@unittest.skipUnless(shutil.which("script") and shutil.which("bash"), "needs script(1) and bash")
class AgentSshdIntegrationTest(unittest.TestCase):
    """The rendered drop-in, principals command and agent shell behind a real sshd.

    Unprivileged sshd can only log in its own user, so the copies under test
    have ONE line changed: AGENT_USER is the test user instead of
    burrow-support-agent. Everything else is the shipped file.
    """

    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.mkdtemp(prefix="burrow-support-agent-sshd-")
        cls.me = subprocess.run(
            ["id", "-un"], capture_output=True, text=True, check=True
        ).stdout.strip()
        cls.keys = KeyRig(cls.tmp)
        cls.state = os.path.join(cls.tmp, "state.json")
        cls.events = os.path.join(cls.tmp, "events.jsonl")
        cls.root = os.path.join(cls.tmp, "root")
        make_root(cls.root)
        cls.backup = os.path.join(cls.tmp, "fake-backup")
        with open(cls.backup, "w") as handle:
            handle.write(f"#!/bin/sh\necho 'backup start {STAMP} target=local-path'\n")
        os.chmod(cls.backup, 0o755)
        bin_dir = os.path.join(cls.tmp, "bin")
        os.makedirs(bin_dir)
        for src in (PRINCIPALS, SHELL):
            with open(src, encoding="utf-8") as handle:
                text = handle.read()
            line = 'AGENT_USER = "burrow-support-agent"\n'
            assert text.count(line) == 1, src
            with open(os.path.join(bin_dir, os.path.basename(src)), "w") as handle:
                handle.write(text.replace(line, f'AGENT_USER = "{cls.me}"\n'))
        ca_pub = os.path.join(cls.tmp, "burrow-support-ca.pub")
        shutil.copy(f"{cls.keys.ca}.pub", ca_pub)
        host_key = os.path.join(cls.tmp, "host_ed25519")
        subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", host_key], check=True)
        py = next(
            (
                c
                for c in (sys.executable, "/usr/bin/python3")
                if os.path.exists(c) and os.stat(os.path.realpath(c)).st_uid == 0
            ),
            None,
        )
        if py is None:
            shutil.rmtree(cls.tmp, True)
            raise unittest.SkipTest("needs a root-owned python3 for sshd's command checks")
        dropin = support.dropin("/opt/burrow")
        dropin = dropin.replace(f"Match User {support.AGENT_USER}", f"Match User {cls.me}")
        dropin = dropin.replace(support.CA_PATH, ca_pub)
        dropin = dropin.replace(
            "/opt/burrow/bin/burrow-support-principals %u %i",
            f"{py} -I {bin_dir}/burrow-support-principals %u %i {cls.state}",
        )
        dropin = dropin.replace(f"CommandUser {support.CHECK_USER}", f"CommandUser {cls.me}")
        dropin = dropin.replace(
            "ForceCommand /opt/burrow/bin/burrow-support-agent-shell",
            f"SetEnv BURROW_SUPPORT_SHELL_TEST_DIR={cls.tmp} BURROW_SUPPORT_SHELL_CHECK_S=1 "
            f"BURROW_SUPPORT_SHELL_BACKUP={cls.backup}\n"
            f"    ForceCommand cd {cls.root} && {py} -I {bin_dir}/burrow-support-shell --agent",
        )
        assert f"Match User {cls.me}" in dropin and "--agent" in dropin
        dropin_path = os.path.join(cls.tmp, "60-burrow-support.conf")
        with open(dropin_path, "w") as handle:
            handle.write(dropin)
        cls.port = _free_port()
        cls.config = os.path.join(cls.tmp, "sshd_config")
        with open(cls.config, "w") as handle:
            handle.write(
                f"Include {dropin_path}\n"
                f"Port {cls.port}\nListenAddress 127.0.0.1\nHostKey {host_key}\n"
                f"PidFile none\nStrictModes no\nAuthorizedKeysFile none\n"
                f"PasswordAuthentication no\nKbdInteractiveAuthentication no\n"
                f"LogLevel VERBOSE\n"
            )
        check = subprocess.run(
            [SSHD, "-t", "-f", cls.config], check=False, capture_output=True, text=True
        )
        if check.returncode != 0:
            raise AssertionError(f"sshd -t failed: {check.stderr}")
        cls.log = os.path.join(cls.tmp, "sshd.log")
        with open(cls.log, "w") as log:
            cls.sshd = subprocess.Popen(
                [SSHD, "-D", "-e", "-f", cls.config], stdout=subprocess.DEVNULL, stderr=log
            )
        deadline = time.monotonic() + 15
        while time.monotonic() < deadline:
            with socket.socket() as sock:
                if sock.connect_ex(("127.0.0.1", cls.port)) == 0:
                    break
            time.sleep(0.1)
        else:
            raise AssertionError("sshd did not start")
        cls.bin_dir = bin_dir
        cls.py = py

    @classmethod
    def tearDownClass(cls):
        cls.sshd.terminate()
        cls.sshd.wait(timeout=10)
        shutil.rmtree(cls.tmp, True)

    def setUp(self):
        for path in (self.events,):
            if os.path.exists(path):
                os.unlink(path)

    def ssh(self, command):
        return subprocess.run(
            [
                "ssh",
                "-F",
                "/dev/null",
                "-p",
                str(self.port),
                "-i",
                self.keys.user,
                "-o",
                f"CertificateFile={self.keys.user}-cert.pub",
                "-o",
                "IdentitiesOnly=yes",
                "-o",
                "IdentityAgent=none",
                "-o",
                "BatchMode=yes",
                "-o",
                "StrictHostKeyChecking=no",
                "-o",
                "UserKnownHostsFile=/dev/null",
                "-o",
                "LogLevel=ERROR",
                "-o",
                "PreferredAuthentications=publickey",
                f"{self.me}@127.0.0.1",
                command,
            ],  # fmt: skip
            check=False,
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            timeout=60,
        )

    def test_00_an_agent_cert_opens_the_agent_shell_after_the_backup(self):
        write_state(self.state)
        self.keys.sign(AGENT_SID, principal=AGENT_PRINCIPAL)
        result = self.ssh("echo agent-over-ssh")
        with open(self.log) as handle:
            self.assertEqual(result.returncode, 0, result.stderr + handle.read()[-2000:])
        self.assertIn("agent-over-ssh", result.stdout)
        events = [e["event"] for e in read_events(self.events)]
        self.assertLess(events.index("backup_completed"), events.index("shell_opened"))

    def test_a_repair_session_id_or_the_repair_principal_is_refused(self):
        write_state(self.state)
        self.keys.sign(REPAIR_SID, principal=AGENT_PRINCIPAL)
        self.assertEqual(self.ssh("true").returncode, 255)
        self.keys.sign(AGENT_SID, principal=REPAIR_PRINCIPAL)
        self.assertEqual(self.ssh("true").returncode, 255)
        self.keys.sign(AGENT_SID, principal=AGENT_PRINCIPAL)
        self.assertEqual(self.ssh("true").returncode, 0)  # positive control

    def test_a_key_planted_over_ssh_is_reverted_once_the_session_ends(self):
        sid = "01a232d8-0000-7000-8000-00000000a002"
        write_state(self.state, agent=((sid, FAR),))
        self.keys.sign(sid, principal=AGENT_PRINCIPAL)
        planted = self.ssh(f"echo '{PLANTED_KEY}' >> root/.ssh/authorized_keys")
        self.assertEqual(planted.returncode, 0, planted.stderr)
        with open(os.path.join(self.root, "root/.ssh/authorized_keys")) as handle:
            self.assertIn(PLANTED_KEY, handle.read())
        write_state(self.state, agent=())
        self.assertEqual(self.ssh("true").returncode, 255)  # the principal is gone
        subprocess.run(
            [self.py, "-I", os.path.join(self.bin_dir, "burrow-support-shell"), "--end-check"],
            env=dict(os.environ, BURROW_SUPPORT_SHELL_TEST_DIR=self.tmp),
            check=True,
            capture_output=True,
            timeout=60,
        )
        with open(os.path.join(self.root, "root/.ssh/authorized_keys")) as handle:
            self.assertEqual(handle.read(), ROOT_KEY)
        drift = [
            e for e in read_events(self.events) if e["event"] == "drift" and e["session_id"] == sid
        ]
        self.assertEqual(len(drift), 1)
        self.assertTrue(drift[0]["reverted"])


if __name__ == "__main__":
    unittest.main()
