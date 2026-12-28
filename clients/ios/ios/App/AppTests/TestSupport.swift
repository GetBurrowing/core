import Foundation
import XCTest

@testable import App

/// An in-memory `TokenStore`: host -> bearer.
struct MemoryTokenStore: TokenStore {
    var tokens: [String: String] = [:]
    func token(for host: String) -> String? { tokens[host] }
}

/// Records every request a stubbed URLSession makes and answers it with
/// `StubURLProtocol.respond`. Lets a test assert how many requests went
/// out, to which host, with which Authorization header.
///
/// Every `reset()` starts a new generation, and `session()` tags its
/// configuration with the generation current when it was made. `requests`
/// and `bodies` hold only the current generation's requests; one from an
/// older session (a request an earlier test started and never awaited) is
/// a stray, kept apart in `strays` so it can never shift a count, and
/// `begin(_:)` fails the test it lands in, naming it (task 01a285d6).
final class StubURLProtocol: URLProtocol {
    /// A request from a session made before the last `reset()`.
    struct Stray: Equatable, CustomStringConvertible {
        let method: String
        let path: String
        let generation: Int
        var description: String { "\(method) \(path) (session generation \(generation))" }
    }

    /// The configuration header that carries a session's generation;
    /// `startLoading` strips it before recording, so no assertion sees it.
    private static let generationHeader = "X-Stub-Generation"
    private static let lock = NSLock()
    private static var _generation = 0
    private static var _requests: [URLRequest] = []
    private static var _bodies: [Data?] = []
    private static var _strays: [Stray] = []
    private static var _owners: [Int: String] = [:]
    static var respond: (URLRequest) -> (Int, Data) = { _ in (200, Data("{}".utf8)) }
    /// Response headers per request (task 01a120be: `Upload-Offset`).
    static var respondHeaders: (URLRequest) -> [String: String] = { _ in [:] }
    /// A transport failure (offline, a timeout) instead of an answer.
    static var fail: (URLRequest) -> Error? = { _ in nil }

    static var requests: [URLRequest] {
        lock.lock()
        defer { lock.unlock() }
        return _requests
    }

    /// Each request's body (read from its stream), in request order.
    static var bodies: [Data?] {
        lock.lock()
        defer { lock.unlock() }
        return _bodies
    }

    /// Requests from older generations, in arrival order. `reset()` keeps
    /// them: a stray that lands between two tests is still reported.
    static var strays: [Stray] {
        lock.lock()
        defer { lock.unlock() }
        return _strays
    }

    static func clearStrays() {
        lock.lock()
        _strays = []
        lock.unlock()
    }

    /// Request `index`'s body as a JSON object, or nil.
    static func json(at index: Int) -> [String: Any]? {
        let all = bodies
        guard index < all.count, let data = all[index] else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    /// Forgets the recorded requests and the responders. A new generation
    /// unless `keepingSessions`: a test that resets mid-way and goes on
    /// using a session it already made keeps that session current.
    static func reset(keepingSessions: Bool = false) {
        lock.lock()
        if !keepingSessions { _generation += 1 }
        _requests = []
        _bodies = []
        lock.unlock()
        respond = { _ in (200, Data("{}".utf8)) }
        respondHeaders = { _ in [:] }
        fail = { _ in nil }
    }

    /// The setUp of every test that uses the stub: `reset()`, then fail the
    /// test, at its teardown, for every stray that arrived meanwhile.
    static func begin(_ testCase: XCTestCase) {
        reset()
        lock.lock()
        _owners[_generation] = testCase.name
        lock.unlock()
        testCase.addTeardownBlock { failOnStrays() }
    }

    /// Fails the running test once per stray, then forgets them.
    static func failOnStrays(file: StaticString = #filePath, line: UInt = #line) {
        lock.lock()
        let found = _strays
        let owners = _owners
        _strays = []
        lock.unlock()
        for stray in found {
            let owner = owners[stray.generation].map { ", made by \($0)" } ?? ""
            XCTFail("stray stub request from an earlier test: \(stray)\(owner)", file: file, line: line)
        }
    }

    static func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        lock.lock()
        config.httpAdditionalHeaders = [generationHeader: String(_generation)]
        lock.unlock()
        return URLSession(configuration: config)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let body = request.httpBody ?? request.httpBodyStream.map(Self.read)
        var recorded = request
        let generation = recorded.value(forHTTPHeaderField: Self.generationHeader).flatMap { Int($0) } ?? -1
        recorded.setValue(nil, forHTTPHeaderField: Self.generationHeader)
        Self.lock.lock()
        let current = generation == Self._generation
        if current {
            Self._requests.append(recorded)
            Self._bodies.append(body)
        } else {
            Self._strays.append(
                Stray(method: recorded.httpMethod ?? "GET", path: recorded.url?.path ?? "", generation: generation))
        }
        Self.lock.unlock()
        // A stray gets the default answer: the current test's responder is
        // not its to answer.
        if current, let error = Self.fail(recorded) {
            client?.urlProtocol(self, didFailWithError: error)
            return
        }
        let (status, data) = current ? Self.respond(recorded) : (200, Data("{}".utf8))
        let headers = current ? Self.respondHeaders(recorded) : [:]
        let response = HTTPURLResponse(url: recorded.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private static func read(_ stream: InputStream) -> Data {
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return data
    }
}

/// An in-memory `TokenHostListing`: the hosts that hold a bearer.
struct MemoryTokenHosts: TokenHostListing {
    var hosts: [String] = []
    func storedHosts() -> [String] { hosts }
}
