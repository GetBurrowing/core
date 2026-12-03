"""Hosted (do-droplet) agents' privileges TODAY (core task 01a22e44 stage 1).

Run: cd deployment/installer && python3 -m unittest discover -s tests -p 'test_*agent*.py' -v

This pins the state measured in docs/security/hosted-agent-privileges.md, not a
desired state: every native agent on a hosted droplet is in group
burrow-agents, which has passwordless sudo for every command, and the two
secrets files on the droplet are 0600 root (so sudo is the only path to them).

A follow-up build that narrows or removes the grant MUST flip
``HostedAgentPrivilegesTodayTest.test_hosted_agents_have_passwordless_sudo_for_all_today``
and update the doc's ``sudoers`` block: the doc's quoted line is compared with
the render byte-for-byte.

Positive controls: the readers find the sudoers entry in this render, and a
render or doc WITHOUT the grant line fails the reader (it does not pass
vacuously).
"""

import os
import re
import sys
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
INSTALLER = os.path.dirname(HERE)
REPO = os.path.dirname(os.path.dirname(INSTALLER))
DO_DROPLET = os.path.join(HERE, "render_fixtures", "do-droplet.toml")
DO_DROPLET_AUTH = os.path.join(HERE, "render_fixtures", "do-droplet-registry-auth.json")
DOC = os.path.join(REPO, "docs", "security", "hosted-agent-privileges.md")

sys.path.insert(0, INSTALLER)
sys.path.insert(0, HERE)

from test_agents_render import manifest_from, write_files  # noqa: E402

from burrow_install import agents  # noqa: E402
from burrow_install.render import build  # noqa: E402

SUDOERS_PATH = "/etc/sudoers.d/burrow-agents"
SECRETS_ENV = "/opt/burrow/secrets.env"
HOST_ENV = "/etc/burrow-agent-host.env"
TODAY_GRANT = "%burrow-agents ALL=(ALL) NOPASSWD:ALL"


def grant_lines(sudoers_text):
    """The sudoers file's rule lines: not blank, not a comment."""
    return [
        line
        for line in sudoers_text.splitlines()
        if line.strip() and not line.lstrip().startswith("#")
    ]


def the_grant(sudoers_text):
    """The one rule line; fails (never returns None) when there is not exactly one."""
    lines = grant_lines(sudoers_text)
    if len(lines) != 1:
        raise AssertionError(f"expected exactly one sudoers rule line, found {lines!r}")
    return lines[0]


def doc_grant(doc_text):
    """The line inside the doc's ```sudoers fenced block; fails when absent."""
    blocks = re.findall(r"^```sudoers\n(.*?)^```$", doc_text, flags=re.MULTILINE | re.DOTALL)
    if len(blocks) != 1:
        raise AssertionError(f"expected one ```sudoers block in the doc, found {len(blocks)}")
    return the_grant(blocks[0])


OPTION_HEADINGS = (
    "### Option A: no sudo",
    "### Option B: sudo limited to a named command list",
    "### Option C: agents in a sandbox with sudo inside it",
)
TICKET_HEADING = "## Follow-up build ticket (DRAFT, not filed)"
WRONG_IF = "### Wrong if"
PRESCRIPTION = "### Prescription"


def check_doc_structure(doc_text):
    """Fails unless the options are in order and the ticket's falsifier precedes its prescription."""
    lines = doc_text.splitlines()

    def at(heading, after=0):
        for i in range(after, len(lines)):
            if lines[i].startswith(heading):
                return i
        raise AssertionError(f"heading {heading!r} not found after line {after + 1}")

    last = 0
    for heading in OPTION_HEADINGS:
        last = at(heading, last) + 1
    ticket = at(TICKET_HEADING)
    wrong_if = at(WRONG_IF, ticket)
    prescription = at(PRESCRIPTION, ticket)
    if not wrong_if < prescription:
        raise AssertionError(
            "the ticket draft's 'Wrong if' block must come before its prescription"
        )
    if "test_hosted_agents_have_passwordless_sudo_for_all_today" not in "\n".join(
        lines[wrong_if:prescription]
    ):
        raise AssertionError("the 'Wrong if' block must name the pinned test it flips")


