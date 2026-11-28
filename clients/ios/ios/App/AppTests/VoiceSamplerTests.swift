import AVFoundation
import CryptoKit
import XCTest

@testable import App

/// The system synthesizer: which voice each sentence was spoken in.
@MainActor
private final class FakeSampleSpeech: SampleSpeaking {
    var onFinish: (() -> Void)?
    private(set) var spoken: [(text: String, voiceID: String)] = []
    private(set) var stops = 0
    var installed: Set<String> = ["en-best", "com.apple.voice.compact.en-US.Samantha"]

    func speak(_ text: String, voiceID: String) -> Bool {
        guard installed.contains(voiceID) else { return false }
        spoken.append((text, voiceID))
        return true
    }

    func stop() { stops += 1 }

    func end() { onFinish?() }
}

/// The clip player: which files were played.
@MainActor
private final class FakeClips: ClipPlaying {
    var onFinish: ((Bool) -> Void)?
    private(set) var played: [URL] = []
    private(set) var stops = 0
    var refuse = false

    func play(_ file: URL) throws {
        if refuse { throw ClipPlaybackError.refused }
        played.append(file)
    }

    func stop() { stops += 1 }

    func end(_ ok: Bool = true) { onFinish?(ok) }
}

/// Serves fixed bytes and counts every fetch.
private final class CountingClipFetcher: ClipFetching, @unchecked Sendable {
    private let lock = NSLock()
    private var urls: [URL] = []
    var fails = false

    var fetched: [URL] { lock.withLock { urls } }

    func fetch(_ url: URL) async throws -> Data {
        lock.withLock { urls.append(url) }
        if fails { throw ClipPlaybackError.http(404) }
        return Data("m4a bytes for \(url.lastPathComponent)".utf8)
    }
}

/// Model files: every fetch is counted, none is ever expected.
private final class ModelFetcherSpy: PocketFileFetching, @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var fetches: Int { lock.withLock { count } }

    func fetch(_ url: URL, to staging: URL, from offset: Int64, progress: @escaping @Sendable (Int64) -> Void) async throws {
        lock.withLock { count += 1 }
        throw PocketFetchError.http(500)
    }
}

/// The Pocket engine: loads and syntheses counted, none expected.
@MainActor
private final class EngineSpy: PocketEngine {
    private(set) var loads = 0
    private(set) var syntheses = 0
    func load() async throws { loads += 1 }
    func synthesize(_ text: String, voice: String) async throws -> PocketPCM {
        syntheses += 1
        return PocketPCM(samples: [], sampleRate: 24_000)
    }
    func release() {}
}

private final class SampleBackend: VoiceAudioSessionBackend {
    var category: AVAudioSession.Category = .ambient
    var mode: AVAudioSession.Mode = .default
    var categoryOptions: AVAudioSession.CategoryOptions = []
    var routePortTypes: [AVAudioSession.Port] = [.builtInMic, .builtInSpeaker]
    var hasOutputRoute = true
    var isOtherAudioPlaying = false
    private(set) var activations: [Bool] = []

    func setCategory(_ category: AVAudioSession.Category, mode: AVAudioSession.Mode, options: AVAudioSession.CategoryOptions) throws {
        self.category = category
        self.mode = mode
        categoryOptions = options
    }

    func setActive(_ active: Bool, options: AVAudioSession.SetActiveOptions) throws { activations.append(active) }
}

private struct SampleVoices: ReplyVoiceCatalog {
    func installedVoices() -> [ReplyVoice] {
        [
            ReplyVoice(id: "en-best", name: "Zoe", quality: .premium, language: "en-US"),
            ReplyVoice(
                id: "com.apple.speech.synthesis.voice.Albert", name: "Albert", quality: .default, language: "en-US",
                isNovelty: true),
        ]
    }
}

@MainActor
private final class SampleNoCall: VoiceCallState {
    var hasCall: Bool { false }
}

