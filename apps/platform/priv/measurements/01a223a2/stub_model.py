#!/usr/bin/env python3
"""A stub model for the 01a223a2 meetings rig (task 01a223a2 v3 stage 4).

Standard library only. Speaks the common chat-completions shape:

  GET  /v1/models            one model; also serves as a stub speech
                             endpoint for the readiness probe, which only
                             lists models
  POST /v1/chat/completions  answers every prompt with one fixed sentence,
                             streaming (server-sent events) or not

Flags:
  --fail   answer every request with HTTP 503 (a backup that errors)
  --hang   accept every request and never answer (a backup that is
           connected and never replies)

No key is required and none is checked; it rejects nothing. It logs the
method, path and status only, never a request body.
"""

import argparse
import json
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

MODEL = "rig-stub"
SENTENCE = "This is the rig stub answering."


def completion(created):
    return {
        "id": f"chatcmpl-rig-{created}",
        "object": "chat.completion",
        "created": created,
        "model": MODEL,
        "choices": [
            {
                "index": 0,
                "message": {"role": "assistant", "content": SENTENCE},
                "finish_reason": "stop",
            }
        ],
        "usage": {"prompt_tokens": 0, "completion_tokens": 7, "total_tokens": 7},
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
        if body.get("stream"):
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Cache-Control", "no-cache")
            self.send_header("Connection", "close")
            self.end_headers()
            events = [
                chunk(created, {"role": "assistant"}),
                chunk(created, {"content": SENTENCE}),
                chunk(created, {}, "stop"),
            ]
            for event in events:
                self.wfile.write(f"data: {json.dumps(event)}\n\n".encode())
                self.wfile.flush()
            self.wfile.write(b"data: [DONE]\n\n")
            self.wfile.flush()
            self.close_connection = True
        else:
            self._json(200, completion(created))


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
