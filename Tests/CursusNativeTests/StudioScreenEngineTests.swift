import Foundation
import CoreMedia
import Testing
@testable import CursusVox

@Suite @MainActor struct StudioScreenEngineTests {
    @Test func truncatedSilentMovieCannotClearWallClockCoverage() {
        #expect(!StudioMediaCoverage.covers(elapsed: 4.75, start: 0, duration: 0.785))
        #expect(StudioMediaCoverage.covers(elapsed: 4.85, start: 0, duration: 4.70))
        #expect(!StudioMediaCoverage.covers(elapsed: 5, start: 3, duration: 2))
        #expect(!StudioMediaCoverage.covers(elapsed: .nan, start: 0, duration: 5))
        #expect(!StudioMediaCoverage.covers(elapsed: 5, start: 0, duration: .infinity))
    }

    @Test func delayedStartupAcknowledgementMustNotShortenTheMeasuredMovie() throws {
        let firstFrame = CMTime(value: 100, timescale: 1)
        let delayedAcknowledgement = CMTime(value: 101, timescale: 1)
        var frames = StudioFrameEvidence()
        frames.noteHost(firstFrame, observed: delayedAcknowledgement, changed: true)
        var gate = StudioStopDecision()
        gate.request(starting: false, at: CMTime(value: 105, timescale: 1))
        let measured = try #require(gate.interval(submitted: CMTime(value: 99, timescale: 1), frames: frames))
        #expect(measured == 5)
        #expect(StudioMediaCoverage.covers(elapsed: measured, start: 0, duration: 5))
    }

    @Test func unknownStaleFutureAndIncompatibleOriginsFailClosed() {
        let submitted = CMTime(value: 99, timescale: 1)
        let observed = CMTime(value: 105, timescale: 1)
        let wrongEpoch = CMTime(value: 100, timescale: 1, flags: .valid, epoch: 1)
        var gate = StudioStopDecision()
        gate.request(starting: false, at: observed)
        for origin in [CMTime.invalid, .indefinite, wrongEpoch, .zero, CMTime(value: 98, timescale: 1),
                       observed, CMTime(value: 110, timescale: 1)] {
            var frames = StudioFrameEvidence()
            frames.noteHost(origin, observed: observed, changed: true)
            #expect(gate.interval(submitted: submitted, frames: frames) == nil)
        }
        var future = StudioFrameEvidence()
        future.noteHost(CMTime(value: 102, timescale: 1), observed: CMTime(value: 101, timescale: 1), changed: true)
        future.noteHost(CMTime(value: 103, timescale: 1), observed: observed, changed: true)
        #expect(gate.interval(submitted: submitted, frames: future) == nil)
        #expect(gate.interval(submitted: nil, frames: future) == nil)
    }

    @Test func decodedFallbackIsNotEvidenceForALaterBackingSample() {
        let late = CMTime(value: 24, timescale: 1)
        #expect(StudioMediaCoverage.matchesDecoded(CMTime(value: 14400, timescale: 600), requested: late))
        #expect(!StudioMediaCoverage.matchesDecoded(.zero, requested: late))
        #expect(!StudioMediaCoverage.matchesDecoded(.invalid, requested: late))
        #expect(!StudioMediaCoverage.matchesDecoded(CMTime(value: 23, timescale: 1), requested: late))
        #expect(StudioMediaCoverage.matchesDecoded(.zero, requested: .zero)) // genuine held frame
    }

    @Test func footagePastStopIsNotCoverage() {
        #expect(!StudioMediaCoverage.covers(elapsed: 5, start: 0, duration: 25))
        #expect(!StudioMediaCoverage.covers(elapsed: 5, start: 0.2, duration: 5.4))
        #expect(!StudioMediaCoverage.covers(elapsed: 1_800, start: 0, duration: 1_801))
        #expect(StudioMediaCoverage.covers(elapsed: 5, start: 0, duration: 5.05))
        #expect(StudioMediaCoverage.covers(elapsed: 5, start: 0, duration: 5.10))
        #expect(!StudioMediaCoverage.covers(elapsed: 5, start: 0, duration: 5.11))
        #expect(!StudioMediaCoverage.covers(elapsed: 5, start: -0.4, duration: 5.4))
    }