@MainActor
private final class IdleTranscriber: VoiceTranscribing {
    func capabilityInputs() async -> VoiceCapabilityInputs { VoiceCapabilityInputs(osSupported: true) }
    func prepare() async throws {}
    func start(onPartial: @escaping @MainActor (String) -> Void) async throws {}
    func finish() async -> String { "" }
    func cancel() {}
}

@MainActor
private func settle() async {
    for _ in 0..<40 { await Task.yield() }
}

/// Task 01a22398 stage 3: hearing a reply voice before picking it.
@MainActor
final class VoiceSamplerTests: XCTestCase {
    private var cache: URL!
    private var root: URL!
    private var speech: FakeSampleSpeech!
    private var clips: FakeClips!
    private var fetcher: CountingClipFetcher!
    private var events: [VoiceSampleEvent] = []

    private let marius = URL(string: "https://example.invalid/audio/voice-samples/marius.m4a?v=dcc4ff68a437")!

    override func setUp() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("sampler-tests-\(UUID().uuidString)")
        cache = base.appendingPathComponent("cache")
        root = base.appendingPathComponent("model")
        speech = FakeSampleSpeech()
        clips = FakeClips()
        fetcher = CountingClipFetcher()
        events = []
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: cache.deletingLastPathComponent())
    }

    private func makeSampler() -> VoiceSampler {
        let sampler = VoiceSampler(speech: speech, clips: clips, fetcher: fetcher, cache: cache)
        sampler.onEvent = { [unowned self] in self.events.append($0) }
        return sampler
    }

    // MARK: The sampler

    func testASystemVoiceSpeaksTheSampleSentenceInThatExactVoice() {
        let sampler = makeSampler()
        sampler.play(voice: "com.apple.voice.compact.en-US.Samantha", clip: nil)
        XCTAssertEqual(speech.spoken.map(\.voiceID), ["com.apple.voice.compact.en-US.Samantha"])
        XCTAssertEqual(speech.spoken.first?.text, VoiceSampler.sentence)
        XCTAssertEqual(events, [VoiceSampleEvent(voice: "com.apple.voice.compact.en-US.Samantha", state: .playing)])
        speech.end()
        XCTAssertEqual(events.last, VoiceSampleEvent(voice: "com.apple.voice.compact.en-US.Samantha", state: .finished))
        XCTAssertFalse(sampler.isPlaying)
        XCTAssertTrue(clips.played.isEmpty)
        XCTAssertTrue(fetcher.fetched.isEmpty)
    }

    func testASystemVoiceThatIsNotOnThePhoneFails() {
        let sampler = makeSampler()
        sampler.play(voice: "gone", clip: nil)
        XCTAssertEqual(events, [VoiceSampleEvent(voice: "gone", state: .failed, reason: "unknown_voice")])
        XCTAssertFalse(sampler.isPlaying)
    }

    func testAPocketSampleFetchesItsClipOnceThenPlaysFromTheCache() async {
        let sampler = makeSampler()
        sampler.play(voice: PocketVoice.id, clip: marius)
        await settle()
        XCTAssertEqual(fetcher.fetched, [marius])
        XCTAssertEqual(clips.played.map(\.lastPathComponent), ["marius-dcc4ff68a437.m4a"])
        XCTAssertEqual(events, [VoiceSampleEvent(voice: PocketVoice.id, state: .playing)])
        clips.end()
        XCTAssertEqual(events.last?.state, .finished)

        sampler.play(voice: PocketVoice.id, clip: marius)
        await settle()
        XCTAssertEqual(fetcher.fetched.count, 1, "the second sample plays the cached clip")
        XCTAssertEqual(clips.played.count, 2)
        XCTAssertTrue(speech.spoken.isEmpty)
    }

    func testANewClipVersionIsFetchedAgain() async {
        let sampler = makeSampler()
        sampler.play(voice: PocketVoice.id, clip: marius)
        await settle()
        let newer = URL(string: "https://example.invalid/audio/voice-samples/marius.m4a?v=0123abcd")!
        sampler.play(voice: PocketVoice.id, clip: newer)
        await settle()
        XCTAssertEqual(fetcher.fetched, [marius, newer])
    }

    func testAFailedFetchSaysSo() async {
        fetcher.fails = true
        let sampler = makeSampler()
        sampler.play(voice: PocketVoice.id, clip: marius)
        await settle()
        XCTAssertEqual(events, [VoiceSampleEvent(voice: PocketVoice.id, state: .failed, reason: "fetch_failed")])
        XCTAssertTrue(clips.played.isEmpty)
        XCTAssertFalse(sampler.isPlaying)
    }

    func testAClipThatWillNotPlayIsDroppedFromTheCache() async {
        clips.refuse = true
        let sampler = makeSampler()
        sampler.play(voice: PocketVoice.id, clip: marius)
        await settle()
        XCTAssertEqual(events.last, VoiceSampleEvent(voice: PocketVoice.id, state: .failed, reason: "playback_failed"))
        clips.refuse = false
        sampler.play(voice: PocketVoice.id, clip: marius)
        await settle()
        XCTAssertEqual(fetcher.fetched.count, 2)
    }

    func testASecondSampleStopsTheFirst() async {
        let sampler = makeSampler()
        sampler.play(voice: "en-best", clip: nil)
        sampler.play(voice: PocketVoice.id, clip: marius)
        await settle()
        XCTAssertEqual(
            events,
            [
                VoiceSampleEvent(voice: "en-best", state: .playing),
                VoiceSampleEvent(voice: "en-best", state: .finished, reason: "replaced"),
                VoiceSampleEvent(voice: PocketVoice.id, state: .playing),
            ])
        XCTAssertEqual(speech.stops, 1)
        // The first voice finishing late is not this sample finishing.
        speech.end()
        XCTAssertEqual(events.count, 3)
        XCTAssertTrue(sampler.isPlaying)
    }

    func testAClipFetchedAfterItsSampleWasReplacedNeverPlays() async {
        let sampler = makeSampler()
        sampler.play(voice: PocketVoice.id, clip: marius)
        sampler.play(voice: "en-best", clip: nil)
        await settle()
        XCTAssertTrue(clips.played.isEmpty)
        XCTAssertEqual(events.last, VoiceSampleEvent(voice: "en-best", state: .playing))
    }

    func testTheCacheNameKeepsOnlyTheVoiceAndVersion() {
        XCTAssertEqual(VoiceSampler.cacheName(for: marius), "marius-dcc4ff68a437.m4a")
        let odd = URL(string: "https://example.invalid/audio/voice-samples/bill_boerst.m4a?v=..%2Fx")!
        XCTAssertEqual(VoiceSampler.cacheName(for: odd), "bill_boerst-x.m4a")
        XCTAssertEqual(VoiceSampler.cacheName(for: URL(string: "https://example.invalid/a/b/eve.m4a")!), "eve-0.m4a")
    }

    // MARK: The hosted clips

    /// Every built-in Pocket voice has a hosted clip, listed in the samples
    /// manifest with the file's real SHA-256 (the simulator reads the
    /// checkout, as BurrowVoiceContractTests does).
    func testEveryPocketVoiceHasAHostedClipWithItsListedHash() throws {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<6 { root.deleteLastPathComponent() }
        let dir = root.appendingPathComponent("apps/platform/priv/static/audio/voice-samples")
        let data = try Data(contentsOf: dir.appendingPathComponent("manifest.json"))
        let manifest = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(manifest["sentence"] as? String, VoiceSampler.sentence)
        let rows = try XCTUnwrap(manifest["voices"] as? [[String: Any]])
        XCTAssertEqual(rows.compactMap { $0["voice"] as? String }, PocketTTSManifest.voices.map(\.name))
        for row in rows {
            let name = try XCTUnwrap(row["voice"] as? String)
            XCTAssertEqual(row["file"] as? String, "\(name).m4a")
            let clip = try Data(contentsOf: dir.appendingPathComponent("\(name).m4a"))
            let hash = SHA256.hash(data: clip).map { String(format: "%02x", $0) }.joined()
            XCTAssertEqual(row["sha256"] as? String, hash, name)
            XCTAssertLessThan(clip.count, 40_000, "\(name) stays small")
            XCTAssertGreaterThan((row["duration_ms"] as? Int) ?? 0, 1_000, name)
        }
    }

    // MARK: The plugin

    private var pluginEvents: [(name: String, data: [String: Any])] = []
    private var samples: [[String: Any]] { pluginEvents.filter { $0.name == "sample" }.map(\.data) }

    /// A plugin with Pocket TTS supported but its model NOT downloaded:
    /// `modelFetcher` counts every model-file fetch and `engine` every load.
    private func makePlugin(
        speaker: ReplySpeakerSpy, modelFetcher: ModelFetcherSpy, engine: EngineSpy, store: inout PocketModelStore?,
        voiceStores: Box<Int>
    ) -> BurrowVoicePlugin {
        let plugin = BurrowVoicePlugin()
        plugin.speaker = speaker
        plugin.voiceCatalog = SampleVoices()
        plugin.languageCode = { "en-US" }
        plugin.session = VoiceAudioSession(backend: SampleBackend())
        plugin.callState = { SampleNoCall() }
        plugin.micPermission = { true }
        plugin.micPermissionStatus = { "granted" }
        plugin.isTestBuild = { true }
        plugin.haptic = {}
        plugin.transcriber = IdleTranscriber()
        plugin.notificationCenter = NotificationCenter()
        plugin.eventSink = { [unowned self] name, data in self.pluginEvents.append((name, data)) }
        plugin.pocketGate = { (true, nil) }
        plugin.pocketEngine = engine
        let made = PocketModelStore(root: root, fetcher: modelFetcher, engine: engine)
        store = made
        plugin.makePocketStore = { _ in made }
        let root = root!
        plugin.makePocketVoiceStore = { file in
            voiceStores.value += 1
            return PocketModelStore(root: root, files: [file], fetcher: modelFetcher, engine: PocketVoiceFileLoader())
        }
        plugin.sampler = makeSampler()
        // The plugin routes the sampler's events itself.
        plugin.load()
        return plugin
    }

    final class Box<T> {
        var value: T
        init(_ value: T) { self.value = value }
    }

    func testSamplingAPocketVoiceNeverTouchesTheModelOrTheChoice() async {
        let modelFetcher = ModelFetcherSpy()
        let engine = EngineSpy()
        let voiceStores = Box(0)
        var store: PocketModelStore?
        let plugin = makePlugin(
            speaker: ReplySpeakerSpy(), modelFetcher: modelFetcher, engine: engine, store: &store, voiceStores: voiceStores)
        let before = plugin.voiceList()
        let javert = "pocket-tts:javert"
        let result = plugin.sampleVoice(voice: javert, url: "https://example.invalid/audio/voice-samples/javert.m4a?v=a07e931c")
        XCTAssertEqual(result["sampling"] as? Bool, true)
        await settle()
        XCTAssertEqual(fetcher.fetched.map(\.path), ["/audio/voice-samples/javert.m4a"])
        XCTAssertEqual(clips.played.count, 1)
        XCTAssertEqual(samples.first?["state"] as? String, "playing")
        XCTAssertEqual(samples.first?["voice"] as? String, javert)
        // No prepare, no model or voice file fetched, nothing loaded.
        XCTAssertEqual(modelFetcher.fetches, 0)
        XCTAssertEqual(engine.loads, 0)
        XCTAssertEqual(engine.syntheses, 0)
        XCTAssertEqual(store?.state, .absent)
        XCTAssertEqual(voiceStores.value, 0, "no voice store is even built")
        XCTAssertFalse(pluginEvents.contains { $0.name == "model" })
        // The default and the list are what they were.
        XCTAssertEqual(plugin.voiceList()["default"] as? String, before["default"] as? String)
        XCTAssertEqual(before["sample"] as? Bool, true)
    }

    func testASystemSampleSpeaksInThatVoiceAndStopsAReplyFirst() {
        let speaker = ReplySpeakerSpy()
        var store: PocketModelStore?
        let plugin = makePlugin(
            speaker: speaker, modelFetcher: ModelFetcherSpy(), engine: EngineSpy(), store: &store, voiceStores: Box(0))
        XCTAssertEqual(plugin.speakReply(id: "r1", text: "a reply")["spoken"] as? Bool, true)
        // A novelty voice can be heard too: hearing it is how a person learns to avoid it.
        let albert = "com.apple.speech.synthesis.voice.Albert"
        speech.installed.insert(albert)
        XCTAssertEqual(plugin.sampleVoice(voice: albert, url: nil)["sampling"] as? Bool, true)
        XCTAssertEqual(speech.spoken.map(\.voiceID), [albert])
        XCTAssertFalse(speaker.isSpeaking, "the reply stopped for the sample")
        XCTAssertTrue(pluginEvents.contains { $0.name == "speech" && $0.data["reason"] as? String == "sample" })
    }

    func testUnknownVoicesAndForeignClipURLsAreRefused() {
        var store: PocketModelStore?
        let plugin = makePlugin(
            speaker: ReplySpeakerSpy(), modelFetcher: ModelFetcherSpy(), engine: EngineSpy(), store: &store, voiceStores: Box(0))
        XCTAssertEqual(plugin.sampleVoice(voice: "not-installed", url: nil)["reason"] as? String, "unknown_voice")
        XCTAssertEqual(plugin.sampleVoice(voice: "pocket-tts:nobody", url: nil)["reason"] as? String, "unknown_voice")
        XCTAssertEqual(
            plugin.sampleVoice(voice: "pocket-tts:marius", url: "https://example.invalid/audio/voice-samples/javert.m4a")["reason"]
                as? String, "bad_url")
        XCTAssertEqual(
            plugin.sampleVoice(voice: "pocket-tts:marius", url: "file:///audio/voice-samples/marius.m4a")["reason"] as? String,
            "bad_url")
        XCTAssertEqual(plugin.sampleVoice(voice: nil, url: nil)["reason"] as? String, "unknown_voice")
        XCTAssertTrue(speech.spoken.isEmpty)
        XCTAssertTrue(fetcher.fetched.isEmpty)
    }

    func testATurnStartingStopsTheSample() async {
        var store: PocketModelStore?
        let plugin = makePlugin(
            speaker: ReplySpeakerSpy(), modelFetcher: ModelFetcherSpy(), engine: EngineSpy(), store: &store, voiceStores: Box(0))
        _ = plugin.sampleVoice(voice: "en-best", url: nil)
        XCTAssertTrue(plugin.sampler.isPlaying)
        _ = await plugin.startTurn()
        XCTAssertFalse(plugin.sampler.isPlaying)
        XCTAssertEqual(samples.last?["state"] as? String, "finished")
        XCTAssertEqual(samples.last?["reason"] as? String, "mic_opened")
    }

    func testAReplyArrivingStopsTheSample() {
        var store: PocketModelStore?
        let plugin = makePlugin(
            speaker: ReplySpeakerSpy(), modelFetcher: ModelFetcherSpy(), engine: EngineSpy(), store: &store, voiceStores: Box(0))
        _ = plugin.sampleVoice(voice: "en-best", url: nil)
        _ = plugin.speakPart(id: "r2", seq: 0, text: "First sentence.", final: false)
        XCTAssertFalse(plugin.sampler.isPlaying)
        XCTAssertEqual(samples.last?["reason"] as? String, "reply")
    }

    func testStopSampleEndsItAndASampleIsRefusedWhileListening() async {
        var store: PocketModelStore?
        let plugin = makePlugin(
            speaker: ReplySpeakerSpy(), modelFetcher: ModelFetcherSpy(), engine: EngineSpy(), store: &store, voiceStores: Box(0))
        _ = plugin.sampleVoice(voice: "en-best", url: nil)
        plugin.sampler.stop(reason: "stopped")
        XCTAssertEqual(samples.last?["reason"] as? String, "stopped")
        _ = await plugin.startTurn()
        XCTAssertEqual(plugin.sampleVoice(voice: "en-best", url: nil)["reason"] as? String, "listening")
    }
}
