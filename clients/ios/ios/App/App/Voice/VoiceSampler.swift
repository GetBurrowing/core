import AVFoundation
import Foundation

/// One change in a voice sample, sent to the page as the `sample` event.
struct VoiceSampleEvent: Equatable {
    enum State: String {
        case playing, finished, failed
    }

    let voice: String
    let state: State
    var reason: String?

    var data: [String: Any] {
        var data: [String: Any] = ["voice": voice, "state": state.rawValue]
        if let reason { data["reason"] = reason }
        return data
    }
}

/// Speaks the sample sentence in one exact system voice.
@MainActor
protocol SampleSpeaking: AnyObject {
    /// Called once when the sentence has been spoken to the end.
    var onFinish: (() -> Void)? { get set }
    /// False when `voiceID` is not a voice on this phone.
    func speak(_ text: String, voiceID: String) -> Bool
    func stop()
}

/// Plays a downloaded clip file.
@MainActor
protocol ClipPlaying: AnyObject {
    /// Called once when the clip ends: true when it played to the end.
    var onFinish: ((Bool) -> Void)? { get set }
    func play(_ file: URL) throws
    func stop()
}

/// Fetches a clip's bytes.
protocol ClipFetching: Sendable {
    func fetch(_ url: URL) async throws -> Data
}

/// "Hear it before you pick it" (task 01a22398 stage 3): plays a few seconds
/// of one reply voice without choosing it. A system voice speaks the fixed
/// sentence in exactly that voice; a Pocket TTS voice plays its hosted clip
/// (the same sentence, made with the same pipeline on a Mac), fetched once
/// and kept in Caches. Sampling never touches the saved choice, the model or
/// its files: no Pocket model is needed to hear a Pocket voice.
///
/// One sample at a time: a new one stops the one playing. The plugin stops a
/// sample when a turn starts or a reply arrives.
@MainActor
final class VoiceSampler {
    static let sentence = "Hi, this is how I'll sound reading your replies."

    var onEvent: ((VoiceSampleEvent) -> Void)?

    private let speech: any SampleSpeaking
    private let clips: any ClipPlaying
    private let fetcher: any ClipFetching
    private let cache: URL
    /// The voice sounding (or fetching its clip), if any.
    private(set) var current: String?
    /// Bumped by every play and stop, so a late fetch or callback for a
    /// sample that was replaced is dropped.
    private var generation = 0

    init(speech: any SampleSpeaking, clips: any ClipPlaying, fetcher: any ClipFetching, cache: URL) {
        self.speech = speech
        self.clips = clips
        self.fetcher = fetcher
        self.cache = cache
    }

    /// The phone's own synthesizer, `AVAudioPlayer` and `URLSession`.
    static func system() -> VoiceSampler {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return VoiceSampler(
            speech: SystemSampleSpeaker(), clips: AVClipPlayer(), fetcher: URLSessionClipFetcher(),
            cache: caches.appendingPathComponent("voice-samples", isDirectory: true))
    }

    var isPlaying: Bool { current != nil }

    /// Plays `voice`: a system voice id when `clip` is nil, else the clip at
    /// `clip`. Stops any sample already playing.
    func play(voice: String, clip: URL?) {
        stop(reason: "replaced")
        generation += 1
        let mine = generation
        current = voice
        guard let clip else {
            speech.onFinish = { [weak self] in self?.finished(mine) }
            if speech.speak(Self.sentence, voiceID: voice) {
                onEvent?(VoiceSampleEvent(voice: voice, state: .playing))
            } else {
                fail(mine, "unknown_voice")
            }
            return
        }
        let file = cache.appendingPathComponent(Self.cacheName(for: clip))
        if FileManager.default.fileExists(atPath: file.path) {
            playClip(file, mine)
            return
        }
        let fetcher = fetcher
        Task { [weak self] in
            do {
                let data = try await fetcher.fetch(clip)
                guard let self, self.generation == mine else { return }
                try FileManager.default.createDirectory(at: self.cache, withIntermediateDirectories: true)
                try data.write(to: file, options: .atomic)
                self.playClip(file, mine)
            } catch {
                self?.fail(mine, "fetch_failed")
            }
        }
    }

    /// Stops the sample playing, if any (`finished`, with `reason`).
    func stop(reason: String = "stopped") {
        guard let voice = current else { return }
        generation += 1
        current = nil
        speech.onFinish = nil
        clips.onFinish = nil
        speech.stop()
        clips.stop()
        onEvent?(VoiceSampleEvent(voice: voice, state: .finished, reason: reason))
    }

    /// `<name>-<v>.m4a` from `/audio/voice-samples/<name>.m4a?v=<v>`: a
    /// regenerated clip (a new `v`) is fetched again.
    static func cacheName(for clip: URL) -> String {
        let stem = clip.deletingPathExtension().lastPathComponent
        let version = URLComponents(url: clip, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "v" }?.value ?? "0"
        let safe = { (s: String) in String(s.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) || $0 == "_" }) }
        return "\(safe(stem))-\(safe(version)).m4a"
    }

    private func playClip(_ file: URL, _ mine: Int) {
        guard generation == mine, let voice = current else { return }
        clips.onFinish = { [weak self] ok in
            if ok { self?.finished(mine) } else { self?.fail(mine, "playback_failed") }
        }
        do {
            try clips.play(file)
            onEvent?(VoiceSampleEvent(voice: voice, state: .playing))
        } catch {
            // A clip that will not decode is dropped, so the next tap fetches it again.
            try? FileManager.default.removeItem(at: file)
            fail(mine, "playback_failed")
        }
    }

    private func finished(_ mine: Int) {
        guard generation == mine, let voice = current else { return }
        current = nil
        onEvent?(VoiceSampleEvent(voice: voice, state: .finished))
    }

    private func fail(_ mine: Int, _ reason: String) {
        guard generation == mine, let voice = current else { return }
        current = nil
        onEvent?(VoiceSampleEvent(voice: voice, state: .failed, reason: reason))
    }
}

/// `AVSpeechSynthesizer` in one exact voice.
@MainActor
final class SystemSampleSpeaker: NSObject, SampleSpeaking, AVSpeechSynthesizerDelegate {
    var onFinish: (() -> Void)?
    private let synthesizer = AVSpeechSynthesizer()

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    func speak(_ text: String, voiceID: String) -> Bool {
        guard let voice = AVSpeechSynthesisVoice(identifier: voiceID) else { return false }
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = voice
        synthesizer.speak(utterance)
        return true
    }

    func stop() { synthesizer.stopSpeaking(at: .immediate) }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in self.onFinish?() }
    }
}

/// `AVAudioPlayer`, under whatever session the plugin has active.
@MainActor
final class AVClipPlayer: NSObject, ClipPlaying, AVAudioPlayerDelegate {
    var onFinish: ((Bool) -> Void)?
    private var player: AVAudioPlayer?

    func play(_ file: URL) throws {
        let player = try AVAudioPlayer(contentsOf: file)
        player.delegate = self
        self.player = player
        guard player.play() else { throw ClipPlaybackError.refused }
    }

    func stop() {
        player?.stop()
        player = nil
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in self.onFinish?(flag) }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        Task { @MainActor in self.onFinish?(false) }
    }
}

enum ClipPlaybackError: Error {
    case refused
    case http(Int)
}

/// A plain GET; a clip is a few tens of KB.
struct URLSessionClipFetcher: ClipFetching {
    func fetch(_ url: URL) async throws -> Data {
        let (data, response) = try await URLSession.shared.data(from: url)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status), !data.isEmpty else { throw ClipPlaybackError.http(status) }
        return data
    }
}
