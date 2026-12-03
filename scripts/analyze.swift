// Verification tool: decodes a recording and reports measurable facts about it.
// Build: swiftc -O scripts/analyze.swift -o .build/analyze
// Usage: analyze <file> [--tone <Hz>]... [--window <ms>] [--min-level <dBFS>] [--onsets]
import AVFoundation
import Foundation

var arguments = Array(CommandLine.arguments.dropFirst())
guard let path = arguments.first else { print("usage: analyze <file> [--tone Hz]... [--window ms]"); exit(2) }
arguments.removeFirst()
var tones: [Double] = []
var windowMilliseconds = 100.0
// Absolute tone amplitude that counts as "present". Default: half of the usual level.
var minimumLevel: Double?
let onsets = arguments.contains("--onsets")
arguments.removeAll { $0 == "--onsets" }
while arguments.count >= 2 {
    if arguments[0] == "--tone" { tones.append(Double(arguments[1])!) }
    if arguments[0] == "--window" { windowMilliseconds = Double(arguments[1])! }
    if arguments[0] == "--min-level" { minimumLevel = pow(10, Double(arguments[1])! / 20) }
    arguments.removeFirst(2)
}

let url = URL(fileURLWithPath: path)
let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
let rate = file.processingFormat.sampleRate
let channels = Int(file.processingFormat.channelCount)
let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
try file.read(into: buffer)
let frames = Int(buffer.frameLength)
let left = UnsafeBufferPointer(start: buffer.floatChannelData![0], count: frames)
let right = UnsafeBufferPointer(start: buffer.floatChannelData![channels > 1 ? 1 : 0], count: frames)

func decibels(_ value: Double) -> String { value > 0 ? String(format: "%.1f", 20 * log10(value)) : "-inf" }
func fourCC(_ code: UInt32) -> String { String(decoding: withUnsafeBytes(of: code.bigEndian, Array.init), as: UTF8.self) }

let description = file.fileFormat.streamDescription.pointee
let attributes = try FileManager.default.attributesOfItem(atPath: path)
print("file: \(path)")
print("size_bytes: \(attributes[.size]!)")
print("codec: \(fourCC(description.mFormatID)) channels: \(description.mChannelsPerFrame) sample_rate: \(description.mSampleRate)")
print(String(format: "duration_s: %.3f (frames %d)", Double(frames) / rate, frames))

var peak: Float = 0, clipped = 0, sumSquares = 0.0, channelDifference: Float = 0
for index in 0..<frames {
    let l = left[index], r = right[index]
    peak = max(peak, abs(l), abs(r))
    if abs(l) >= 0.999 || abs(r) >= 0.999 { clipped += 1 }
    sumSquares += Double(l * l)
    channelDifference = max(channelDifference, abs(l - r))
}
print("peak_dbfs: \(decibels(Double(peak))) rms_dbfs: \(decibels((sumSquares / Double(max(frames, 1))).squareRoot())) clipped_samples: \(clipped) max_lr_difference: \(channelDifference)")

// Per-window levels on the left channel.
let window = Int(rate * windowMilliseconds / 1000)
let windowCount = frames / window
func goertzel(_ start: Int, _ frequency: Double) -> Double {
    let coefficient = 2 * cos(2 * .pi * frequency / rate)
    var s1 = 0.0, s2 = 0.0
    for index in start..<(start + window) {
        let s0 = Double(left[index]) + coefficient * s1 - s2
        s2 = s1; s1 = s0
    }
    let power = s1 * s1 + s2 * s2 - coefficient * s1 * s2
    return 2 * power.squareRoot() / Double(window)  // amplitude of the sinusoid
}
var rms = [Double](repeating: 0, count: windowCount)
var windowPeak = [Float](repeating: 0, count: windowCount)
for w in 0..<windowCount {
    var sum = 0.0
    for index in (w * window)..<((w + 1) * window) {
        sum += Double(left[index] * left[index])
        windowPeak[w] = max(windowPeak[w], abs(left[index]), abs(right[index]))
    }
    rms[w] = (sum / Double(window)).squareRoot()
}

func runs(_ flags: [Bool]) -> (count: Int, longest: Int) {
    var count = 0, longest = 0, current = 0
    for flag in flags {
        if flag { current += 1; longest = max(longest, current) } else { if current > 0 { count += 1 }; current = 0 }
    }
    if current > 0 { count += 1 }
    return (count, longest)
}
let digitalSilence = runs(windowPeak.map { $0 < 1e-5 })
print(String(format: "digital_silence: windows %d/%d runs %d longest_s %.2f", windowPeak.filter { $0 < 1e-5 }.count, windowCount, digitalSilence.count, Double(digitalSilence.longest) * windowMilliseconds / 1000))
if let firstSilent = windowPeak.firstIndex(where: { $0 < 1e-5 }) {
    print(String(format: "first_digital_silence_at_s: %.2f", Double(firstSilent) * windowMilliseconds / 1000))
}
let sortedRMS = rms.sorted()
if windowCount > 0 {
    print("window_rms_dbfs: min \(decibels(sortedRMS.first!)) median \(decibels(sortedRMS[windowCount / 2])) max \(decibels(sortedRMS.last!))")
}

for tone in tones {
    let amplitude = (0..<windowCount).map { goertzel($0 * window, tone) }
    let reference = amplitude.sorted()[Int(Double(windowCount) * 0.9)]
    let threshold = minimumLevel ?? reference * 0.5
    let present = amplitude.map { $0 > threshold }
    guard let first = present.firstIndex(of: true), let last = present.lastIndex(of: true) else { print("tone \(tone): absent"); continue }
    if onsets {
        // Start time of every separate burst of the tone, for timeline drift measurements.
        // Bursts of at least 0.5 s: "start(length)".
        var starts: [String] = []
        var w = first
        while w <= last {
            guard present[w] else { w += 1; continue }
            var end = w
            while end <= last, present[end] { end += 1 }
            if Double(end - w) * windowMilliseconds >= 500 {
                starts.append(String(format: "%.2f(%.2f)", Double(w) * windowMilliseconds / 1000, Double(end - w) * windowMilliseconds / 1000))
            }
            w = end
        }
        print("tone \(Int(tone)) Hz bursts_s: \(starts.joined(separator: " "))")
    }
    let inside = Array(present[first...last])
    let gaps = runs(inside.map { !$0 })
    // Purity: share of the window's energy that is the tone itself (drops when audio glitches).
    var worstResidual = -200.0, residuals: [Double] = []
    for w in first...last where present[w] {
        let toneRMS = amplitude[w] / 2.0.squareRoot()
        let residual = max(rms[w] * rms[w] - toneRMS * toneRMS, 1e-20).squareRoot()
        let relative = 20 * log10(residual / toneRMS)
        residuals.append(relative)
        worstResidual = max(worstResidual, relative)
    }
    residuals.sort()
    let levels = amplitude[first...last].filter { $0 > reference * 0.5 }
    print(String(format: "tone %.0f Hz: level_dbfs %@ (min %@ max %@) from_s %.2f to_s %.2f active_s %.2f gaps %d longest_gap_s %.2f residual_db median %.1f worst %.1f",
                 tone, decibels(reference), decibels(levels.min()!), decibels(levels.max()!),
                 Double(first) * windowMilliseconds / 1000, Double(last + 1) * windowMilliseconds / 1000,
                 Double(present.filter { $0 }.count) * windowMilliseconds / 1000, gaps.count, Double(gaps.longest) * windowMilliseconds / 1000,
                 residuals[residuals.count / 2], worstResidual))
}
