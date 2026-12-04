// Development tool, not installed: writes a recording file exactly as the recorder would,
// from a microphone signal and a system audio signal given as audio files. The verification
// scripts use it to test transcription with known content on both sides of a call.
//
//   swift run meetrec-pack <microphone audio> <system audio> <output.m4a>
import AVFoundation
import MeetrecKit

let arguments = CommandLine.arguments
guard arguments.count == 4 else {
    FileHandle.standardError.write(Data("usage: meetrec-pack <microphone audio> <system audio> <output.m4a>\n".utf8))
    exit(64)
}

func load(_ path: String) throws -> (file: AVAudioFile, buffer: AVAudioPCMBuffer) {
    let file = try AVAudioFile(forReading: URL(fileURLWithPath: path), commonFormat: .pcmFormatFloat32, interleaved: false)
    guard file.processingFormat.sampleRate == AudioFormats.outputSampleRate else {
        throw MeetrecError.unreadableAudio(path, reason: "must be \(Int(AudioFormats.outputSampleRate)) Hz")
    }
    return (file, AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4096)!)
}

do {
    let microphone = try load(arguments[1]), system = try load(arguments[2])
    let sink = try AssetWriterSink(url: URL(fileURLWithPath: arguments[3]))
    let frames = AVAudioPCMBuffer(pcmFormat: AudioFormats.capture(sampleRate: AudioFormats.outputSampleRate), frameCapacity: 4096)!
    while true {
        // Past its end a file reads as silence, so the longer one decides the length.
        if microphone.file.framePosition < microphone.file.length { try microphone.file.read(into: microphone.buffer) } else { microphone.buffer.frameLength = 0 }
        if system.file.framePosition < system.file.length { try system.file.read(into: system.buffer) } else { system.buffer.frameLength = 0 }
        let count = Int(max(microphone.buffer.frameLength, system.buffer.frameLength))
        guard count > 0 else { break }
        let output = frames.floatChannelData![0]
        output.update(repeating: 0, count: count * CaptureFrame.channels)
        for (source, channel) in [(system.buffer, CaptureFrame.system), (microphone.buffer, CaptureFrame.microphone)] {
            let channels = Int(source.format.channelCount), length = Int(source.frameLength)
            guard length > 0 else { continue }
            // Interleave, because that is how the capture device delivers audio.
            var interleaved = [Float](repeating: 0, count: length * channels)
            for index in 0..<length { for c in 0..<channels { interleaved[index * channels + c] = source.floatChannelData![c][index] } }
            Mixer.accumulate(interleaved, channels: channels, frames: length, intoFrames: output, sourceChannel: channel)
        }
        Mixer.softClip(output, count: count * CaptureFrame.channels)
        frames.frameLength = AVAudioFrameCount(count)
        try sink.append(frames)
    }
    try await sink.finish()
} catch {
    FileHandle.standardError.write(Data("meetrec-pack: \(error)\n".utf8))
    exit(1)
}
