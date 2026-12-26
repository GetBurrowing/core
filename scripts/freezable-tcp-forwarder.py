#!/usr/bin/env python3
"""A TCP forwarder that can be frozen, for making a socket that is open but dead.

Task 01a2ab9f stage 1 ("Back in the app faster"). Put it between a browser
and a dev server, load the page through it, then:

  freeze     SIGSTOP the forwarder. Every connection through it stays open on
             both sides and carries nothing, and new connections are accepted
             by the kernel but never answered. This is a link that stalls.
  thaw       SIGCONT. Everything held back flows again.
  blackhole  Stop carrying the connections that exist NOW, for good, without
             closing them; connections made afterwards work. This is what a
             phone sees after its network path changed while it slept (new
             address, expired NAT entry): the old socket still says "open".
  drop       Close the connections that exist NOW (both sides see the close);
             connections made afterwards work. This is a socket the system
             closed while the app was in the background.
  stop       End the forwarder.

Usage:
  freezable-tcp-forwarder.py run --listen 0.0.0.0:4900 --target 127.0.0.1:4000 \\
      --pidfile /tmp/fwd.pid [--delay-ms 0] [--block-websocket]
  freezable-tcp-forwarder.py freeze|thaw|blackhole|drop|stop --pidfile /tmp/fwd.pid

Options for `run`:
  --delay-ms N        hold every chunk for N ms in each direction (a slow but
                      living link).
  --block-websocket   answer a websocket upgrade with 403, so the page has to
                      fall back to long polling.

It logs one line per connection opened, closed or blackholed to stderr:
a time, a connection number and byte counts. It never logs payload.
Standard library only; Python 3.8 or newer.
"""

import argparse
import asyncio
import os
import signal
import sys
import time

SIGNALS = {
    "freeze": signal.SIGSTOP,
    "thaw": signal.SIGCONT,
    "blackhole": signal.SIGUSR1,
    "drop": signal.SIGUSR2,
    "stop": signal.SIGTERM,
}


def log(message):
    sys.stderr.write("%.3f %s\n" % (time.time(), message))
    sys.stderr.flush()


def host_port(value):
    host, _, port = value.rpartition(":")
    if not host or not port.isdigit():
        raise argparse.ArgumentTypeError("expected HOST:PORT, got %r" % value)
    return host, int(port)


def is_websocket_upgrade(first_chunk):
    """True when the first bytes of a connection are a websocket upgrade request."""
    head = first_chunk.split(b"\r\n\r\n", 1)[0].lower()
    return head.startswith(b"get ") and b"upgrade: websocket" in head


class Connection:
    def __init__(self, number):
        self.number = number
        self.dead = False
        self.writers = ()
        self.up = 0
        self.down = 0


class Forwarder:
    def __init__(self, target, delay_ms=0, block_websocket=False):
        self.target = target
        self.delay = delay_ms / 1000.0
        self.block_websocket = block_websocket
        self.connections = set()
        self.count = 0

    def blackhole(self):
        for conn in self.connections:
            conn.dead = True
        log("blackhole connections=%d" % len(self.connections))

    def drop(self):
        for conn in list(self.connections):
            for writer in conn.writers:
                try:
                    writer.close()
                except OSError:
                    pass
        log("drop connections=%d" % len(self.connections))

    async def pump(self, conn, reader, writer, direction, first=None):
        try:
            while True:
                data = first if first is not None else await reader.read(65536)
                first = None
                if not data:
                    break
                if conn.dead:
                    # Keep both sockets open and carry nothing, for good.
                    await asyncio.Event().wait()
                if self.delay:
                    await asyncio.sleep(self.delay)
                writer.write(data)
                await writer.drain()
                if direction == "up":
                    conn.up += len(data)
                else:
                    conn.down += len(data)
        except (ConnectionError, OSError):
            pass

    async def handle(self, client_reader, client_writer):
        self.count += 1
        conn = Connection(self.count)
        first = None
        if self.block_websocket:
            first = await client_reader.read(65536)
            if is_websocket_upgrade(first):
                client_writer.write(b"HTTP/1.1 403 Forbidden\r\ncontent-length: 0\r\nconnection: close\r\n\r\n")
                await client_writer.drain()
                client_writer.close()
                log("conn=%d websocket upgrade refused" % conn.number)
                return
        try:
            server_reader, server_writer = await asyncio.open_connection(*self.target)
        except OSError as error:
            log("conn=%d target refused: %s" % (conn.number, error.__class__.__name__))
            client_writer.close()
            return
        conn.writers = (client_writer, server_writer)
        self.connections.add(conn)
        log("conn=%d open" % conn.number)
        up = asyncio.ensure_future(self.pump(conn, client_reader, server_writer, "up", first))
        down = asyncio.ensure_future(self.pump(conn, server_reader, client_writer, "down"))
        await asyncio.wait([up, down], return_when=asyncio.FIRST_COMPLETED)
        for task in (up, down):
            task.cancel()
        for writer in (client_writer, server_writer):
            try:
                writer.close()
            except OSError:
                pass
        self.connections.discard(conn)
        log("conn=%d closed up=%d down=%d dead=%s" % (conn.number, conn.up, conn.down, conn.dead))


async def serve(args):
    forwarder = Forwarder(args.target, args.delay_ms, args.block_websocket)
    loop = asyncio.get_running_loop()
    stop = asyncio.Event()
    loop.add_signal_handler(signal.SIGUSR1, forwarder.blackhole)
    loop.add_signal_handler(signal.SIGUSR2, forwarder.drop)
    loop.add_signal_handler(signal.SIGTERM, stop.set)
    loop.add_signal_handler(signal.SIGINT, stop.set)
    server = await asyncio.start_server(forwarder.handle, args.listen[0], args.listen[1])
    with open(args.pidfile, "w") as handle:
        handle.write(str(os.getpid()))
    log("listening %s:%d -> %s:%d pid=%d" % (args.listen + args.target + (os.getpid(),)))
    try:
        await stop.wait()
    finally:
        server.close()
        try:
            os.unlink(args.pidfile)
        except OSError:
            pass


def control(command, pidfile):
    with open(pidfile) as handle:
        pid = int(handle.read().strip())
    os.kill(pid, SIGNALS[command])
    print("%s pid=%d" % (command, pid))


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    commands = parser.add_subparsers(dest="command", required=True)
    run = commands.add_parser("run")
    run.add_argument("--listen", type=host_port, required=True)
    run.add_argument("--target", type=host_port, required=True)
    run.add_argument("--pidfile", required=True)
    run.add_argument("--delay-ms", type=int, default=0)
    run.add_argument("--block-websocket", action="store_true")
    for name in SIGNALS:
        commands.add_parser(name).add_argument("--pidfile", required=True)
    args = parser.parse_args(argv)
    if args.command == "run":
        asyncio.run(serve(args))
    else:
        control(args.command, args.pidfile)


if __name__ == "__main__":
    main()