    @Test func completeTwentyFiveSecondMovieMustNotPublishForFiveSecondStop() async throws {
        // Generated with ffmpeg lavfi color=magenta, 32x24, 25 H.264 frames at 1 fps, no audio.
        let fixture = try #require(Data(base64Encoded: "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"))
        let folder = try directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let destination = folder.appendingPathComponent("result.mp4")
        let staging = try StudioStaging(destination: destination, id: UUID())
        let url = try #require(staging.movieURL)
        try fixture.write(to: url)
        let (ref, _) = try staging.verificationInput()
        var frames = StudioFrameEvidence()
        let began = CMTime(value: 100, timescale: 1)
        frames.noteHost(began, observed: began, changed: true)
        frames.note(pts: 105, changed: false)
        var decision = StudioStopDecision(), driver = StudioStopDriver()
        driver.streamStarted = true
        decision.request(starting: false, at: CMTime(value: 105, timescale: 1))
        let firstAttempt = driver.next(stopped: false)
        let first = try #require(firstAttempt)
        let failed = driver.complete(first, success: false)
        #expect(failed == .unconfirmed)
        decision.request(starting: false, at: CMTime(value: 125, timescale: 1))
        let secondAttempt = driver.next(stopped: false)
        let retry = try #require(secondAttempt)
        let confirmed = driver.complete(retry, success: true)
        #expect(confirmed == .confirmed)
        let elapsed = try #require(decision.interval(submitted: began, frames: frames))
        #expect(elapsed == 5)
        let overrun = try await StudioScreenEngine.assess(ref, elapsed: elapsed, frames: frames)
        #expect(overrun.phase == .pastStop)
        #expect(overrun.seconds == 25)
        #expect(staging.recoveryDirectory != nil)
        #expect(!FileManager.default.fileExists(atPath: destination.path))
        frames.note(pts: 125, changed: false)
        #expect(try await StudioScreenEngine.assess(ref, elapsed: 25, frames: frames).phase == .verified)
        // Keep all sample timing and byte counts, but replace the final P picture
        // with a legal filler NAL carrying no picture. No real recording is used.
        var missingPicture = fixture
        let last = Data([0, 0, 0, 6, 0x41, 0x9b, 0, 0x15, 0xf2, 0xc0])
        let range = try #require(missingPicture.range(of: last, options: .backwards))
        missingPicture.replaceSubrange(range, with: [0, 0, 0, 6, 0x0c, 0xff, 0xff, 0xff, 0xff, 0x80])
        let filler = folder.appendingPathComponent("no-last-picture.mp4")
        try missingPicture.write(to: filler)
        let damaged = try? await StudioScreenEngine.assess(filler, elapsed: 25, frames: frames)
        #expect(damaged?.phase != .verified)

    }

