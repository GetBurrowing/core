#!/usr/bin/env python3
"""Claude Code SubagentStop / Stop hook: report one session's usage to Burrow.

Task 01a114a8 stage 1; running totals and segments from task 01a2acfd
stage 3. Reads the transcript JSONL named by the hook payload on stdin,
summarises it, and POSTs ONE report per Stop to Burrow's
`/api/internal/usage-events`, which feeds
`Platform.Orchestration.DispatchMetrics`.

Each report is the session's RUNNING TOTAL over all models, marked
`"running_total": true`. Core (`Platform.Analytics.UsageReport`) stores only
what is new against the session's last reported total, so the same session
is never counted twice. Never one report per model: core keeps one base per
session_key.

What it counts, from the transcript only, in ONE streaming pass (the file is
never held in memory; real transcripts pass 1 GB):
  * turns: distinct assistant message ids. One API response can be split
    across several JSONL lines that share an id, so lines are not turns.
  * client tool calls: distinct `tool_use` block ids, ALL tools (Bash, Read,
    Burrow MCP tools, ...). Tool NAMES are reported; tool inputs never are.
  * tokens: usage input / output / cache-read / cache-creation, counted once
    per assistant message id (the last line of a split response wins).
  * started_at: the first timestamp of a counted row, ISO-8601 UTC. The
    transcript only grows, so every report of one session carries the same
    value; core uses it to tell a late report (same started_at) from a
    session that started over (a different one).
  * wall_ms: started_at to the HIGHEST timestamp seen so far. It is taken
    from the highest so far, not the row's own, so it never goes down when
    timestamps do.

Task per turn. Each assistant turn is labelled (task_id, stage_id, model).
The task and stage are the UUIDs labelled as such in the most recent user
row with non-empty text. A user row holding only tool results does not
change the label; neither does a compaction summary (`isCompactSummary`,
which can mention old tasks) or a meta row (`isMeta`), EXCEPT a Burrow
channel message: Claude Code stores those as `isMeta` user rows with
`origin.kind == "channel"`, and their `<channel ... task_id="...">` tag is
where a dispatch names its task, so they do set the label. A text row naming
no task labels the turns after it with no task. Only the first
`LABEL_SCAN_CHARS` characters of a text are searched for the task and stage
(a dispatch names them at the top; a long pasted text would otherwise cost
seconds per Stop on a large transcript). A `<synthetic>` assistant row
(written by Claude Code, not the API) keeps the previous turn's model and
never opens a segment of its own. There is no fallback to the
first message: the first message need not name a task at all (a long main
session is sent as soon as any turn names one). A transcript in which NO
turn has a task is not sent, so private sessions stay out. KNOWN LIMIT: a
message that arrives in the middle of a turn is stored as an attachment row,
not a user row, so it does not change the label.

Helpers report too: a helper's transcript starts with its dispatch brief,
which names the task, and SubagentStop reads the helper's own transcript
(`agent_transcript_path`) under the key "<session>:<agent_id>".

Segments. A segment is a maximal run of consecutive turns with the same
(task_id, stage_id, model). Its values (the four token fields, turns,
client_tool_calls, wall_ms) are CUMULATIVE over all models from the
transcript start, so the last segment equals the top-level totals, and the
top level (totals, model, task_id, stage_id) is built FROM the last segment.
At most 100 segments are sent (core refuses more). Beyond that, the oldest
ones fold into ONE leading segment with no task and no stage, carrying the
model of the last folded turn and the cumulative values at its end. They
never fold into a tasked segment, which would file the whole early session
under one task.

Helper rows. Rows with `isSidechain: true` in a MAIN transcript (Stop) are
skipped: they are a helper's, and the helper reports them itself. In a
helper's own transcript (SubagentStop, `agent_transcript_path`) every row
carries `isSidechain: true`, so there they are counted. On Claude Code
2.1.358 a main transcript holds 0 such rows. If an older transcript did hold
some, this hook's first total for it is smaller than the old hook's last
one, and core counts that session again once, as a restart.

Environment (read, never echoed):
  BURROW_RUNTIME_TOKEN  runtime bearer token (required to send)
  BURROW_BASE_URL       e.g. https://suite.example.com (required to send)
  BURROW_AGENT_ID       the agent's UUID (strongly recommended: DispatchMetrics
                        only counts a report whose agent_id matches the dispatch)
  Only these BURROW_ names are read; the pre-rename names are ignored
  (task 01a18dab). An empty value counts as unset.
  CF_ACCESS_CLIENT_ID / CF_ACCESS_CLIENT_SECRET   optional Cloudflare Access pair

The hook never fails the session: every error path exits 0 with a one-line
message on stderr that names the failure class, never the token.

  python3 claude-code-dispatch-usage.py < hook.json      # as a hook
  python3 claude-code-dispatch-usage.py --dry-run < hook.json
  python3 claude-code-dispatch-usage.py --self-test      # fixture check, no network

Installing it (settings.json hooks) is stage 4's job.
"""