def render_files():
    rendered = build(manifest_from(DO_DROPLET), registry_auth=DO_DROPLET_AUTH)
    return write_files(rendered.files["user-data"][0])


class PositiveControl(unittest.TestCase):
    """The readers find what they look for, and refuse a text without it."""

    def setUp(self):
        self.files = render_files()

    def test_reader_finds_the_sudoers_entry_in_the_hosted_render(self):
        self.assertIn(SUDOERS_PATH, self.files)
        self.assertTrue(grant_lines(self.files[SUDOERS_PATH][1]))

    def test_a_sudoers_text_with_no_rule_fails_the_reader(self):
        comments_only = "# Installed by Burrow.\n# no rule here\n"
        with self.assertRaises(AssertionError):
            the_grant(comments_only)

    def test_a_doc_with_no_sudoers_block_fails_the_reader(self):
        with self.assertRaises(AssertionError):
            doc_grant("# Hosted agent privileges\n\nNo block here.\n")

    def test_a_narrowed_grant_is_seen_as_different(self):
        narrowed = "%burrow-agents ALL=(ALL) /usr/bin/true\n"
        self.assertNotEqual(the_grant(narrowed), TODAY_GRANT)

    def test_a_ticket_with_the_prescription_first_fails_the_structure_check(self):
        with open(DOC, encoding="utf-8") as handle:
            doc = handle.read()
        head, ticket = doc.split(TICKET_HEADING, 1)
        wrong_if_part, rest = ticket.split(WRONG_IF, 1)
        falsifier, prescription = rest.split(PRESCRIPTION, 1)
        reordered = (
            head
            + TICKET_HEADING
            + wrong_if_part
            + PRESCRIPTION
            + prescription
            + WRONG_IF
            + falsifier
        )
        with self.assertRaises(AssertionError):
            check_doc_structure(reordered)

    def test_a_doc_missing_an_option_heading_fails_the_structure_check(self):
        with open(DOC, encoding="utf-8") as handle:
            doc = handle.read()
        with self.assertRaises(AssertionError):
            check_doc_structure(doc.replace(OPTION_HEADINGS[1], "### Something else"))


class HostedAgentPrivilegesTodayTest(unittest.TestCase):
    """What a NEW hosted droplet gets today. Flip these when the grant changes."""

    def setUp(self):
        self.files = render_files()

    def test_hosted_agents_have_passwordless_sudo_for_all_today(self):
        self.assertIn(SUDOERS_PATH, self.files, "the hosted render no longer writes sudoers")
        perms, text = self.files[SUDOERS_PATH]
        self.assertEqual(perms, "0440")
        self.assertEqual(
            the_grant(text),
            TODAY_GRANT,
            f"the sudoers line in {SUDOERS_PATH} changed; update "
            "docs/security/hosted-agent-privileges.md and this test",
        )
        self.assertEqual(text, agents.SUDOERS)

    def test_secrets_files_are_0600_on_the_hosted_render(self):
        for path in (SECRETS_ENV, HOST_ENV):
            with self.subTest(path=path):
                self.assertIn(path, self.files)
                self.assertEqual(self.files[path][0], "0600")

    def test_the_docs_sudoers_line_matches_the_render_byte_for_byte(self):
        with open(DOC, encoding="utf-8") as handle:
            quoted = doc_grant(handle.read())
        rendered = the_grant(self.files[SUDOERS_PATH][1])
        self.assertEqual(
            quoted.encode("utf-8"),
            rendered.encode("utf-8"),
            f"the doc quotes sudoers line {quoted!r}; the render has {rendered!r}",
        )


class HostedAgentPrivilegesDocTest(unittest.TestCase):
    """Stage 2: the options and the follow-up ticket draft keep their shape."""

    def test_doc_has_the_three_options_and_the_falsifier_precedes_the_prescription(self):
        with open(DOC, encoding="utf-8") as handle:
            check_doc_structure(handle.read())


if __name__ == "__main__":
    unittest.main()
