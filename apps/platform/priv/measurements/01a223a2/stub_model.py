#!/usr/bin/env python3
"""A stub model for the 01a223a2 meetings rig (task 01a223a2 v3 stage 4).

Standard library only. Speaks the common chat-completions shape:

  GET  /v1/models            one model; also serves as a stub speech
                             endpoint for the readiness probe, which only
                             lists models
  POST /v1/chat/completions  answers every prompt with one fixed sentence,
                             streaming (server-sent events) or not

A request whose system prompt is the meeting intent classifier's gets
classifier JSON instead. The live prompt template opens "You are the Meeting
Producer's `meetings.intent_classify` classifier" and the inline fallback
"You are a meeting intent classifier"; either mark (CLASSIFIER_MARKS) counts.
core's rig_stub_classifier_contract_test.exs renders the real prompt and
checks it against these marks and ROSTER_LINE, so a prompt change that the
stub no longer recognises goes red there. The answer is
in the classifier's own schema: {"intent", "target_role",
"confidence", "dedupe_key", "evidence_quote"}. When the transcript chunk
(the user message) leads with the meeting assistant's display name, the
answer is `open_question`, quoting the chunk verbatim, and targets the role
the roster line for slug `meeting-assistant` serves, or null when the
assistant holds no role (core then reaches it by name). Anything else is
`off_topic`.

Flags:
  --fail   answer every request with HTTP 503 (a backup that errors)
  --hang   accept every request and never answer (a backup that is
           connected and never replies)

No key is required and none is checked; it rejects nothing. It logs the
method, path and status only, never a request body.
"""

import argparse
import json
import re
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

MODEL = "rig-stub"
SENTENCE = "This is the rig stub answering."


def completion(created, content=SENTENCE):
    return {
        "id": f"chatcmpl-rig-{created}",
        "object": "chat.completion",
        "created": created,
        "model": MODEL,
        "choices": [
            {
                "index": 0,
                "message": {"role": "assistant", "content": content},
                "finish_reason": "stop",
            }
        ],
        "usage": {"prompt_tokens": 0, "completion_tokens": 7, "total_tokens": 7},
    }


CLASSIFIER_MARKS = ("`meetings.intent_classify` classifier", "You are a meeting intent classifier")
ROSTER_LINE = re.compile(r'^- "(?P<name>[^"]+)" \(slug `(?P<slug>[^`]+)`\) serves the `(?P<role>[^`]+)` role', re.M)


def _text(message):
    content = message.get("content") if isinstance(message, dict) else None
    if isinstance(content, list):
        return " ".join(p.get("text", "") for p in content if isinstance(p, dict))
    return content if isinstance(content, str) else ""


def classifier_answer(messages):
    """Classifier JSON for a classifier-shaped request, else None."""
    system = " ".join(_text(m) for m in messages if isinstance(m, dict) and m.get("role") == "system")
    if not any(mark.lower() in system.lower() for mark in CLASSIFIER_MARKS):
        return None
    chunk = next((_text(m) for m in reversed(messages) if isinstance(m, dict) and m.get("role") == "user"), "")
    roster = {m.group("slug"): (m.group("name"), m.group("role")) for m in ROSTER_LINE.finditer(system)}
    name, role = roster.get("meeting-assistant", ("Burrow", None))
    lead = chunk.strip().lower()
    if lead.startswith(name.lower()) and len(lead) > len(name):
        subject = re.sub(r"[^a-z0-9]+", "_", lead[len(name) :]).strip("_")[:40] or "ask"
        return {
            "intent": "open_question",
            "target_role": role,
            "confidence": 0.9,
            "dedupe_key": f"open_question:{subject}",
            "evidence_quote": chunk.strip(),
        }
    return {
        "intent": "off_topic",
        "target_role": None,
        "confidence": 0.2,
        "dedupe_key": "off_topic:small_talk",
        "evidence_quote": "",
    }


def chunk(created, delta, finish=None):
    return {
        "id": f"chatcmpl-rig-{created}",
        "object": "chat.completion.chunk",
        "created": created,
        "model": MODEL,
        "choices": [{"index": 0, "delta": delta, "finish_reason": finish}],
    }


class Handler(BaseHTTPRequestHandler):
    mode = "ok"
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):
        # Method, path and status only (the default line), never a body.
        super().log_message(fmt, *args)

    def _json(self, status, body):
        data = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def _gate(self):
        if self.mode == "fail":
            self._json(503, {"error": {"message": "rig stub: --fail", "type": "unavailable"}})
            return False
        if self.mode == "hang":
            # Hold the connection open and never answer.
            while True:
                time.sleep(3600)
        return True

    def _read_body(self):
        length = int(self.headers.get("Content-Length") or 0)
        raw = self.rfile.read(length) if length else b""
        try:
            return json.loads(raw or b"{}")
        except ValueError:
            return {}

    def do_GET(self):
        if self.path.rstrip("/") in ("/v1/models", "/models"):
            if self._gate():
                self._json(200, {"object": "list", "data": [{"id": MODEL, "object": "model"}]})
        else:
            self._json(404, {"error": {"message": "not found"}})

    def do_POST(self):
        if self.path.rstrip("/") not in ("/v1/chat/completions", "/chat/completions"):
            self._json(404, {"error": {"message": "not found"}})
            return
        body = self._read_body()
        if not self._gate():
            return
        created = int(time.time())
        messages = body.get("messages") if isinstance(body.get("messages"), list) else []
        answer = classifier_answer(messages)
        content = json.dumps(answer) if answer is not None else SENTENCE
        if body.get("stream"):
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Cache-Control", "no-cache")
            self.send_header("Connection", "close")
            self.end_headers()
            events = [
                chunk(created, {"role": "assistant"}),
                chunk(created, {"content": content}),
                chunk(created, {}, "stop"),
            ]
            for event in events:
                self.wfile.write(f"data: {json.dumps(event)}\n\n".encode())
                self.wfile.flush()
            self.wfile.write(b"data: [DONE]\n\n")
            self.wfile.flush()
            self.close_connection = True
        else:
            self._json(200, completion(created, content))


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=18080)
    group = parser.add_mutually_exclusive_group()
    group.add_argument("--fail", action="store_true", help="answer every request with 503")
    group.add_argument("--hang", action="store_true", help="never answer")
    args = parser.parse_args()

    Handler.mode = "fail" if args.fail else "hang" if args.hang else "ok"
    server = ThreadingHTTPServer((args.host, args.port), Handler)
    server.daemon_threads = True
    print(f"rig stub on {args.host}:{args.port} mode={Handler.mode}", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        threading.Thread(target=server.shutdown, daemon=True).start()


if __name__ == "__main__":
    main()