import json
import os
import re
import sys
import tempfile
import urllib.error
import urllib.request
from datetime import datetime, timezone

UUID = r"[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}"
LABEL_GAP = r"[\s`'\":=(]*"
TASK_PATTERNS = [
    re.compile(r"task[_ ]id" + LABEL_GAP + "(" + UUID + ")", re.IGNORECASE),
    re.compile(r"\btask" + LABEL_GAP + "(" + UUID + ")", re.IGNORECASE),
]
STAGE_PATTERNS = [
    re.compile(r"stage[_ ]id" + LABEL_GAP + "(" + UUID + ")", re.IGNORECASE),
]
HARNESS = "claude-code"
TIMEOUT_SECONDS = 10
MAX_SEGMENTS = 100
LABEL_SCAN_CHARS = 20000
SYNTHETIC_MODEL = "<synthetic>"
TOKEN_FIELDS = ["input_tokens", "output_tokens", "cache_read_tokens", "cache_write_tokens"]
USAGE_KEYS = {
    "input_tokens": "input_tokens",
    "output_tokens": "output_tokens",
    "cache_read_tokens": "cache_read_input_tokens",
    "cache_write_tokens": "cache_creation_input_tokens",
}
VALUE_FIELDS = TOKEN_FIELDS + ["turns", "client_tool_calls", "wall_ms"]


def _env(env, name):
    """Read ``name`` from ``env``; an empty string counts as unset."""
    return env.get(name) or None


def read_lines(path):
    """Yield the transcript's JSON object rows one at a time (a generator)."""
    with open(path, "r", encoding="utf-8") as handle:
        for raw in handle:
            raw = raw.strip()
            if not raw:
                continue
            try:
                row = json.loads(raw)
            except ValueError:
                continue
            if isinstance(row, dict):
                yield row


def message_text(message):
    content = message.get("content")
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        return "\n".join(
            block.get("text", "")
            for block in content
            if isinstance(block, dict) and block.get("type") == "text"
        )
    return ""


def first_match(patterns, text):
    text = text[:LABEL_SCAN_CHARS]
    for pattern in patterns:
        found = pattern.search(text)
        if found:
            return found.group(1).lower()
    return None


def channel_row(row):
    """A Burrow channel message: an isMeta user row whose origin kind is channel."""
    origin = row.get("origin")
    return isinstance(origin, dict) and origin.get("kind") == "channel"


def parse_ts(value):
    if not isinstance(value, str):
        return None
    try:
        parsed = datetime.fromisoformat(value.replace("Z", "+00:00"))
    except ValueError:
        return None
    if parsed.tzinfo is None:
        parsed = parsed.replace(tzinfo=timezone.utc)
    return parsed


def iso_utc(ts):
    return ts.astimezone(timezone.utc).isoformat().replace("+00:00", "Z")


def _usage_values(usage):
    values = {}
    for field, key in USAGE_KEYS.items():
        try:
            values[field] = max(0, int(usage.get(key) or 0))
        except (TypeError, ValueError):
            values[field] = 0
    return values


def fold_segments(segments):
    """At most MAX_SEGMENTS: the oldest fold into ONE untasked leading segment."""
    if len(segments) <= MAX_SEGMENTS:
        return segments
    folded = segments[len(segments) - MAX_SEGMENTS]
    lead = dict(folded)
    lead["task_id"] = None
    lead["stage_id"] = None
    # `folded` is the last folded segment: its model is the last folded
    # turn's, and its values are cumulative up to that turn.
    return [lead] + segments[len(segments) - MAX_SEGMENTS + 1:]