    // Synthetic 32×24 testsrc2, 3 H.264 frames at 4 fps; only the movie/edit
    // timeline was extended to 5s. No recorded screen content is embedded.
    @Test func unbackedPresentationTailIsRefusedEvenForIdleButGenuineFiveSecondStillIsAllowed() async throws {
        let bytes = try #require(Data(base64Encoded: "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"))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let u = folder.appendingPathComponent("generator-only.mp4"); try bytes.write(to: u)
        var f = StudioFrameEvidence()
        for t in stride(from: 0.0, through: 4.75, by: 0.25) { f.note(pts: t, changed: true) }
        // A late edit-list boundary fails the upper bound; at 5s the missing samples must still fail.
        #expect(try await StudioScreenEngine.assess(u, elapsed: 4.75, frames: f).phase != .verified)
        #expect(try await StudioScreenEngine.assess(u, elapsed: 5, frames: f).phase == .missingSamples)
        var held = StudioFrameEvidence(); held.note(pts: 0, changed: true)
        held.note(pts: 0.5, changed: true); held.note(pts: 4.75, changed: false)
        #expect(try await StudioScreenEngine.assess(u, elapsed: 4.75, frames: held).phase != .verified)
        #expect(try await StudioScreenEngine.assess(u, elapsed: 5, frames: held).phase == .missingSamples)
        // lavfi solid magenta, H.264 32x24 at 1/5 fps; its single real sample has 5s encoded dwell.
        let still = folder.appendingPathComponent("genuine-hold.mp4")
        try #require(Data(base64Encoded: "AAAAIGZ0eXBpc29tAAACAGlzb21pc28yYXZjMW1wNDEAAAAIZnJlZQAAACFtZGF0AAAAFWWIhDoRigACCXHAAEJSOAAIY0nXXgAAAw9tb292AAAAbG12aGQAAAAAAAAAAAAAAAAAAAPoAAATiAABAAABAAAAAAAAAAAAAAAAAQAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAACAAACOXRyYWsAAABcdGtoZAAAAAMAAAAAAAAAAAAAAAEAAAAAAAATiAAAAAAAAAAAAAAAAAAAAAAAAQAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAEAAAAAAIAAAABgAAAAAACRlZHRzAAAAHGVsc3QAAAAAAAAAAQAAE4gAAAAAAAEAAAAAAbFtZGlhAAAAIG1kaGQAAAAAAAAAAAAAAAAAAEAAAAFAAFXEAAAAAAAtaGRscgAAAAAAAAAAdmlkZQAAAAAAAAAAAAAAAFZpZGVvSGFuZGxlcgAAAAFcbWluZgAAABR2bWhkAAAAAQAAAAAAAAAAAAAAJGRpbmYAAAAcZHJlZgAAAAAAAAABAAAADHVybCAAAAABAAABHHN0YmwAAAC4c3RzZAAAAAAAAAABAAAAqGF2YzEAAAAAAAAAAQAAAAAAAAAAAAAAAAAAAAAAIAAYAEgAAABIAAAAAAAAAAEVTGF2YzYzLjI0LjEwMCBsaWJ4MjY0AAAAAAAAAAAAAAAY//8AAAAuYXZjQwFCwAr/4QAXZ0LACtol+XARAAADAAUAAAMAAg8SJqABAARozg/IAAAAEHBhc3AAAAABAAAAAQAAABRidHJ0AAAAAAAAACgAAAAAAAAAGHN0dHMAAAAAAAAAAQAAAAEAAUAAAAAAHHN0c2MAAAAAAAAAAQAAAAEAAAABAAAAAQAAABRzdHN6AAAAAAAAABkAAAABAAAAFHN0Y28AAAAAAAAAAQAAADAAAABidWR0YQAAAFptZXRhAAAAAAAAACFoZGxyAAAAAAAAAABtZGlyYXBwbAAAAAAAAAAAAAAAAC1pbHN0AAAAJal0b28AAAAdZGF0YQAAAAEAAAAATGF2ZjYzLjE2LjEwMA==")).write(to: still)
        var stillFrames = StudioFrameEvidence(); stillFrames.note(pts: 0, changed: true)
        stillFrames.note(pts: 5, changed: false)
        #expect(try await StudioScreenEngine.assess(still, elapsed: 4.95, frames: stillFrames).phase == .verified)
        #expect(try await StudioScreenEngine.assess(still, elapsed: 4.95, frames: f).phase == .missingSamples)
    }

    @Test func idleFramesCorroborateAHoldWithoutReportingChanges() {
        var f = StudioFrameEvidence(); f.note(pts: 1, changed: false)
        #expect(f.firstPTS == nil)
        f.note(pts: 2, changed: true); f.note(pts: 6, changed: false)
        #expect(f.changes == 1 && f.idle == 1 && f.lastSignal == 4 && f.lastChange == 0)
        f.note(pts: 6.5, changed: true)
        #expect(f.changes == 2 && f.lastChange == 4.5)
    }

    @Test func cancelledStartIsNeverPromotedToSaveEvenIfAllDelegatesSucceed() {
        var gate = StudioStopDecision()
        gate.request(starting: true)
        gate.request(starting: false)
        gate.finished = true; gate.stopped = true
        #expect(gate.intent == .cancel)
        var frames = StudioFrameEvidence()
        let began = CMTime(value: 1, timescale: 1)
        frames.noteHost(began, observed: began, changed: true)
        #expect(gate.interval(submitted: began, frames: frames) == nil)
        #expect(!gate.canPublish)
    }

    @Test func writerFinishIsNotProofOfStopAndALateErrorRevokesPublication() {
        var gate = StudioStopDecision()
        gate.request(starting: false); gate.finished = true
        #expect(!gate.canPublish)
        #expect(gate.deadline == .stillCapturing)
        gate.stopped = true
        #expect(gate.canPublish)
        #expect(gate.deadline == .leavePartial)
        gate.writerFailed = true
        #expect(!gate.canPublish)
        gate.writerFailed = false; gate.issue = "interrupted"
        #expect(!gate.canPublish)
    }

