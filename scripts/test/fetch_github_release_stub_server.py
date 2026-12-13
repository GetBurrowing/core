#!/usr/bin/env python3
"""Loopback stub of the GitHub release host, for
scripts/test/fetch_github_release_binaries_test.sh.

Usage: fetch_github_release_stub_server.py <control_dir>

Binds 127.0.0.1 on an ephemeral port and writes the port to
<control_dir>/port. Serves files from <control_dir>/root. Every request is
appended to <control_dir>/requests.log as "<METHOD> <path> <status>", so a
test can count requests instead of inferring them from output.

Failure injection, re-read on every request so the harness can change it
between tests without a restart. Each file holds one integer: N > 0 means
"the next N requests", -1 means "every request", 0 or absent means off.

  <control_dir>/fail    answer with an error status and no file body. The
                        status is the integer in <control_dir>/status, by
                        default 618 (the non-standard status the release host
                        returned in CI)
  <control_dir>/cut     answer 200, promise more bytes than are sent, and
                        close the connection: a download that dies half way
  <control_dir>/wrong   answer 200 with bytes that are not the file's
  <control_dir>/redirect
                        answer 302 to the same path under /redirected on
                        http://localhost:<port>, as the release host redirects
                        to another host; the other injections then apply to
                        the redirected request, not to the 302

`fail` is consulted first, then `cut`, then `wrong`.
"""
import os
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer

CONTROL = os.path.abspath(sys.argv[1])
ROOT = os.path.join(CONTROL, "root")


def number(name, default):
    try:
        with open(os.path.join(CONTROL, name)) as handle:
            return int(handle.read().strip() or default)
    except (OSError, ValueError):
        return default


def take(name):
    """True if injection `name` applies to this request; counts it down."""
    left = number(name, 0)
    if left > 0:
        with open(os.path.join(CONTROL, name), "w") as handle:
            handle.write(str(left - 1))
    return left != 0


class Handler(BaseHTTPRequestHandler):
    def reply(self, status, body, location=None, promised=None):
        with open(os.path.join(CONTROL, "requests.log"), "a") as log:
            log.write("%s %s %d\n" % (self.command, self.path, status))
        self.send_response(status, "Stub")
        self.send_header("Content-Length", str(promised or len(body)))
        if location:
            self.send_header("Location", location)
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path.startswith("/redirected/"):
            self.path = self.path[len("/redirected"):]
        elif take("redirect"):
            port = self.server.server_address[1]
            target = "http://localhost:%d/redirected%s" % (port, self.path)
            return self.reply(302, b"", target)
        if take("fail"):
            return self.reply(number("status", 618), b"injected failure\n")
        if take("cut"):
            self.close_connection = True
            return self.reply(200, b"half a down", promised=4096)
        if take("wrong"):
            return self.reply(200, b"not the bytes the checksum file lists\n")
        path = os.path.normpath(os.path.join(ROOT, self.path.lstrip("/")))
        if not path.startswith(ROOT + os.sep) or not os.path.isfile(path):
            return self.reply(404, b"not found\n")
        with open(path, "rb") as handle:
            return self.reply(200, handle.read())

    def log_message(self, *_args):
        pass


def main():
    server = HTTPServer(("127.0.0.1", 0), Handler)
    port_file = os.path.join(CONTROL, "port")
    with open(port_file + ".tmp", "w") as handle:
        handle.write(str(server.server_address[1]))
    os.rename(port_file + ".tmp", port_file)
    server.serve_forever()


if __name__ == "__main__":
    main()