def summarise(rows, own_sidechain=False):
    """One pass over ``rows`` (any iterable). ``own_sidechain``: the rows are a
    helper's own transcript, whose rows all carry isSidechain and count."""
    usage_by_message = {}
    tool_ids = {}
    totals = dict((field, 0) for field in TOKEN_FIELDS)
    first_ts = None
    max_ts = None
    label_task = None
    label_stage = None
    session_id = None
    segments = []

    for row in rows:
        if row.get("isSidechain") is True and not own_sidechain:
            continue
        ts = parse_ts(row.get("timestamp"))
        if ts is not None:
            if first_ts is None:
                first_ts = ts
            if max_ts is None or ts > max_ts:
                max_ts = ts
        session_id = session_id or row.get("sessionId")
        message = row.get("message") if isinstance(row.get("message"), dict) else {}

        if row.get("type") == "user":
            if row.get("isCompactSummary") is True:
                continue
            if row.get("isMeta") is True and not channel_row(row):
                continue
            text = message_text(message)
            if text:
                label_task = first_match(TASK_PATTERNS, text)
                label_stage = first_match(STAGE_PATTERNS, text)
            continue

        if row.get("type") != "assistant":
            continue

        message_id = message.get("id") or row.get("uuid")
        if not message_id:
            continue
        synthetic = message.get("model") == SYNTHETIC_MODEL
        if synthetic and not segments:
            continue
        model = message.get("model") or (segments[-1]["model"] if segments else "unknown")
        if synthetic:
            model = segments[-1]["model"]

        if message_id not in usage_by_message:
            usage_by_message[message_id] = dict((field, 0) for field in TOKEN_FIELDS)
            label = (label_task, label_stage, model)
            opens = not segments or (segments[-1]["task_id"], segments[-1]["stage_id"], segments[-1]["model"]) != label
            # A synthetic row joins the current segment (one exists, see above).
            if opens and not synthetic:
                segments.append({"task_id": label_task, "stage_id": label_stage, "model": model})

        usage = message.get("usage")
        if isinstance(usage, dict):
            # Last line of a split response wins; the usage repeats per line.
            new = _usage_values(usage)
            old = usage_by_message[message_id]
            for field in TOKEN_FIELDS:
                totals[field] += new[field] - old[field]
            usage_by_message[message_id] = new

        content = message.get("content")
        if isinstance(content, list):
            for block in content:
                if isinstance(block, dict) and block.get("type") == "tool_use":
                    tool_ids[block.get("id") or len(tool_ids)] = block.get("name") or "unknown"

        segment = segments[-1]
        for field in TOKEN_FIELDS:
            segment[field] = totals[field]
        segment["turns"] = len(usage_by_message)
        segment["client_tool_calls"] = len(tool_ids)
        if first_ts is not None and max_ts is not None:
            segment["wall_ms"] = int((max_ts - first_ts).total_seconds() * 1000)
        else:
            segment["wall_ms"] = 0

    segments = fold_segments(segments)
    last = segments[-1] if segments else None
    summary = {
        "segments": segments,
        "has_task": any(s["task_id"] for s in segments),
        "task_id": last["task_id"] if last else None,
        "stage_id": last["stage_id"] if last else None,
        "model": last["model"] if last else "unknown",
        "tool_names": sorted(set(tool_ids.values())),
        "started_at": iso_utc(first_ts) if first_ts is not None else None,
        "session_id": session_id,
    }
    for field in VALUE_FIELDS:
        summary[field] = last[field] if last else 0
    return summary


