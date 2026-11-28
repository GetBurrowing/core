#!/usr/bin/env bash
# Regenerates the hosted reply-voice samples (task 01a22398 stage 3): one
# short clip per built-in voice in PocketTTSManifest.voices, the same fixed
# sentence for all, synthesized on a Mac with the app's vendored pipeline
# (clients/ios/ios/App/App/Voice/PocketTTS, fp16, GPU, seed 0) and the same
# levelling and shaping the app plays (PocketLoudness.level,
# PocketSpeaker.shaped). Encoded AAC mono 32 kbps.
#
# Writes apps/platform/priv/static/audio/voice-samples/<voice>.m4a and
# manifest.json ({voice, file, sha256, duration_ms, pcm_sha256} per row).
# The synthesis is deterministic, so a re-run reproduces each clip's PCM
# (`pcm_sha256`, of the 16-bit WAV before encoding); the m4a bytes differ
# run to run only by the container's timestamps. The page plays
# these to let a person hear a voice before picking it, with no model download.
#
# Needs macOS 27 (Core AI) and Xcode. The model (about 540 MB) is fetched
# from the revisions pinned in PocketTTSSupport.swift into CACHE_DIR, which
# is reused across runs.
#
#   CACHE_DIR=<dir> WORK_ROOT=<dir> clients/ios/scripts/make_voice_samples.sh
set -euo pipefail

repo=$(cd "$(dirname "$0")/../../.." && pwd)
voice_dir="$repo/clients/ios/ios/App/App/Voice"
out="$repo/apps/platform/priv/static/audio/voice-samples"
work_root=${WORK_ROOT:-${TMPDIR:-/tmp}}
cache=${CACHE_DIR:?set CACHE_DIR to a directory for the model cache}
sentence=${SENTENCE:-"Hi, this is how I'll sound reading your replies."}

work=$(mktemp -d "$work_root/voice-samples.XXXXXX")
pkg="$work/pkg"
mkdir -p "$pkg/Sources/samples" "$work/wav" "$out" "$cache"

# The app's own sources, unchanged: the vendored pipeline and the files that
# hold the manifest, the levelling and the shaping.
cp "$voice_dir"/PocketTTS/*.swift "$pkg/Sources/samples/"
for f in PocketTTSSupport.swift PocketSpeaker.swift PocketModelStore.swift ReplySpeaker.swift ReplyVoices.swift VoiceTrace.swift; do
  cp "$voice_dir/$f" "$pkg/Sources/samples/"
done

cat > "$pkg/Package.swift" <<'SWIFT'
// swift-tools-version: 6.0
import PackageDescription
let package = Package(
    name: "samples",
    platforms: [.macOS("27.0")],
    targets: [
        .executableTarget(
            name: "samples", path: "Sources/samples",
            swiftSettings: [.swiftLanguageMode(.v5)],
            linkerSettings: [.linkedFramework("CoreAI")])
    ]
)
SWIFT

cat > "$pkg/Sources/samples/main.swift" <<'SWIFT'
import Foundation

// args: <wav dir> <cache dir> <sentence>
let wavDir = URL(fileURLWithPath: CommandLine.arguments[1])
let cache = URL(fileURLWithPath: CommandLine.arguments[2])
let sentence = CommandLine.arguments[3]
let names = PocketTTSManifest.voices.map(\.name)
let tts = try await TTSPipeline.fromHub(
    dtype: PocketTTSManifest.dtype, voices: Set(names), unit: .gpu, cacheDirectory: cache)
for name in names {
    let voice = try tts.voice(name)
    let result = try await tts.synthesize(text: sentence, voice: voice, seed: 0, applyGain: true)
    let levelled = PocketLoudness.level(result.samples, voice: name, vendoredGain: VoiceGain.sweepMedianRMS[name] != nil)
    let samples = PocketSpeaker.shaped(levelled, sampleRate: Model.sampleRate)
    try WAV.writePCM16(samples, sampleRate: Model.sampleRate, to: wavDir.appendingPathComponent("\(name).wav"))
    print("voice=\(name) samples=\(samples.count) rate=\(Model.sampleRate)")
}
// The voices in manifest order, for the encoder loop.
try names.joined(separator: "\n").write(to: wavDir.appendingPathComponent("names.txt"), atomically: true, encoding: .utf8)
SWIFT

(cd "$pkg" && swift build -c release --quiet)
"$pkg/.build/release/samples" "$work/wav" "$cache" "$sentence"

rows=()
for name in $(cat "$work/wav/names.txt"); do
  file="$name.m4a"
  rm -f "$out/$file"
  afconvert -f m4af -d aac -b 32000 -c 1 "$work/wav/$name.wav" "$out/$file"
  sha=$(shasum -a 256 "$out/$file" | cut -d' ' -f1)
  pcm=$(shasum -a 256 "$work/wav/$name.wav" | cut -d' ' -f1)
  secs=$(afinfo "$out/$file" | awk '/estimated duration/ {print $3}')
  ms=$(awk -v s="$secs" 'BEGIN { printf "%d", s * 1000 + 0.5 }')
  rows+=("    {\"voice\": \"$name\", \"file\": \"$file\", \"sha256\": \"$sha\", \"duration_ms\": $ms, \"pcm_sha256\": \"$pcm\"}")
done

{
  echo "{"
  echo "  \"sentence\": \"$sentence\","
  echo "  \"voices\": ["
  last=$((${#rows[@]} - 1))
  for i in "${!rows[@]}"; do
    if [ "$i" -lt "$last" ]; then echo "${rows[$i]},"; else echo "${rows[$i]}"; fi
  done
  echo "  ]"
  echo "}"
} > "$out/manifest.json"

echo "wrote ${#rows[@]} clips and manifest.json to $out (work dir $work)"
