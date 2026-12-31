import {describe, it, expect, vi, beforeEach, afterEach} from "vitest"
// The REAL phoenix package the app bundles, resolved as
// reconnect_now_phoenix_contract.test.js does.
import {Socket, LongPoll} from "../../../deps/phoenix"
import {createPageConnect, MARK_RE} from "../../js/lib/page_connect.js"

/**
 * J6 (task 01a2ad34 stage 2). page_connect.js relies on three things in
 * Phoenix's Socket that a version bump could change without a word:
 *   - the `params` function is read for the connect URL each time a transport
 *     is built, on the websocket and on the long-poll transport alike;
 *   - `onOpen` callbacks run once per opened connection, on either transport;
 *   - building a transport that never opens runs no `onOpen` callback.
 * Whichever of this task and a Phoenix upgrade merges second reruns this file.
 */

const built = []

class FakeWebSocket {
  constructor(url) {
    this.url = url
    this.readyState = 0
    this.bufferedAmount = 0
    built.push(this)
  }
  open() {
    this.readyState = 1
    this.onopen()
  }
  send() {}
  close() {
    this.readyState = 3
  }
}

const query = (url) => new URL(url).searchParams

function watchedSocket(opts = {}) {
  const pc = createPageConnect({win: {}})
  const socket = new Socket("ws://app.test/live", {
    transport: FakeWebSocket,
    params: () => ({_csrf_token: "t", ...pc.params()}),
    ...opts,
  })
  pc.watch(socket)
  return {pc, socket}
}

beforeEach(() => {
  built.length = 0
  // Heartbeats and the long poll's first request are timers: keep them still.
  vi.useFakeTimers()
})

afterEach(() => {
  vi.useRealTimers()
})

describe("J6 both transports carry the params on every connect", () => {
  it("websocket, again after a disconnect, then long poll: one mark, n = 1, 2, 3", () => {
    const {socket} = watchedSocket()

    socket.connect()
    expect(built).toHaveLength(1)
    expect(built[0].url.startsWith("ws://app.test/live/websocket?")).toBe(true)
    const mark = query(built[0].url).get("pc_mark")
    expect(mark).toMatch(MARK_RE)
    expect(query(built[0].url).get("pc_n")).toBe("1")
    expect(query(built[0].url).get("_csrf_token")).toBe("t")
    expect(query(built[0].url).has("pc_shell")).toBe(false)
    built[0].open()

    socket.disconnect()
    expect(socket.conn).toBe(null)
    socket.connect()
    expect(built).toHaveLength(2)
    expect(query(built[1].url).get("pc_mark")).toBe(mark)
    expect(query(built[1].url).get("pc_n")).toBe("2")
    built[1].open()

    socket.replaceTransport(LongPoll)
    socket.connect()
    expect(socket.conn).toBeInstanceOf(LongPoll)
    expect(socket.conn.pollEndpoint.startsWith("http://app.test/live/longpoll?")).toBe(true)
    expect(query(socket.conn.pollEndpoint).get("pc_mark")).toBe(mark)
    expect(query(socket.conn.pollEndpoint).get("pc_n")).toBe("3")

    // An open on the long-poll transport counts like any other.
    socket.conn.onopen()
    socket.disconnect()
    socket.transport = FakeWebSocket
    socket.connect()
    expect(query(built[2].url).get("pc_mark")).toBe(mark)
    expect(query(built[2].url).get("pc_n")).toBe("4")
  })

  it("a transport that is built but never opens does not raise the next n", () => {
    const {socket} = watchedSocket()

    socket.connect()
    expect(query(built[0].url).get("pc_n")).toBe("1")
    socket.disconnect()
    socket.connect()
    expect(built).toHaveLength(2)
    expect(query(built[1].url).get("pc_n")).toBe("1")
    expect(query(built[1].url).get("pc_mark")).toBe(query(built[0].url).get("pc_mark"))

    // Reading the URL again, as a logger does on open, moves nothing either.
    socket.endPointURL()
    socket.endPointURL()
    built[1].open()
    socket.disconnect()
    socket.connect()
    expect(query(built[2].url).get("pc_n")).toBe("2")
  })

  it("the timed fallback to long poll carries the same mark and the same n", () => {
    // The page's own setting: a websocket that has not opened after
    // longPollFallbackMs is replaced by long poll through transportConnect().
    const {socket} = watchedSocket({longPollFallbackMs: 2500})

    socket.connect()
    expect(built).toHaveLength(1)
    const mark = query(built[0].url).get("pc_mark")
    expect(query(built[0].url).get("pc_n")).toBe("1")

    vi.advanceTimersByTime(2500)
    expect(socket.conn).toBeInstanceOf(LongPoll)
    expect(query(socket.conn.pollEndpoint).get("pc_mark")).toBe(mark)
    expect(query(socket.conn.pollEndpoint).get("pc_n")).toBe("1")
    socket.disconnect()
  })
})