def build_payload(summary, hook, env):
    session = summary.get("session_id") or hook.get("session_id") or "unknown"
    subagent = hook.get("agent_id") or ""
    metadata = {
        "turns": summary["turns"],
        "client_tool_calls": summary["client_tool_calls"],
        "wall_ms": summary["wall_ms"],
        "harness": HARNESS,
    }
    if summary["stage_id"]:
        metadata["stage_id"] = summary["stage_id"]

    payload = {
        "model": summary["model"],
        "provider": "anthropic",
        "session_key": (session + ":" + subagent) if subagent else session,
        "task_id": summary["task_id"],
        "input_tokens": summary["input_tokens"],
        "output_tokens": summary["output_tokens"],
        "cache_read_tokens": summary["cache_read_tokens"],
        "cache_write_tokens": summary["cache_write_tokens"],
        "tool_calls": summary["tool_names"],
        "running_total": True,
        "started_at": summary["started_at"],
        "segments": [dict((k, s[k]) for k in ["task_id", "stage_id", "model"] + VALUE_FIELDS) for s in summary["segments"]],
        "metadata": metadata,
    }
    agent_id = _env(env, "BURROW_AGENT_ID")
    if agent_id:
        payload["agent_id"] = agent_id
    return payload


def post(payload, env):
    token = _env(env, "BURROW_RUNTIME_TOKEN")
    base = _env(env, "BURROW_BASE_URL")
    if not token or not base:
        return "skipped: BURROW_RUNTIME_TOKEN or BURROW_BASE_URL unset"
    headers = {
        "Content-Type": "application/json",
        "Authorization": "Bearer " + token,
        "User-Agent": "suite-dispatch-usage-hook/1",
    }
    if env.get("CF_ACCESS_CLIENT_ID") and env.get("CF_ACCESS_CLIENT_SECRET"):
        headers["CF-Access-Client-Id"] = env["CF_ACCESS_CLIENT_ID"]
        headers["CF-Access-Client-Secret"] = env["CF_ACCESS_CLIENT_SECRET"]
    request = urllib.request.Request(
        base.rstrip("/") + "/api/internal/usage-events",
        data=json.dumps(payload).encode("utf-8"),
        headers=headers,
        method="POST",
    )
    try:
        with urllib.request.urlopen(request, timeout=TIMEOUT_SECONDS) as response:
            return "sent: HTTP %d" % response.status
    except urllib.error.HTTPError as error:
        return "failed: HTTP %d" % error.code
    except Exception as error:  # noqa: BLE001 - a hook must never raise
        return "failed: " + type(error).__name__


def transcript_path(hook):
    """(path, own_sidechain): a helper's own transcript counts its sidechain rows."""
    for key in ("agent_transcript_path", "transcript_path"):
        value = hook.get(key)
        if isinstance(value, str) and value:
            return os.path.expanduser(value), key == "agent_transcript_path"
    return None, False


def run(stdin_text, env, dry_run=False):
    try:
        hook = json.loads(stdin_text or "{}")
    except ValueError:
        return "skipped: hook payload is not JSON"
    hook = hook if isinstance(hook, dict) else {}
    path, own_sidechain = transcript_path(hook)
    if not path or not os.path.isfile(path):
        return "skipped: no transcript"
    summary = summarise(read_lines(path), own_sidechain=own_sidechain)
    if not summary["has_task"]:
        return "skipped: not a Burrow dispatch (no turn names a task id)"
    payload = build_payload(summary, hook, env)
    if dry_run:
        return json.dumps(payload, sort_keys=True)
    return post(payload, env)


# ── self-test ──────────────────────────────────────────────────────────

def core_rule_failures(payload):
    """The checks core makes before it accepts a report (usage_report.ex)."""
    failures = []
    segments = payload.get("segments")
    if not isinstance(segments, list) or not segments:
        return ["segments missing or empty"]
    if len(segments) > MAX_SEGMENTS:
        failures.append("more than %d segments: %d" % (MAX_SEGMENTS, len(segments)))
    for seg in segments:
        for field in VALUE_FIELDS:
            value = seg.get(field)
            if not isinstance(value, int) or isinstance(value, bool) or value < 0:
                failures.append("segment %s not a non-negative integer: %r" % (field, value))
    for before, after in zip(segments, segments[1:]):
        for field in VALUE_FIELDS:
            if after[field] < before[field]:
                failures.append("segments decrease in %s" % field)
    top = dict((f, payload[f]) for f in TOKEN_FIELDS)
    top.update((f, payload["metadata"].get(f)) for f in ["turns", "client_tool_calls", "wall_ms"])
    last = dict((f, segments[-1][f]) for f in VALUE_FIELDS)
    if last != top:
        failures.append("last segment %r differs from the top level %r" % (last, top))
    if payload.get("model") != segments[-1].get("model"):
        failures.append("top-level model %r is not the last segment's" % payload.get("model"))
    return failures