    @Test func writerBeforeStreamAcknowledgementCanStopAndCancelWithoutSaving() throws {
        var driver = StudioStopDriver(), gate = StudioStopDecision()
        driver.writerStarted = true // SCRecordingOutput delivered positive activity first
        gate.request(starting: true)
        let stopCandidate = driver.next(stopped: gate.stopped)
        let stop = try #require(stopCandidate)
        #expect(stop.afterActivity) // production issues SCStream.stopCapture for this attempt
        let observed35 = driver.complete(stop, success: true)
        #expect(observed35 == .confirmed)
        gate.stopped = true; gate.finished = true
        #expect(!gate.canPublish && gate.intent == .cancel)
        driver.streamStarted = true // late successful acknowledgement must not start a new run
        let observed39 = driver.next(stopped: gate.stopped)
        #expect(observed39 == nil)
    }

    @Test func speculativeStopIsNeverConfirmationAndLateStartGetsANewRealStop() throws {
        var driver = StudioStopDriver()
        let provisionalCandidate = driver.next(stopped: false)
        let provisional = try #require(provisionalCandidate)
        #expect(!provisional.afterActivity)
        let observed47 = driver.complete(provisional, success: true)
        #expect(observed47 == .awaitingStartup)
        driver.streamStarted = true
        let realCandidate = driver.next(stopped: false)
        let real = try #require(realCandidate)
        #expect(real.afterActivity && real.id != provisional.id)
        let observed52 = driver.complete(real, success: true)
        #expect(observed52 == .confirmed)
    }

