#!/usr/bin/env swift

import AVFoundation
import Foundation

struct Turn {
    let voice: String
    let text: String
    let start: TimeInterval
}

let projectRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
let outputURL = projectRoot.appendingPathComponent("Tests/EarsTests/Fixtures/diarization-two-speakers.wav")
let temporaryRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
try FileManager.default.createDirectory(at: temporaryRoot, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: temporaryRoot) }

func command(_ executable: String, _ arguments: [String]) throws -> String {
    let process = Process()
    let pipe = Pipe()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    process.standardOutput = pipe
    process.standardError = pipe
    try process.run()
    process.waitUntilExit()
    let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    guard process.terminationStatus == 0 else {
        throw NSError(domain: "DiarizationFixture", code: Int(process.terminationStatus), userInfo: [NSLocalizedDescriptionKey: output])
    }
    return output
}

let voiceLines = try command("/usr/bin/say", ["-v", "?"])
    .split(separator: "\n")
    .map(String.init)
let englishVoices = voiceLines.compactMap { line -> String? in
    let fields = line.split(whereSeparator: \.isWhitespace)
    guard fields.count >= 2, fields[1].hasPrefix("en_") else { return nil }
    return String(fields[0])
}
let preferredVoices = ["Samantha", "Daniel", "Karen", "Alex", "Ava", "Tom"]
let selectedVoices = preferredVoices.filter(englishVoices.contains)
    + englishVoices.filter { !preferredVoices.contains($0) }
guard selectedVoices.count >= 2 else {
    throw NSError(domain: "DiarizationFixture", code: 1, userInfo: [NSLocalizedDescriptionKey: "Two English macOS system voices are required."])
}

let turns = [
    Turn(voice: selectedVoices[0], text: "Good morning. I will lead the project update today.", start: 0),
    Turn(voice: selectedVoices[1], text: "Thanks. I have the customer feedback and delivery dates ready.", start: 4.5),
    Turn(voice: selectedVoices[0], text: "Great.", start: 9.0),
    Turn(voice: selectedVoices[1], text: "One concern is the testing schedule, which may need another day.", start: 9.2),
    Turn(voice: selectedVoices[0], text: "Let us review the open issues and agree on owners before we finish.", start: 14.0),
    Turn(voice: selectedVoices[1], text: "I can own the customer follow-up and send a written summary.", start: 19.0),
]

let sampleRate = 16_000.0
var rendered: [(samples: [Float], start: TimeInterval)] = []

for (index, turn) in turns.enumerated() {
    let sourceURL = temporaryRoot.appendingPathComponent("turn-\(index).aiff")
    let convertedURL = temporaryRoot.appendingPathComponent("turn-\(index).wav")
    _ = try command("/usr/bin/say", ["-v", turn.voice, "-r", "175", "-o", sourceURL.path, turn.text])
    _ = try command("/usr/bin/afconvert", ["-f", "WAVE", "-d", "LEF32@16000", "-c", "1", sourceURL.path, convertedURL.path])
    let file = try AVAudioFile(forReading: convertedURL)
    let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
    try file.read(into: buffer)
    let samples = Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
    guard !samples.isEmpty else {
        throw NSError(domain: "DiarizationFixture", code: 2, userInfo: [NSLocalizedDescriptionKey: "System voice \(turn.voice) rendered no audio."])
    }
    rendered.append((samples, turn.start))
}

let frameCount = rendered.map { Int($0.start * sampleRate) + $0.samples.count }.max() ?? 0
var mix = Array(repeating: Float.zero, count: frameCount)
for clip in rendered {
    let startFrame = Int(clip.start * sampleRate)
    for (offset, sample) in clip.samples.enumerated() {
        mix[startFrame + offset] += sample * 0.7
    }
}
let peak = mix.map { abs($0) }.max() ?? 1
if peak > 0.98 { mix = mix.map { $0 * (0.98 / peak) } }

try FileManager.default.createDirectory(at: outputURL.deletingLastPathComponent(), withIntermediateDirectories: true)
var wav = Data()
func appendASCII(_ value: String) { wav.append(contentsOf: value.utf8) }
func appendUInt16(_ value: UInt16) {
    var littleEndian = value.littleEndian
    withUnsafeBytes(of: &littleEndian) { wav.append(contentsOf: $0) }
}
func appendUInt32(_ value: UInt32) {
    var littleEndian = value.littleEndian
    withUnsafeBytes(of: &littleEndian) { wav.append(contentsOf: $0) }
}
let audioByteCount = UInt32(mix.count * MemoryLayout<Float>.size)
appendASCII("RIFF")
appendUInt32(36 + audioByteCount)
appendASCII("WAVE")
appendASCII("fmt ")
appendUInt32(16)
appendUInt16(3) // IEEE Float PCM
appendUInt16(1)
appendUInt32(UInt32(sampleRate))
appendUInt32(UInt32(sampleRate) * 4)
appendUInt16(4)
appendUInt16(32)
appendASCII("data")
appendUInt32(audioByteCount)
mix.withUnsafeBytes { wav.append(contentsOf: $0) }
try wav.write(to: outputURL, options: .atomic)
print("Wrote \(outputURL.path) with voices \(selectedVoices[0]) and \(selectedVoices[1]).")