def seg(task, stage, model, inp, out, cr, cw, turns, tools, wall):
    return {
        "task_id": task, "stage_id": stage, "model": model,
        "input_tokens": inp, "output_tokens": out, "cache_read_tokens": cr, "cache_write_tokens": cw,
        "turns": turns, "client_tool_calls": tools, "wall_ms": wall,
    }


def dry_payload(fixture, failures, hook_extra=None, env=None):
    """Exactly ONE payload object for ``fixture``, or None (with a failure)."""
    hook = {"session_id": "s", "transcript_path": fixture}
    hook.update(hook_extra or {})
    out = run(json.dumps(hook), env or {}, dry_run=True)
    try:
        payload = json.loads(out)
    except ValueError:
        failures.append("%s: not exactly one JSON payload: %r" % (os.path.basename(fixture), out[:120]))
        return None
    if not isinstance(payload, dict):
        failures.append("%s: not exactly one payload object" % os.path.basename(fixture))
        return None
    return payload


def write_rows(rows):
    with tempfile.NamedTemporaryFile("w", suffix=".jsonl", delete=False) as handle:
        for row in rows:
            handle.write(json.dumps(row) + "\n")
        return handle.name


def two_task_self_test(here, failures):
    """The two-task fixture: task per turn, models A/B/A, helper and compaction rows."""
    fixture = os.path.join(here, "fixtures", "claude-code-transcript-two-tasks.jsonl")
    t1, s1 = "0aaa1111-1111-7111-8111-111111111111", "0aaa1111-5555-7555-8555-555555555555"
    t2, s2 = "0bbb2222-2222-7222-8222-222222222222", "0bbb2222-6666-7666-8666-666666666666"
    a, b = "claude-opus-5-5", "claude-sonnet-4-6"
    # Read off the fixture by hand. The first user message names no task;
    # a tool_result-only row, a compaction summary naming t2, a helper row, a
    # plain isMeta row naming t1 and a trailing user row change nothing; t2 is
    # named by a Burrow channel row (isMeta, origin kind "channel"); msg_4's
    # timestamp goes backwards; msg_5 is split over two lines.
    want = [
        seg(None, None, a, 1, 10, 100, 5, 1, 0, 5000),
        seg(t1, s1, a, 3, 30, 300, 5, 2, 1, 70000),
        seg(t1, s1, b, 6, 60, 600, 5, 3, 1, 90000),
        seg(t1, s1, a, 10, 100, 1000, 15, 4, 1, 110000),
        seg(t2, s2, a, 15, 150, 1500, 15, 5, 2, 191000),
        seg(None, None, a, 21, 210, 2100, 15, 6, 2, 250000),
    ]
    sentinel_token = "tok-SENTINEL-must-not-appear"
    env = {"BURROW_RUNTIME_TOKEN": sentinel_token}
    out = run(json.dumps({"session_id": "s", "transcript_path": fixture}), env, dry_run=True)
    if out.startswith("skipped"):
        failures.append("two-task: a session whose first message names no task was not sent: %r" % out)
        return 1
    if sentinel_token in out:
        failures.append("two-task: the runtime token appears in the payload")
    payload = dry_payload(fixture, failures, env=env)
    if payload is None:
        return 1
    got = payload.get("segments")
    if got != want:
        failures.append("two-task segments:\n  got  %r\n  want %r" % (got, want))
    if not got or len(got) < 6 or (got[4].get("task_id"), got[4].get("stage_id")) != (t2, s2):
        failures.append("two-task: the channel row (isMeta, origin channel) did not set the task label")
    if got and len(got) >= 6 and got[5].get("task_id") is not None:
        failures.append("two-task: a plain isMeta row changed the task label")
    if got and got[0].get("task_id") is not None:
        failures.append("two-task: first segment has a task though the first message names none")
    failures.extend("two-task: " + f for f in core_rule_failures(payload))
    if payload.get("running_total") is not True:
        failures.append("two-task: running_total is %r, want True" % payload.get("running_total"))
    if payload.get("started_at") != "2026-10-08T06:00:00Z":
        failures.append("two-task: started_at %r" % payload.get("started_at"))
    if payload.get("model") != a or payload.get("task_id") is not None:
        failures.append("two-task top level: model %r task %r" % (payload.get("model"), payload.get("task_id")))
    if payload["metadata"].get("wall_ms") != 250000:
        failures.append("two-task: wall_ms %r runs past the last answer" % payload["metadata"].get("wall_ms"))
    if "stage_id" in payload["metadata"]:
        failures.append("two-task: top-level stage_id set after an untasked prompt")
    return 1