    @Test func neverStartedIsNotFabricatedAndPendingStopDoesNotSwallowWriterSignal() throws {
        var driver = StudioStopDriver()
        let earlyCandidate = driver.next(stopped: false)
        let early = try #require(earlyCandidate)
        let observed59 = driver.next(stopped: false)
        #expect(observed59 == nil)
        driver.timedOut()
        let retryCandidate = driver.next(stopped: false)
        let retry = try #require(retryCandidate)
        #expect(!retry.afterActivity && retry.id != early.id)
        driver.writerStarted = true // provisional attempt still outstanding
        let activeCandidate = driver.next(stopped: false)
        let active = try #require(activeCandidate)
        #expect(active.afterActivity)
        let observed68 = driver.complete(retry, success: true)
        #expect(observed68 == .ignore)
        let observed69 = driver.complete(early, success: false)
        #expect(observed69 == .ignore)
        let observed70 = driver.complete(active, success: true)
        #expect(observed70 == .confirmed)
    }

    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false,
                                               attributes: [.posixPermissions: 0o700])
        return url
    }

    @Test func noOverwriteIncludingLateDestinationAndNoRecursiveCleanup() throws {
        let folder = try directory(); defer { try? FileManager.default.removeItem(at: folder) }
        let dest = folder.appendingPathComponent("result.mp4")
        let storage = try StudioStaging(destination: dest, id: UUID())
        let movie = try #require(storage.movieURL)
        try Data([1, 2]).write(to: movie)
        let (_, version) = try storage.verificationInput()
        try Data([9]).write(to: dest)
        #expect(throws: (any Error).self) { try storage.publish(version) }
        #expect(try Data(contentsOf: dest) == Data([9]))
        let foreign = movie.deletingLastPathComponent().appendingPathComponent("another-file")
        try Data([8]).write(to: foreign)
        storage.cleanKnownOutput()
        #expect(try Data(contentsOf: foreign) == Data([8]))
    }

    @Test func replacedMovieOrFolderNeverRedirectsPublishOrCleanup() throws {
        let folder = try directory(); defer { try? FileManager.default.removeItem(at: folder) }
        let fm = FileManager.default, dest = folder.appendingPathComponent("result.mp4")
        let storage = try StudioStaging(destination: dest, id: UUID())
        let movie = try #require(storage.movieURL), dir = movie.deletingLastPathComponent()
        try Data([1, 2]).write(to: movie)
        let (_, version) = try storage.verificationInput()
        let other = folder.appendingPathComponent("unrelated.mp4"); try Data([5, 6]).write(to: other)
        try fm.moveItem(at: movie, to: dir.appendingPathComponent("original.mp4"))
        try fm.createSymbolicLink(at: movie, withDestinationURL: other)
        #expect(throws: (any Error).self) { try storage.publish(version) }
        storage.cleanKnownOutput()
        #expect(try Data(contentsOf: other) == Data([5, 6]))
        #expect(try fm.destinationOfSymbolicLink(atPath: movie.path) == other.path)
        try fm.moveItem(at: dir, to: folder.appendingPathComponent("moved"))
        try fm.createDirectory(at: dir, withIntermediateDirectories: false)
        try Data([9]).write(to: movie)
        #expect(throws: (any Error).self) { try storage.publish(version) }
        storage.cleanKnownOutput()
        #expect(try Data(contentsOf: movie) == Data([9]))
        #expect(!fm.fileExists(atPath: dest.path))
    }

    @Test func verifiedDescriptorPublishesExactBytesAndRefusesMutation() throws {
        let folder = try directory(); defer { try? FileManager.default.removeItem(at: folder) }
        let dest = folder.appendingPathComponent("result.mp4")
        let storage = try StudioStaging(destination: dest, id: UUID())
        let movie = try #require(storage.movieURL)
        try Data([1, 2]).write(to: movie)
        let (_, oldVersion) = try storage.verificationInput()
        let file = try FileHandle(forWritingTo: movie); try file.seekToEnd(); try file.write(contentsOf: Data([3])); try file.close()
        #expect(throws: (any Error).self) { try storage.publish(oldVersion) }
        let (_, newVersion) = try storage.verificationInput()
        try storage.publish(newVersion)
        #expect(try Data(contentsOf: dest) == Data([1, 2, 3]))
    }

    // Deterministic synthetic 16x16 H.264 black frames; the second container adds silent mono AAC.
    // Built with ffmpeg color + anullsrc. No device, permissions, sample recording or network.
    @Test func decoderRequiresPlayableFrameAndRejectsEvenSilentAudio() async throws {
        let folder = try directory(); defer { try? FileManager.default.removeItem(at: folder) }
        let fixtures = [("AAAAIGZ0eXBpc29tAAACAGlzb21pc28yYXZjMW1wNDEAAAMwbW9vdgAAAGxtdmhkAAAAAAAAAAAAAAAAAAAD6AAAA+gAAQAAAQAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAgAAAlt0cmFrAAAAXHRraGQAAAADAAAAAAAAAAAAAAABAAAAAAAAA+gAAAAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAABAAAAAABAAAAAQAAAAAAAkZWR0cwAAABxlbHN0AAAAAAAAAAEAAAPoAAAAAAABAAAAAAHTbWRpYQAAACBtZGhkAAAAAAAAAAAAAAAAAABAAAAAQABVxAAAAAAALWhkbHIAAAAAAAAAAHZpZGUAAAAAAAAAAAAAAABWaWRlb0hhbmRsZXIAAAABfm1pbmYAAAAUdm1oZAAAAAEAAAAAAAAAAAAAACRkaW5mAAAAHGRyZWYAAAAAAAAAAQAAAAx1cmwgAAAAAQAAAT5zdGJsAAAAvnN0c2QAAAAAAAAAAQAAAK5hdmMxAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAAAABAAEABIAAAASAAAAAAAAAABFUxhdmM2MS4xOS4xMDEgbGlieDI2NAAAAAAAAAAAAAAAGP//AAAANGF2Y0MBZAAK/+EAF2dkAAqs2V7ARAAAAwAEAAADABA8SJZYAQAGaOvjyyLA/fj4AAAAABBwYXNwAAAAAQAAAAEAAAAUYnRydAAAAAAAABaAAAAAAAAAABhzdHRzAAAAAAAAAAEAAAACAAAgAAAAABRzdHNzAAAAAAAAAAEAAAABAAAAHHN0c2MAAAAAAAAAAQAAAAEAAAACAAAAAQAAABxzdHN6AAAAAAAAAAAAAAACAAACxAAAAAwAAAAUc3RjbwAAAAAAAAABAAADYAAAAGF1ZHRhAAAAWW1ldGEAAAAAAAAAIWhkbHIAAAAAAAAAAG1kaXJhcHBsAAAAAAAAAAAAAAAALGlsc3QAAAAkqXRvbwAAABxkYXRhAAAAAQAAAABMYXZmNjEuNy4xMDMAAAAIZnJlZQAAAthtZGF0AAACrQYF//+p3EXpvebZSLeWLNgg2SPu73gyNjQgLSBjb3JlIDE2NCByMzEwOCAzMWUxOWY5IC0gSC4yNjQvTVBFRy00IEFWQyBjb2RlYyAtIENvcHlsZWZ0IDIwMDMtMjAyMyAtIGh0dHA6Ly93d3cudmlkZW9sYW4ub3JnL3gyNjQuaHRtbCAtIG9wdGlvbnM6IGNhYmFjPTEgcmVmPTMgZGVibG9jaz0xOjA6MCBhbmFseXNlPTB4MzoweDExMyBtZT1oZXggc3VibWU9NyBwc3k9MSBwc3lfcmQ9MS4wMDowLjAwIG1peGVkX3JlZj0xIG1lX3JhbmdlPTE2IGNocm9tYV9tZT0xIHRyZWxsaXM9MSA4eDhkY3Q9MSBjcW09MCBkZWFkem9uZT0yMSwxMSBmYXN0X3Bza2lwPTEgY2hyb21hX3FwX29mZnNldD0tMiB0aHJlYWRzPTEgbG9va2FoZWFkX3RocmVhZHM9MSBzbGljZWRfdGhyZWFkcz0wIG5yPTAgZGVjaW1hdGU9MSBpbnRlcmxhY2VkPTAgYmx1cmF5X2NvbXBhdD0wIGNvbnN0cmFpbmVkX2ludHJhPTAgYmZyYW1lcz0zIGJfcHlyYW1pZD0yIGJfYWRhcHQ9MSBiX2JpYXM9MCBkaXJlY3Q9MSB3ZWlnaHRiPTEgb3Blbl9nb3A9MCB3ZWlnaHRwPTIga2V5aW50PTI1MCBrZXlpbnRfbWluPTIgc2NlbmVjdXQ9NDAgaW50cmFfcmVmcmVzaD0wIHJjX2xvb2thaGVhZD00MCByYz1jcmYgbWJ0cmVlPTEgY3JmPTIzLjAgcWNvbXA9MC42MCBxcG1pbj0wIHFwbWF4PTY5IHFwc3RlcD00IGlwX3JhdGlvPTEuNDAgYXE9MToxLjAwAIAAAAAPZYiEABT//vfHT8Cm6twnAAAACEGaIWxBL/7g", true), ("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IGNxbT0wIGRlYWR6b25lPTIxLDExIGZhc3RfcHNraXA9MSBjaHJvbWFfcXBfb2Zmc2V0PS0yIHRocmVhZHM9MSBsb29rYWhlYWRfdGhyZWFkcz0xIHNsaWNlZF90aHJlYWRzPTAgbnI9MCBkZWNpbWF0ZT0xIGludGVybGFjZWQ9MCBibHVyYXlfY29tcGF0PTAgY29uc3RyYWluZWRfaW50cmE9MCBiZnJhbWVzPTMgYl9weXJhbWlkPTIgYl9hZGFwdD0xIGJfYmlhcz0wIGRpcmVjdD0xIHdlaWdodGI9MSBvcGVuX2dvcD0wIHdlaWdodHA9MiBrZXlpbnQ9MjUwIGtleWludF9taW49MiBzY2VuZWN1dD00MCBpbnRyYV9yZWZyZXNoPTAgcmNfbG9va2FoZWFkPTQwIHJjPWNyZiBtYnRyZWU9MSBjcmY9MjMuMCBxY29tcD0wLjYwIHFwbWluPTAgcXBtYXg9NjkgcXBzdGVwPTQgaXBfcmF0aW89MS40MCBhcT0xOjEuMDAAgAAAAA9liIQAFP/+98dPwKbq3CcBGCAHARggBwEYIAcBGCAHAAAACEGaIWxBL/7gARggBwEYIAcBGCAHARggBw==", false)]
        for (index, fixture) in fixtures.enumerated() {
            let url = folder.appendingPathComponent("\(index).mp4")
            let storage = try StudioStaging(destination: url, id: UUID())
            let movie = try #require(storage.movieURL)
            try #require(Data(base64Encoded: fixture.0)).write(to: movie)
            let (ref, _) = try storage.verificationInput()
            var frames = StudioFrameEvidence(); frames.note(pts: 100, changed: true)
            // Both encoded fixtures are one second long. A 50 ms Stop cannot authorize either.
            let assessed = try await StudioScreenEngine.assess(ref, elapsed: 1, frames: frames)
            #expect((assessed.phase == .verified) == fixture.1)
            #expect(try await StudioScreenEngine.assess(ref, elapsed: 0.05, frames: frames).phase != .verified)
            if fixture.1 {
                #expect(try await StudioScreenEngine.assess(ref, elapsed: 5, frames: frames).phase != .verified)
            }
        }
        let invalid = folder.appendingPathComponent("corrupt.mp4")
        try Data("not a movie".utf8).write(to: invalid)
        var frames = StudioFrameEvidence(); frames.note(pts: 12, changed: true)
        #expect(try await StudioScreenEngine.assess(invalid, elapsed: 0.05, frames: frames).phase != .verified)
    }
}
