import AVFoundation
import CursusCore
import Foundation
import Speech

@MainActor enum LocalFileRetry {
    // Only the exact PCM format emitted by NativeAudio.wav. Decode the bytes
    // read through SafeFolder, never reopen an outbox path by name.
    static func batch(_ wav: Data) throws -> AudioBatch {
        let bytes = wav.count - 44
        guard bytes > 0, bytes.isMultiple(of: 2), wav.count <= Policy.audioLimit,
              wav.prefix(44) == NativeAudio.wavHeader(byteCount: bytes),
              let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000,
                                         channels: 1, interleaved: true) else { throw AudioFailure.format }
        let budget = AudioBudget()
        let lease = try budget.reserve(bytes)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(bytes / 2)),
              let samples = buffer.int16ChannelData?[0] else { throw AudioFailure.limit }
        buffer.frameLength = buffer.frameCapacity
        _ = wav.withUnsafeBytes { memcpy(samples, $0.baseAddress!.advanced(by: 44), bytes) }
        return AudioBatch(input: AnalyzerInput(buffer: buffer), lease: lease, budget: budget)
    }

    static func transcribe(_ wav: Data) async -> (text: String, language: String)? {
        guard SFSpeechRecognizer.authorizationStatus() == .authorized, SpeechTranscriber.isAvailable,
              let locale = await SpeechLanguageStore.locale(), !Task.isCancelled else { return nil }
        let module = SpeechTranscriber(locale: locale, preset: .transcription)
        guard await AssetInventory.status(forModules: [module]) == .installed,
              let source = try? batch(wav), !Task.isCancelled else { return nil }
        let recognizer = AppleRecognizer(module)
        let (stream, reply) = AsyncStream<String>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let work = Task {
            defer { reply.finish() }
            do {
                try await recognizer.prepare()
                try Task.checkCancellation()
                let result = try await recognizer.transcribe(source)
                reply.yield(result)
            } catch { return }
        }
        let timeout = Task {
            try? await Task.sleep(for: .seconds(15 + source.frames / 80_000))
            reply.finish()
        }
        defer {
            work.cancel()
            timeout.cancel()
            Task { await recognizer.cancel() }
        }
        for await text in stream where !Task.isCancelled { return (text, locale.identifier) }
        return nil
    }
}