def inline_self_tests(failures):
    """Small transcripts built here: fallback, folding, helpers, memory."""
    checks = 0
    t1 = "0ccc3333-3333-7333-8333-333333333333"
    t2 = "0ddd4444-4444-7444-8444-444444444444"
    opus, sonnet = "claude-opus-5-5", "claude-sonnet-4-6"

    def user(text, ts, **extra):
        row = {"type": "user", "sessionId": "inline-0001", "timestamp": ts,
               "message": {"role": "user", "content": text}}
        row.update(extra)
        return row

    def answer(mid, model, ts, inp=1, **extra):
        row = {"type": "assistant", "sessionId": "inline-0001", "timestamp": ts,
               "message": {"id": mid, "role": "assistant", "model": model, "content": [],
                           "usage": {"input_tokens": inp, "output_tokens": 0,
                                     "cache_read_input_tokens": 0, "cache_creation_input_tokens": 0}}}
        row.update(extra)
        return row

    # No first-message fallback: the first message names t1, a later text
    # prompt names none, so the turns after it carry no task.
    rows = [user("task " + t1, "2026-10-09T00:00:00Z"), answer("m1", opus, "2026-10-09T00:00:01Z"),
            user("something else", "2026-10-09T00:00:02Z"), answer("m2", opus, "2026-10-09T00:00:03Z")]
    labels = [s["task_id"] for s in summarise(iter(rows))["segments"]]
    if labels != [t1, None]:
        failures.append("fallback: segment tasks %r, want [t1, None]" % labels)
    checks += 1

    # More than 100 segments: 130 turns alternating t1/t2, models alternating
    # opus/sonnet. The first 31 fold into one untasked segment with the model
    # of turn 30 (opus), cumulative to it; 99 follow it.
    rows = []
    for i in range(130):
        ts = "2026-10-09T01:%02d:%02dZ" % (i // 60, i % 60)
        rows.append(user("task " + (t1 if i % 2 == 0 else t2), ts))
        rows.append(answer("f%d" % i, opus if i % 2 == 0 else sonnet, ts))
    path = write_rows(rows)
    try:
        payload = dry_payload(path, failures)
    finally:
        os.unlink(path)
    if payload is not None:
        segments = payload["segments"]
        if len(segments) != MAX_SEGMENTS:
            failures.append("fold: %d segments, want %d" % (len(segments), MAX_SEGMENTS))
        lead = segments[0]
        if (lead["task_id"], lead["stage_id"], lead["model"], lead["turns"], lead["input_tokens"]) != (None, None, opus, 31, 31):
            failures.append("fold: leading segment %r" % lead)
        if segments[1]["task_id"] != t2 or segments[1]["turns"] != 32:
            failures.append("fold: first kept segment %r" % segments[1])
        if payload["input_tokens"] != 130 or payload["metadata"]["turns"] != 130:
            failures.append("fold: top level lost turns: %r" % payload["input_tokens"])
        failures.extend("fold: " + f for f in core_rule_failures(payload))
    checks += 1

    # A helper's own transcript (SubagentStop): every row is isSidechain and
    # counts. The same rows read as a MAIN transcript (Stop) are skipped.
    rows = [user("Dispatch brief: task_id " + t1, "2026-10-09T02:00:00Z", isSidechain=True),
            answer("h1", opus, "2026-10-09T02:00:05Z", inp=7, isSidechain=True)]
    path = write_rows(rows)
    try:
        own = dry_payload(path, failures, {"agent_id": "helper-1", "agent_transcript_path": path})
        main = run(json.dumps({"session_id": "s", "transcript_path": path}), {}, dry_run=True)
    finally:
        os.unlink(path)
    if own is not None and (own["input_tokens"] != 7 or own["session_key"] != "inline-0001:helper-1"):
        failures.append("helper transcript: got input %r key %r" % (own["input_tokens"], own["session_key"]))
    if not main.startswith("skipped: not a Burrow dispatch"):
        failures.append("helper rows in a main transcript were counted: %r" % main[:120])
    checks += 2

    # A <synthetic> row (Claude Code's own, zero usage) keeps the previous
    # model and opens no segment; as the first assistant row it is ignored.
    rows = [user("task " + t1, "2026-10-09T04:00:00Z"),
            answer("s0", "<synthetic>", "2026-10-09T04:00:01Z", inp=0),
            answer("m1", opus, "2026-10-09T04:00:02Z"),
            answer("s1", "<synthetic>", "2026-10-09T04:00:03Z", inp=0)]
    got = [(s["task_id"], s["model"], s["turns"]) for s in summarise(iter(rows))["segments"]]
    if got != [(t1, opus, 2)]:
        failures.append("synthetic: segments %r, want one opus segment of 2 turns" % got)
    checks += 1

    # Only the first LABEL_SCAN_CHARS characters of a text name the task.
    rows = [user("x" * LABEL_SCAN_CHARS + " task " + t1, "2026-10-09T05:00:00Z"),
            answer("m1", opus, "2026-10-09T05:00:01Z"),
            user("task " + t2 + " " + "x" * LABEL_SCAN_CHARS, "2026-10-09T05:00:02Z"),
            answer("m2", opus, "2026-10-09T05:00:03Z")]
    labels = [s["task_id"] for s in summarise(iter(rows))["segments"]]
    if labels != [None, t2]:
        failures.append("scan limit: segment tasks %r, want [None, t2]" % labels)
    checks += 1

    # read_lines streams: it is a generator, not a list.
    path = write_rows([user("x", "2026-10-09T03:00:00Z")])
    try:
        lines = read_lines(path)
        if isinstance(lines, list) or not hasattr(lines, "__next__"):
            failures.append("read_lines returns a %s, not a generator" % type(lines).__name__)
        list(lines)
    finally:
        os.unlink(path)
    checks += 1
    return checks


def env_self_test(failures):
    """BURROW_ names only; the pre-rename names are ignored. Returns the count."""
    # Built, not written out, so this file carries no legacy token for the
    # core repo guard (burrow_env_fallback_guard_test.exs) to flag.
    legacy = lambda suffix: "SUITE" + "_" + suffix
    names = ["RUNTIME_TOKEN", "BASE_URL", "AGENT_ID"]
    checks = 0
    for suffix in names:
        burrow, old = "BURROW_" + suffix, legacy(suffix)
        if _env({burrow: "new"}, burrow) != "new":
            failures.append("%s only: not read" % burrow)
        if _env({old: "old"}, burrow) is not None:
            failures.append("%s only: the legacy name was read" % burrow)
        if _env({burrow: "", old: "old"}, burrow) is not None:
            failures.append("%s empty: the legacy name was read" % burrow)
        checks += 3

    # The payload path end to end: a legacy-only env yields no agent id,
    # BURROW_AGENT_ID is used. post() is never reached (dry run).
    here = os.path.dirname(os.path.abspath(__file__))
    fixture = os.path.join(here, "fixtures", "claude-code-transcript.jsonl")
    hook = json.dumps({"session_id": "s", "agent_id": "sub-1", "transcript_path": fixture})
    legacy_only = json.loads(run(hook, {legacy("AGENT_ID"): "legacy-agent"}, dry_run=True))
    burrow_only = json.loads(run(hook, {"BURROW_AGENT_ID": "new-agent"}, dry_run=True))
    if legacy_only.get("agent_id") == "legacy-agent":
        failures.append("the legacy agent id name was read")
    if burrow_only.get("agent_id") != "new-agent":
        failures.append("BURROW_AGENT_ID not used: %r" % burrow_only.get("agent_id"))
    checks += 2

    # The skip message names the BURROW_ names.
    if post({}, {}) != "skipped: BURROW_RUNTIME_TOKEN or BURROW_BASE_URL unset":
        failures.append("skip message: %r" % post({}, {}))
    checks += 1
    return checks


def self_test():
    here = os.path.dirname(os.path.abspath(__file__))
    fixture = os.path.join(here, "fixtures", "claude-code-transcript.jsonl")
    summary = summarise(read_lines(fixture))

    # Literal expected values, read off the fixture by hand: three assistant
    # messages (msg_A is split across two lines and counted once), three
    # tool_use blocks, usage summed once per message. One task, one model:
    # one segment, equal to the top level.
    task, stage, model = "01a114a8-3d13-7001-b220-c961fc575b48", "01a114b0-423c-7002-8e73-d06c2a56549a", "claude-opus-5-5"
    expected = {
        "task_id": task,
        "stage_id": stage,
        "turns": 3,
        "client_tool_calls": 3,
        "tool_names": ["Bash", "Read", "mcp__startup-suite__task_ack"],
        "input_tokens": 17,
        "output_tokens": 90,
        "cache_read_tokens": 600,
        "cache_write_tokens": 60,
        "wall_ms": 123500,
        "model": model,
        "session_id": "fixture-session-0001",
        "started_at": "2026-10-07T05:00:00Z",
        "segments": [seg(task, stage, model, 17, 90, 600, 60, 3, 3, 123500)],
    }
    failures = ["%s: got %r, want %r" % (k, summary.get(k), v) for k, v in expected.items() if summary.get(k) != v]

    sentinel_token = "tok-SENTINEL-must-not-appear"
    env = {"BURROW_RUNTIME_TOKEN": sentinel_token, "BURROW_AGENT_ID": "019dc658-b64c-7deb-bad7-c34d86924e32"}
    hook = json.dumps({"session_id": "s", "agent_id": "sub-1", "transcript_path": fixture})
    dry = run(hook, env, dry_run=True)
    if sentinel_token in dry:
        failures.append("the runtime token appears in the payload")
    if "SECRET-SHOULD-NOT-LEAVE" in dry:
        failures.append("a tool input appears in the payload")
    payload = json.loads(dry)
    if payload["metadata"] != {
        "turns": 3,
        "client_tool_calls": 3,
        "harness": "claude-code",
        "stage_id": stage,
        "wall_ms": 123500,
    }:
        failures.append("metadata: got %r" % payload["metadata"])
    if payload.get("running_total") is not True or payload.get("started_at") != "2026-10-07T05:00:00Z":
        failures.append("running_total / started_at: got %r / %r" % (payload.get("running_total"), payload.get("started_at")))
    failures.extend(core_rule_failures(payload))
    if payload.get("agent_id") != "019dc658-b64c-7deb-bad7-c34d86924e32":
        failures.append("agent_id not taken from BURROW_AGENT_ID")
    if payload.get("session_key") != "fixture-session-0001:sub-1":
        failures.append("session_key: got %r" % payload.get("session_key"))

    # No turn names a task -> nothing is sent (post() is never reached, so
    # this cannot touch the network).
    no_task_path = write_rows([
        {"type": "user", "message": {"role": "user", "content": "hi"}},
        {"type": "assistant", "message": {"id": "m", "model": model, "content": [], "usage": {"input_tokens": 1}}},
    ])
    try:
        no_task = run(json.dumps({"transcript_path": no_task_path}), env)
    finally:
        os.unlink(no_task_path)
    if not no_task.startswith("skipped: not a Burrow dispatch"):
        failures.append("a transcript in which no turn has a task was not skipped: %r" % no_task)

    two_task_checks = two_task_self_test(here, failures)
    inline_checks = inline_self_tests(failures)
    env_checks = env_self_test(failures)

    if failures:
        for failure in failures:
            print("FAIL " + failure)
        return 1
    print("SELF-TEST OK (%d checks)" % (len(expected) + 7 + two_task_checks + inline_checks + env_checks))
    return 0


def main(argv):
    if "--self-test" in argv:
        return self_test()
    try:
        message = run(sys.stdin.read(), os.environ, dry_run="--dry-run" in argv)
    except Exception as error:  # noqa: BLE001 - a hook must never raise
        message = "failed: " + type(error).__name__
    if "--dry-run" in argv:
        print(message)
    else:
        sys.stderr.write("[dispatch-usage] " + message + "\n")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
