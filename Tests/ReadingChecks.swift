import AppKit
import AVFoundation
import Foundation

@MainActor
enum ReadingChecks {
    private typealias Check = (String, @MainActor () async throws -> Void)

    // These checks use synthetic audio and never wait for the hardware playback clock.
    private static let privacyChecks: [Check] = [
        ("revocation stops active selection audio and discards late packets", checkActiveRevocation),
        ("permission loss blocks first send, next segment and retry, preserving sealed audio", checkRevocation),
        ("cloud configuration changes prevent stale text requests", checkCloudInvalidation),
        ("provider changes isolate pending text and keep sealed audio", LocalServiceChecks.checkProviderSwitch),
        ("first use and local restarts never request an OpenAI key", checkLocalSpeechSetup)
    ]

    static func runPrivacyChecks() async {
        await run(privacyChecks)
    }

    static func run() async {
        var checks: [Check] = [
            ("preparing local output neither starts the playhead nor survives cancellation", checkPreparedOutput),
            ("Voicebox highlight lead holds the playhead and respects the startup budget", checkVoiceboxHighlightLead),
            ("playback clock after a buffer underrun", checkBufferUnderrun),
            ("only moving or still-generating playback progress needs a timer", checkProgressPolling),
            ("continue playback after audio output reconfiguration", checkOutputRecovery),
            ("output failure retains sealed audio and position", checkFailedOutput),
            ("output recovery is bounded and respects user actions", checkDelayedRecovery),
            ("output failure during generation allows one explicit retry", checkStreamingOutputFailure),
            ("final buffer output failure preserves the sealed recording", checkSealOutputFailure),
            ("stop and replay the same complete audio", checkStopRetainsReplay),
            ("cached playback ends any active preview", checkPreviewExclusivity),
            ("MP3 receipts belong to the reading that was saved", checkExportOwnership),
            ("retry an incomplete response from the first segment", { try await checkResponseRetry(status: "incomplete") }),
            ("retry a temporary server failure from the first segment", { try await checkResponseRetry(status: "failed") }),
            ("interrupting segment 13 retries the entire long document once", checkLongRetry),
            ("skip whitespace-only speech requests", checkWhitespaceRequests),
            ("missing MP3 encoder is reported before choosing a destination", checkEncoderPreflight),
            ("OpenAI menu reflects credentials without starting a local service", checkOpenAIMenu),
            ("setup preview offers a key change after authentication fails", checkSetupPreviewRecovery),
            ("speech configuration failures direct the user to the right setting", checkConfigurationNotices),
            ("local services recognize healthy responses before loading a model", checkLocalServiceHealth),
            ("local speech checks the configured service before sending text", LocalServiceChecks.checkSpeechPreflight),
            ("shared model deletion respects both services", LocalServiceChecks.checkSharedModelDeletion)
        ]
        if let root = ProcessInfo.processInfo.environment["READTEXT_MLX_CHECK_ROOT"], LocalRuntime.isolatedRoot?.path == root {
            checks.append(("MLX selection saves and reads without a preview", {
                try await checkMLXModelSwitch(root: URL(fileURLWithPath: root))
            }))
            checks.append(("MLX search lists only checked models", {
                try await checkMLXModelSearch(root: URL(fileURLWithPath: root))
            }))
        }
        if ProcessInfo.processInfo.environment["READTEXT_VOICEBOX_MODEL_CHECK"] == "1", LocalRuntime.isolatedRoot != nil {
            checks.append(("Voicebox filters its current catalog and resolves preset voices", checkVoiceboxCatalog))
        }
        await run(privacyChecks + checks)
    }

    private static func run(_ checks: [Check]) async {
        // A previous test run may have left a local provider selected.
        let defaults = UserDefaults.standard
        let saved = ["speechSource", "completedSetup"].map { ($0, defaults.object(forKey: $0)) }
        defaults.set(SpeechSource.openAI.rawValue, forKey: "speechSource")
        var failed = false
        for (name, check) in checks {
            do {
                try await check()
                print("PASS \(name)")
            } catch {
                failed = true
                print("FAIL \(name): \(error.localizedDescription)")
            }
        }
        for (key, value) in saved { defaults.set(value, forKey: key) }
        if failed { exit(EXIT_FAILURE) }
    }

    private static func checkPreparedOutput() async throws {
        let engine = AVAudioEngine()
        let player = SpeechPlayer(engine: engine)
        defer { player.stop() }
        player.prepareStreamingOutput()
        try await Task.sleep(for: .milliseconds(60))
        try LocalChecks.expect(engine.isRunning && player.waitingForAudio && player.elapsed == 0 &&
                               player.recording == nil, "Output preparation created or advanced a reading")
        player.stop()
        try LocalChecks.expect(!engine.isRunning && !player.hasAudio, "Canceled output remained active")
        player.prepareStreamingOutput()
        try player.append(Data(count: 19_200))
        try player.seal()
        try await waitFor("Prepared playback did not finish") { player.atEnd }
        try LocalChecks.expect(!engine.isRunning && player.elapsed == 0.4, "Playback duration or cleanup changed")
    }

    private static func checkVoiceboxHighlightLead() async throws {
        try LocalChecks.expect(Reader.voiceboxHighlightLead(after: 0.3) == 0.75 &&
                               abs(Reader.voiceboxHighlightLead(after: 0.43, leadingSilence: 0.52) - 0.75) < 0.001 &&
                               abs(Reader.voiceboxHighlightLead(after: 0.43, leadingSilence: 0.84) - 0.51) < 0.001 &&
                               Reader.voiceboxHighlightLead(after: 1.2) == 0,
                               "Highlight timing exceeded its startup budget after accounting for leading silence")
        let player = SpeechPlayer()
        defer { player.stop() }
        let chunk = Data(repeating: 0, count: 19_200)

        player.holdInitialPlayback()
        try player.append(chunk)
        try await Task.sleep(for: .milliseconds(120))
        try LocalChecks.expect(player.availableDuration == 0.4 && player.waitingForAudio && player.elapsed == 0,
                               "Buffered speech advanced before the initial hold was released")
        try player.releaseInitialPlayback()
        try player.seal()
        try await waitFor("The released recording did not finish") { player.atEnd }

        player.stop()
        player.holdInitialPlayback()
        try player.append(chunk)
        try player.seal()
        try await waitFor("A short recording stayed held after its final packet") { player.atEnd }

        player.stop()
        player.holdInitialPlayback()
        try player.append(chunk)
        player.stop()
        try player.append(chunk)
        try await waitFor("A canceled hold delayed the next recording") { player.elapsed > 0 }
    }

    private static func checkBufferUnderrun() async throws {
        let player = SpeechPlayer()
        defer { player.stop() }
        try player.append(Data(repeating: 0, count: 14_400))
        try await waitFor("initial audio did not drain") { player.waitingForAudio }
        try await Task.sleep(for: .milliseconds(900))
        try LocalChecks.expect(abs(player.elapsed - 0.3) < 0.03, "The playhead moved while waiting at 0.30 s")

        try player.append(Data(repeating: 0, count: 24_000))
        let refilled = player.elapsed
        try LocalChecks.expect((0.29...0.40).contains(refilled), "Refill jumped from 0.30 s to \(refilled) s")
        try await waitFor("playback did not advance after refill") { player.elapsed > 0.42 }
        try await waitFor("refilled audio did not drain") { player.waitingForAudio }
        try LocalChecks.expect(abs(player.elapsed - 0.8) < 0.03, "Playback did not wait at the end of the refilled audio")

        try player.togglePause()
        try player.append(Data(repeating: 0, count: 24_000))
        try player.seal()
        try await Task.sleep(for: .milliseconds(200))
        try LocalChecks.expect(player.paused && abs(player.elapsed - 0.8) < 0.03,
                               "Refill moved the playhead while paused")
        try player.togglePause()
        try await waitFor("the remaining audio did not finish") { player.atEnd }
        try LocalChecks.expect(abs(player.elapsed - 1.3) < 0.001, "Refilling changed the final duration")
    }

    private static func checkProgressPolling() async throws {
        let (remainingAudio, feed) = AsyncStream<Data>.makeStream()
        let reader = Reader(makeSpeech: { _, _ in
            StubSpeech { _, onAudio in
                try onAudio(Data(repeating: 0, count: 48_000))
                for await bytes in remainingAudio { try onAudio(bytes) }
            }
        })
        defer { feed.finish(); reader.tearDown() }
        let idle = reader.pollsPlaybackProgress
        reader.start(.init(text: "Progress timer regression.", sourceName: "Test"), key: "test")
        try await waitFor("The first audio packet did not arrive") { reader.player.hasAudio }
        let moving = reader.pollsPlaybackProgress
        reader.togglePause()
        let pausedWhileGenerating = reader.pollsPlaybackProgress
        feed.yield(Data(repeating: 0, count: 24_000))
        feed.finish()
        try await waitFor("The paused recording did not finish generating") { reader.canSave }
        let pausedAfterGeneration = reader.pollsPlaybackProgress
        reader.seek(to: 0)
        try LocalChecks.expect(reader.paused && reader.player.elapsed == 0, "A paused seek lost its position")
        reader.togglePause()
        let resumed = reader.pollsPlaybackProgress
        try await waitFor("Playback did not finish") { reader.player.atEnd }
        try LocalChecks.expect(!idle && moving && pausedWhileGenerating && !pausedAfterGeneration &&
                               resumed && !reader.pollsPlaybackProgress,
                               "Progress polling: idle \(idle), moving \(moving), paused while generating \(pausedWhileGenerating), paused after generation \(pausedAfterGeneration), resumed \(resumed), finished \(reader.pollsPlaybackProgress).")
    }

    private static func checkOutputRecovery() async throws {
        let engine = AVAudioEngine()
        let player = SpeechPlayer(engine: engine)
        defer { player.stop() }

        func reconfigureOutput() {
            engine.stop()
            NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: engine)
        }

        try player.append(Data(repeating: 0, count: 105_600))
        try player.seal()
        try await waitFor("initial playback did not start") { player.elapsed > 0.4 }
        let interruptedAt = player.elapsed
        reconfigureOutput()
        try await waitFor("the reconfigured audio engine never restarted") { engine.isRunning }
        let restoredAt = player.elapsed
        try LocalChecks.expect((interruptedAt - 0.03...interruptedAt + 0.22).contains(restoredAt),
                               "Output recovery moved playback from \(interruptedAt) s to \(restoredAt) s")
        try await waitFor("playback did not finish after output recovery") { player.atEnd }
        try LocalChecks.expect(abs(player.elapsed - 2.2) < 0.001, "Output recovery changed the recording duration")

        try player.togglePause()
        try await waitFor("replay did not advance") { player.elapsed > 0.3 }
        try player.togglePause()
        let pausedAt = player.elapsed
        reconfigureOutput()
        try await Task.sleep(for: .milliseconds(200))
        try LocalChecks.expect(player.paused && abs(player.elapsed - pausedAt) < 0.001 && !engine.isRunning,
                               "Changing audio output resumed a paused reading")
        try player.togglePause()
        try await waitFor("paused audio did not resume after the output change") { player.elapsed > pausedAt + 0.12 }

        player.stop(keepingCompleteAudio: true)
        reconfigureOutput()
        try await Task.sleep(for: .milliseconds(150))
        try LocalChecks.expect(player.hasAudio && player.elapsed == 0 && !engine.isRunning,
                               "Changing audio output restarted a stopped reading")
    }

    private static func checkFailedOutput() async throws {
        var calls = 0
        let reader = Reader(makeSpeech: { _, _ in StubSpeech { _, sink in
            calls += 1
            try sink(Data(count: 144_000))
        }})
        defer { reader.tearDown() }
        reader.start(.init(text: "Test.", sourceName: nil), key: "test")
        try await waitFor("Audio did not start") { reader.canReplay && reader.player.elapsed > 0.2 }
        let recording = reader.player.recording
        let previous = reader.player.elapsed
        var failures = 0
        reader.player.beforeOutputStart = { failures += 1; throw ReadError("No output") }
        reader.player.simulateOutputChange()
        reader.player.simulateOutputChange()
        try await waitFor("No output failure") { reader.notice != nil }
        try LocalChecks.expect(reader.canReplay && reader.canSave && reader.paused &&
            !reader.canRetryReading && reader.player.recording === recording &&
            (previous - 0.03...previous + 0.22).contains(reader.player.elapsed),
            "The output error discarded the complete recording or position")
        let frozen = reader.player.elapsed
        try await Task.sleep(for: .milliseconds(300))
        try LocalChecks.expect(failures == 2 && abs(reader.player.elapsed - frozen) < 0.001,
                               "Repeated recovery or drift while paused")
        reader.togglePause()
        try LocalChecks.expect(reader.paused && reader.canReplay, "Failed resume lost audio")
        reader.player.beforeOutputStart = nil
        reader.togglePause()
        try await waitFor("Cannot resume") { reader.player.elapsed > frozen + 0.08 }
        reader.replayFromStart()
        try LocalChecks.expect(calls == 1 && reader.notice == nil && reader.player.elapsed < 0.1,
                               "Cached recovery did not restart cleanly")
    }

    private static func checkDelayedRecovery() async throws {
        for action in ["resume", "pause", "stop", "seek", "replace"] {
            let reader = Reader(makeSpeech: { _, _ in StubSpeech { _, sink in try sink(Data(count: 96_000)) } })
            defer { reader.tearDown() }
            reader.start(.init(text: "Test.", sourceName: nil), key: "test")
            try await waitFor("No playback") { reader.player.elapsed > 0.1 }
            var attempts = 0
            reader.player.beforeOutputStart = {
                attempts += 1
                if attempts == 1 { throw ReadError("Output changing") }
            }
            let head = reader.player.elapsed
            reader.player.simulateOutputChange()
            try await waitFor("No recovery") { attempts > 0 }
            switch action {
            case "pause": reader.togglePause()
            case "stop": reader.stop(keepingCompleteAudio: true)
            case "seek": reader.seek(to: 0.8)
            case "replace": reader.start(.init(text: "New.", sourceName: "New"), key: "test")
            default: break
            }
            try await Task.sleep(for: .milliseconds(500))
            let passed = switch action {
            case "pause": attempts == 1 && reader.paused && reader.player.elapsed < head + 0.1
            case "stop": attempts == 1 && reader.phase == .stopped && reader.canReplay
            case "seek": attempts == 2 && reader.player.elapsed > 0.8
            case "replace": attempts == 2 && reader.sourceName == "New" && reader.player.elapsed > 0
            default: attempts == 2 && reader.notice == nil && reader.player.elapsed > head + 0.05
            }
            try LocalChecks.expect(passed, "Late recovery ignored the latest playback action: \(action)")
        }
    }

    private static func checkStreamingOutputFailure() async throws {
        var calls = [String]()
        let reader = Reader(makeSpeech: { _, _ in StubSpeech { text, sink in
            calls.append(text)
            try sink(Data(count: 72_000))
            if calls.count == 1 { try await Task.sleep(for: .seconds(6)) }
        }}, readKey: { "test" })
        defer { reader.tearDown() }
        reader.refreshKey()
        let text = "Streaming."
        reader.start(.init(text: text, sourceName: nil), key: "test")
        try await waitFor("No playback") { reader.player.elapsed > 0.1 }
        reader.player.beforeOutputStart = { throw ReadError("Output unavailable") }
        reader.player.simulateOutputChange()
        try await waitFor("No interruption") { reader.phase == .interrupted }
        try LocalChecks.expect(reader.canRetryReading && !reader.canSave && !reader.player.hasAudio && calls == [text],
                               "Partial audio was kept or the retry was lost")
        reader.player.beforeOutputStart = nil
        reader.retryReading()
        reader.retryReading()
        try await waitFor("Retry failed") { reader.canReplay }
        try LocalChecks.expect(calls == [text, text], "Unexpected retry request count")
    }

    private static func checkSealOutputFailure() async throws {
        let reader = Reader(makeSpeech: { _, _ in StubSpeech { _, sink in try sink(Data(count: 2_400)) } })
        defer { reader.tearDown() }
        reader.player.beforeOutputStart = { throw ReadError("No output") }
        reader.start(.init(text: "Test.", sourceName: nil), key: "test")
        try await waitFor("No output error") { reader.notice != nil }
        try LocalChecks.expect(reader.canReplay && reader.paused && reader.player.sealed,
                               "Lost the recording between sealing and starting output")
        reader.player.beforeOutputStart = nil
        reader.replayFromStart()
        try await waitFor("Short replay failed") { reader.phase == .finished }
    }

    private static func checkStopRetainsReplay() async throws {
        let original = "Replay this selection."
        let partial = "Cancel this new selection."
        var requests: [String] = []
        let reader = Reader(makeSpeech: { _, _ in
            StubSpeech { text, onAudio in
                requests.append(text)
                try onAudio(Data(repeating: 0, count: 72_000))
                if text == partial { try await Task.sleep(for: .seconds(30)) }
            }
        })
        defer { reader.tearDown() }
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("ReadText-StopCheck-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        reader.folder = folder

        reader.start(.init(text: original, sourceName: "Test"), key: "local-test-key")
        try await waitFor("the original recording did not finish") { reader.canSave && reader.player.atEnd }
        guard let recording = reader.player.recording else { throw ReadError("The completed audio was missing") }
        reader.replayFromStart()
        try await waitFor("the first replay did not start") { reader.player.elapsed > 0.15 }
        reader.stop(keepingCompleteAudio: true)
        try await Task.sleep(for: .milliseconds(200))
        try LocalChecks.expect(reader.phase == .stopped && reader.player.elapsed == 0 && !reader.paused,
                               "Stop did not end the current replay")
        try LocalChecks.expect(reader.canSave && reader.player.recording === recording,
                               "Stop discarded the completed audio needed by Replay")

        reader.export()
        try await waitFor("the stopped recording did not finish exporting") { !reader.exporting }
        guard let saved = reader.savedFile else { throw ReadError("The stopped recording could not be exported to MP3") }
        try LocalChecks.expect(FileManager.default.fileExists(atPath: saved.path), "The MP3 receipt did not point to a file")
        reader.replayFromStart()
        try LocalChecks.expect(reader.phase == .playing && reader.player.elapsed < 0.15, "The stopped audio did not restart at zero")
        try await waitFor("the second replay did not advance") { reader.player.elapsed > 0.15 }
        reader.togglePause()
        let pausedAt = reader.player.elapsed
        try await Task.sleep(for: .milliseconds(200))
        try LocalChecks.expect(reader.phase == .playing && reader.paused && reader.player.elapsed == pausedAt,
                               "Pausing the second replay lost the playback position")
        try LocalChecks.expect(requests == [original], "Replay made a new speech request")

        reader.start(.init(text: partial, sourceName: "Test"), key: "local-test-key")
        try await waitFor("the new selection did not start streaming") { reader.player.hasAudio && !reader.canSave }
        reader.stop(keepingCompleteAudio: true)
        try LocalChecks.expect(!reader.canSave && !reader.player.hasAudio && reader.savedFile == nil,
                               "Canceling a partial selection retained audio or a previous MP3 receipt")
    }

    private static func checkExportOwnership() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("ReadText-ExportCheck-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        guard let encoder = Recording.mp3Encoder() else { throw MP3ExportError.encoderUnavailable }
        let delayedEncoder = folder.appendingPathComponent("delayed-ffmpeg")
        let release = delayedEncoder.appendingPathExtension("release")
        let script = """
        #!/bin/sh
        attempts=0
        while [ ! -e "$0.release" ]; do
            attempts=$((attempts + 1))
            [ "$attempts" -lt 500 ] || exit 1
            sleep 0.01
        done
        exec "\(encoder.path)" "$@"
        """
        try script.write(to: delayedEncoder, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: delayedEncoder.path)
        var delayExport = false
        let reader = Reader(makeSpeech: { _, _ in
            StubSpeech { _, onAudio in try onAudio(Data(repeating: 0, count: 48_000)) }
        }, readKey: { "local-test-key" }, locateEncoder: { delayExport ? delayedEncoder : encoder })
        defer { reader.tearDown() }
        reader.folder = folder
        var notifications = 0
        reader.onExportFeedback = { notifications += 1 }

        reader.start(.init(text: "Selection A", sourceName: "Test"), key: "local-test-key")
        try await waitFor("A did not finish generating") { reader.canSave }
        reader.export()
        try await waitFor("A did not finish exporting") { !reader.exporting }
        guard case .saved(let fileA) = reader.exportResult else { throw ReadError("A did not report a successful save") }

        reader.start(.init(text: "Selection B", sourceName: "Test"), key: "local-test-key")
        let previousReceiptIsVisible = reader.exportResult != nil
        try await waitFor("B did not finish generating") { reader.canSave }
        delayExport = true
        reader.export()
        try LocalChecks.expect(reader.exportingCurrentRecording, "B did not report saving its own audio")
        reader.start(.init(text: "Selection C", sourceName: "Test"), key: "local-test-key")
        try await waitFor("C was not ready while B was exporting") { reader.canSave }
        try LocalChecks.expect(reader.exporting && !reader.exportingCurrentRecording,
                               "C showed B's export as its own save in progress")
        try Data().write(to: release)
        try await waitFor("B did not finish exporting") { !reader.exporting }
        let lateReceiptIsVisible = reader.exportResult != nil
        let files = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasSuffix(".mp3") }
        try LocalChecks.expect(files.count == 2 && files.contains(fileA.lastPathComponent),
                               "Starting a new reading lost an MP3 the user had already asked to save")
        try LocalChecks.expect(!previousReceiptIsVisible && !lateReceiptIsVisible && notifications == 1,
                               "Receipt carried into B: \(previousReceiptIsVisible). B posted into C: \(lateReceiptIsVisible). Save popovers: \(notifications).")
        delayExport = false
        reader.export()
        try await waitFor("C did not finish exporting") { !reader.exporting }
        guard let fileC = reader.savedFile else { throw ReadError("C did not have a save receipt") }
        try LocalChecks.expect(!files.contains(fileC.lastPathComponent) && FileManager.default.fileExists(atPath: fileC.path),
                               "C did not save to its own file")
    }

    private static func checkPreviewExclusivity() async throws {
        let audio = Data(repeating: 0, count: 144_000)
        var delayedPreview: CheckedContinuation<Void, Never>?
        let reader = Reader(makeSpeech: { _, _ in
            StubSpeech { text, onAudio in
                if text == "Delayed preview" {
                    await withCheckedContinuation { delayedPreview = $0 }
                }
                try onAudio(audio)
            }
        }, readKey: { "local-test-key" })
        defer {
            reader.tearDown()
            delayedPreview?.resume()
        }
        reader.start(.init(text: "Cached reading", sourceName: "Test"), key: "local-test-key")
        try await waitFor("the reading was not ready to replay") { reader.canSave }
        reader.stop(keepingCompleteAudio: true)

        reader.preview(.voice, model: reader.model)
        try await waitFor("the preview did not start playing") {
            if case .playing = reader.previewStates[.voice] { return true }
            return false
        }
        reader.replayFromStart()
        try LocalChecks.expect(!reader.previewing, "Replay left the preview playing")
        try await waitFor("replay did not advance") { reader.player.elapsed > 0.1 }

        reader.seek(to: reader.player.availableDuration)
        try await waitFor("the reading did not finish") { reader.player.atEnd }
        reader.preview(.voice, model: reader.model)
        try await waitFor("the second preview did not start playing") {
            if case .playing = reader.previewStates[.voice] { return true }
            return false
        }
        reader.togglePause()
        try LocalChecks.expect(!reader.previewing, "The pause/resume shortcut restarted audio over the preview")
        try await waitFor("shortcut replay did not advance") { reader.player.elapsed > 0.1 && !reader.player.atEnd }

        reader.stop(keepingCompleteAudio: true)
        reader.preview(.voice, model: reader.model, sampleText: "Delayed preview")
        try await waitFor("preview generation did not start") { delayedPreview != nil }
        reader.replayFromStart()
        delayedPreview?.resume()
        delayedPreview = nil
        try await waitFor("replay did not advance during preview cancellation") { reader.player.elapsed > 0.1 }
        guard case .stopped = reader.previewStates[.voice] else {
            throw ReadError("A late preview replaced the stopped state")
        }
    }

    private static func checkActiveRevocation() async throws {
        var granted = true
        var lateRejected = false
        var available = false
        var resume: CheckedContinuation<Void, Never>?
        let reader = Reader(makeSpeech: { _, _ in
            StubSpeech { _, audio in
                try audio(Data(count: 9600))
                await withCheckedContinuation { resume = $0 }
                do { try audio(Data(count: 9600)) }
                catch is CancellationError { lateRejected = true }
                available = true
            }
        }, readKey: { "fixture" }, selectionAuthorized: { granted })
        defer { resume?.resume(); reader.tearDown() }
        reader.refreshKey()
        reader.refreshSelectionPermission()
        reader.start(.init(text: "In progress.", sourceName: "Test"), key: "fixture")
        try await waitFor("No first packet") { resume != nil }
        try LocalChecks.expect(reader.busy && reader.player.hasAudio && !reader.canSave,
                               "Expected an unfinished recording before revocation")
        granted = false
        reader.refreshSelectionPermission()
        granted = true
        reader.refreshSelectionPermission()
        resume?.resume()
        resume = nil
        try await waitFor("No late packet") { available }
        try LocalChecks.expect(lateRejected && !reader.busy && reader.excerpt.isEmpty && reader.sourceName == nil &&
                               !reader.canRetryReading && !reader.canReplay && !reader.player.hasAudio,
                               "An interrupted request survived revoked access")
    }

    private static func checkRevocation() async throws {
        var granted = true
        var sent: [String] = []
        var fail = false, revoke = false
        let reader = Reader(makeSpeech: { _, _ in
            StubSpeech { text, audio in
                sent.append(text)
                if fail { throw RetryableSpeechError.connectionInterrupted }
                try audio(Data(count: 9600))
                if revoke { granted = false }
            }
        }, readKey: { "fixture" }, selectionAuthorized: { granted })
        defer { reader.tearDown() }
        reader.refreshKey()
        func select(_ text: String) {
            reader.refreshSelectionPermission()
            reader.start(.init(text: text, sourceName: "Test"), key: "fixture")
        }
        select("First.")
        granted = false
        try await waitFor("Selection remained queued") { !reader.busy }
        try LocalChecks.expect(sent.isEmpty, "Sent queued text after revocation")
        granted = true
        revoke = true
        let passage = String(repeating: "One sentence. ", count: 50)
        let segments = ReadingText.segments(passage)
        try LocalChecks.expect(segments.count > 1, "Revocation fixture needs a second segment")
        select(passage)
        try await waitFor("Continued after losing permission") { !reader.busy }
        try LocalChecks.expect(sent == [segments[0]] && !reader.canRetryReading && !reader.canSave,
                               "Sent another segment or retained incomplete audio")
        granted = true
        fail = true
        revoke = false
        select("Failed.")
        try await waitFor("Fixture failed to offer retry") { reader.canRetryReading }
        granted = false
        reader.retryReading()
        granted = true
        reader.refreshSelectionPermission()
        reader.retryReading()
        try await waitFor("Retry did not finish") { !reader.busy }
        try LocalChecks.expect(sent == [segments[0], "Failed."] && !reader.canRetryReading &&
                               reader.excerpt.isEmpty && reader.sourceName == nil,
                               "Retry survived revoke or regrant")
        fail = false
        select("Complete.")
        try await waitFor("Fixture did not finish") { reader.canSave }
        granted = false
        reader.refreshSelectionPermission()
        try LocalChecks.expect(reader.canReplay && reader.canSave, "Revocation discarded completed audio")
        reader.stop(keepingCompleteAudio: true)
        reader.preview(.voice, model: reader.model, sampleText: "Preview.")
        reader.refreshSelectionPermission()
        try await waitFor("Independent preview cancelled") { sent.last == "Preview." }
        try LocalChecks.expect(reader.canReplay, "Preview lost completed recording")
    }

    private static func checkCloudInvalidation() async throws {
        var requests = 0
        var reader: Reader!
        reader = Reader(makeSpeech: { _, _ in
            StubSpeech { _, onAudio in
                requests += 1
                try onAudio(Data(count: 9600))
                reader.model = "fixture-next"
            }
        }, readKey: { "fixture" })
        defer { reader.tearDown(); reader = nil }
        reader.refreshKey()
        reader.model = "fixture-initial"
        reader.start(.init(text: "Do not send.", sourceName: "Test"), key: "fixture")
        reader.model = "fixture-current"
        try await waitFor("Configuration change did not cancel pending read") { !reader.busy }
        try LocalChecks.expect(requests == 0 && !reader.canSave, "Old configuration submitted a new reading")
        let passage = String(repeating: "one sentence. ", count: 40)
        try LocalChecks.expect(ReadingText.segments(passage).count > 1, "Configuration fixture needs a second segment")
        reader.start(.init(text: passage, sourceName: "Test"), key: "fixture")
        try await waitFor("Old request stayed active") { !reader.busy }
        try LocalChecks.expect(requests == 1 && !reader.canSave && !reader.canRetryReading,
                               "A subsequent segment used an invalidated cloud configuration")
    }

    private static func checkResponseRetry(status: String) async throws {
        let text = String(repeating: "Read this sentence from the beginning. ", count: 13) + "This is the end."
        let expected = ReadingText.segments(text)
        try LocalChecks.expect(expected.count == 2, "Retry fixture must have two segments")
        var passages: [String] = []
        let reader = Reader(makeSpeech: { _, _ in
            StubSpeech { segment, onAudio in
                passages.append(segment)
                var response = SegmentResponse(token: "segment")
                _ = try response.consume([
                    "type": "response.created",
                    "response": ["metadata": ["segment": "segment"], "id": "fixture"]
                ])
                let audio = Data(repeating: 0, count: 14_400)
                let delta = try response.consume([
                    "type": "response.output_audio.delta",
                    "response_id": "fixture",
                    "delta": audio.base64EncodedString()
                ])
                if case .audio(let bytes) = delta { try onAudio(bytes) }
                let failed = passages.count == 2
                var done: [String: Any] = ["id": "fixture", "status": failed ? status : "completed"]
                if failed && status == "failed" {
                    done["status_details"] = ["error": ["code": "server_error"]]
                }
                _ = try response.consume(["type": "response.done", "response": done])
            }
        }, readKey: { "local-test-key" })
        defer { reader.tearDown() }
        reader.refreshKey()
        reader.start(.init(text: text, sourceName: "Test"), key: "local-test-key")
        try await waitFor("the failed response did not interrupt playback") { reader.phase == .interrupted }
        try LocalChecks.expect(!reader.canSave && !reader.player.hasAudio, "Partial audio could be exported")
        try LocalChecks.expect(reader.canRetryReading, "The menu would omit Retry This Passage")
        try LocalChecks.expect(menuStatus(reader).0 == .systemRed, "An interrupted cloud response looked ready")

        reader.retryReading()
        reader.retryReading()
        try await waitFor("the retry did not generate a complete recording") { reader.canSave }
        try LocalChecks.expect(menuStatus(reader).0 == .systemGreen, "A completed cloud recording did not restore green")
        try LocalChecks.expect(passages == expected + expected && reader.sourceName == "Test" && !reader.canRetryReading,
                               "Retry did not play the original selection from the beginning")
    }

    private static func checkLongRetry() async throws {
        let text = (0..<25).map { String($0) + String(repeating: "a", count: 397) + "。" }.joined()
        let expected = ReadingText.segments(text)
        try LocalChecks.expect(expected.count == 25, "Long retry fixture must have 25 segments")
        var calls: [String] = []
        let reader = Reader(makeSpeech: { _, _ in StubSpeech { segment, sink in
            calls.append(segment)
            try sink(Data(count: 4_800))
            if calls.count == 13 { throw RetryableSpeechError.connectionInterrupted }
        }}, readKey: { "test" })
        defer { reader.tearDown() }
        reader.refreshKey()
        reader.start(.init(text: text, sourceName: nil), key: "test")
        try await waitFor("No retry offered") { reader.canRetryReading }
        try LocalChecks.expect(!reader.canSave && !reader.canReplay, "Truncated recording was retained")
        reader.retryReading()
        reader.retryReading()
        try await waitFor("Long retry failed") { reader.canReplay }
        try LocalChecks.expect(calls == Array(expected.prefix(13)) + expected, "Unexpected segment sequence")
    }

    private static func checkWhitespaceRequests() async throws {
        let text = "Beginning." + String(repeating: "\n", count: 920) + "End."
        var requests: [String] = []
        let reader = Reader(makeSpeech: { _, _ in
            StubSpeech { segment, onAudio in
                requests.append(segment)
                try onAudio(Data(repeating: 0, count: 14_400))
            }
        })
        defer { reader.tearDown() }
        reader.start(.init(text: text, sourceName: "Test"), key: "local-test-key")
        try await waitFor("the whitespace fixture did not finish generating") { reader.canSave }
        let expected = ReadingText.segments(text).filter { $0.contains { !$0.isWhitespace } }
        try LocalChecks.expect(expected.count == 2 && requests == expected,
                               "A whitespace-only segment was transmitted")
    }

    private static func checkEncoderPreflight() async throws {
        let reader = Reader(makeSpeech: { _, _ in
            StubSpeech { _, onAudio in try onAudio(Data(repeating: 0, count: 14_400)) }
        }, readKey: { "local-test-key" }, locateEncoder: { nil })
        defer { reader.tearDown() }
        reader.folder = FileManager.default.temporaryDirectory
        reader.start(.init(text: "Export check", sourceName: "Test"), key: "local-test-key")
        try await waitFor("audio was not ready to save") { reader.canSave }

        var feedback = 0
        reader.onExportFeedback = { feedback += 1 }
        reader.export()
        try LocalChecks.expect(!reader.exporting, "The export started without an encoder")
        guard case .failed(.encoderUnavailable) = reader.exportResult else {
            throw ReadError("Missing encoder did not provide immediate feedback")
        }
        reader.export(choosingLocation: true)
        try LocalChecks.expect(!reader.exporting && feedback == 2, "Save As did not use the same preflight check")
    }

    private static func menuStatus(_ reader: Reader) -> (NSColor, String) {
        let menu = ProviderMenu(reader: reader, mlx: reader.mlxModels, voicebox: reader.voiceboxModels, settings: { _ in })
        let (color, message) = menu.status
        return (color, reader.text(message))
    }

    private static func checkOpenAIMenu() throws {
        let reader = Reader(readKey: { "local-test-key" })
        defer { reader.tearDown() }
        reader.hasKey = false
        try LocalChecks.expect(menuStatus(reader) == (.systemRed, reader.text("Save your OpenAI API key first.")),
                               "OpenAI without a key needs a key prompt")
        reader.refreshKey()
        try LocalChecks.expect(menuStatus(reader) == (.systemGreen, reader.text("Ready to Read")),
                               "Configured OpenAI should have the same ready indicator as local speech")
    }

    private static func checkSetupPreviewRecovery() async throws {
        var failure: SpeechConfigurationError? = .invalidKey
        let reader = Reader(makeSpeech: { _, _ in
            StubSpeech { _, onAudio in
                if let failure { throw failure }
                try onAudio(Data(repeating: 0, count: 24_000))
            }
        }, readKey: { "local-test-key" })
        defer { reader.tearDown() }
        reader.refreshKey()
        reader.preview(.setup, model: reader.model)
        try await waitFor("setup preview lost the key-change destination") {
            reader.setupNotice?.destination == .apiKey
        }
        try LocalChecks.expect(menuStatus(reader).0 == .systemRed, "A rejected key still looked ready")
        failure = nil
        reader.preview(.setup, model: reader.model)
        try await waitFor("setup preview did not recover after the key was fixed") { reader.setupSampleVerified }
        try LocalChecks.expect(reader.setupNotice == nil, "The old key error stayed visible after a successful preview")
        try LocalChecks.expect(menuStatus(reader).0 == .systemGreen, "A successful preview did not restore green")
    }

    private static func checkConfigurationNotices() async throws {
        let failures: [(SpeechConfigurationError, SettingsDestination)] = [
            (.invalidKey, .apiKey), (.modelUnavailable, .model)
        ]
        for (error, destination) in failures {
            let reader = Reader(makeSpeech: { _, _ in
                StubSpeech { _, _ in throw error }
            }, readKey: { "local-test-key" })
            defer { reader.tearDown() }
            reader.refreshKey()
            reader.start(.init(text: "Configuration check", sourceName: "Test"), key: "local-test-key")
            try LocalChecks.expect(menuStatus(reader).0 == .systemOrange, "Connecting should be orange")
            try await waitFor("configuration error did not interrupt the reading") { reader.phase == .interrupted }
            try LocalChecks.expect(menuStatus(reader).0 == .systemRed, "OpenAI configuration failure still looked ready")
            try LocalChecks.expect(reader.notice?.destination == destination && !reader.canRetryReading,
                                   "Configuration error did not lead to the expected settings control")
        }

        let reader = Reader()
        reader.model = SpeechConfiguration.defaultModel
        try LocalChecks.expect(!reader.canResetModel(" " + reader.model), "Reset was enabled at the default model")
        try LocalChecks.expect(reader.canResetModel("changed-draft"), "Reset was disabled for an edited model draft")
        reader.model = "changed-model"
        try LocalChecks.expect(reader.canResetModel(SpeechConfiguration.defaultModel), "Reset ignored the applied model")
    }

    private static func checkLocalServiceHealth() throws {
        let mlx = Data(#"{"message":"Welcome to the MLX Audio API server!"}"#.utf8)
        let voicebox = Data(#"{"status":"healthy","backend_type":"mlx","model_loaded":false}"#.utf8)
        let wrongResponse = Data(#"{"object":"list","data":[]}"#.utf8)
        try LocalChecks.expect(LocalSpeechProvider.mlxAudio.recognizesHealthResponse(mlx)
                               && LocalSpeechProvider.voicebox.recognizesHealthResponse(voicebox),
                               "A healthy service awaiting a model was marked unavailable")
        try LocalChecks.expect(!LocalSpeechProvider.mlxAudio.recognizesHealthResponse(voicebox)
                               && !LocalSpeechProvider.voicebox.recognizesHealthResponse(mlx)
                               && !LocalSpeechProvider.mlxAudio.recognizesHealthResponse(wrongResponse),
                               "A different server was treated as the selected service")
    }

    private static func checkLocalSpeechSetup() throws {
        let defaults = UserDefaults.standard
        let keys = ["speechSource", "localSpeechProvider", "completedSetup"]
        let saved = keys.map { ($0, defaults.object(forKey: $0)) }
        defer {
            for (key, value) in saved { defaults.set(value, forKey: key) }
        }
        keys.forEach(defaults.removeObject(forKey:))

        var reads = 0
        func makeReader() -> Reader {
            Reader(readKey: { reads += 1; return nil },
                   mlxModels: LocalModelLibrary(port: 1),
                   voiceboxModels: LocalModelLibrary(provider: .voicebox, port: 1))
        }
        let fresh = makeReader()
        defer { fresh.tearDown() }
        fresh.restoreSpeechSetup()
        try LocalChecks.expect(fresh.needsSpeechSourceChoice && fresh.setupStep == nil && reads == 0,
                               "First launch requested a key before the user chose a speech source")
        fresh.selectProvider(.local, local: .voicebox)
        try LocalChecks.expect(fresh.mlxModels.operation == nil, "Choosing Voicebox started MLX work")
        for provider in LocalSpeechProvider.allCases {
            fresh.selectProvider(.local, local: provider)
            let reopened = makeReader()
            defer { reopened.tearDown() }
            reopened.restoreSpeechSetup()
            try LocalChecks.expect(reopened.hasSpeechSource && reopened.localProvider == provider &&
                                   reopened.setupStep != .connection && reads == 0,
                                   "A saved local source requested an OpenAI key or lost its provider")
        }
        fresh.selectProvider(.openAI)
        try LocalChecks.expect(reads == 1 && fresh.setupStep == .connection,
                               "Choosing OpenAI did not restore the key step")

        defaults.removeObject(forKey: "speechSource")
        defaults.set(true, forKey: "completedSetup")
        let established = makeReader()
        defer { established.tearDown() }
        established.restoreSpeechSetup()
        try LocalChecks.expect(established.speechSource == .openAI && !established.needsSpeechSourceChoice && reads == 2,
                               "An existing OpenAI setup was treated as a fresh install")
    }

    private static func checkMLXModelSwitch(root: URL) async throws {
        let keys = ["speechSource", "localSpeechProvider", "mlxSpeechModel", "mlxSpeechVoice"]
        let defaults = UserDefaults.standard
        let previous = keys.map { ($0, defaults.object(forKey: $0)) }
        defer { for (key, value) in previous { defaults.set(value, forKey: key) } }

        let helper = URL(filePath: "Resources/mlx-model-cache.py")
        let library = LocalModelLibrary(root: root, helper: helper)
        library.refresh()
        try await waitFor("The installed MLX models could not be checked") { library.operation == nil }
        guard let qwen = library.model(LocalSpeechModel.qwenID),
              let kokoro = library.model(LocalSpeechModel.kokoroID),
              let qwenVoice = qwen.voices.first, let kokoroVoice = kokoro.voices.first else {
            throw ReadError("The live model switch check needs Qwen and Kokoro installed.")
        }
        let reader = Reader(mlxModels: library)
        defer { reader.tearDown() }
        reader.selectProvider(.local, local: .mlxAudio)
        try LocalChecks.expect(reader.applyLocalModel(qwen, voice: qwenVoice), "The initial model required a preview")
        try LocalChecks.expect(reader.applyLocalModel(kokoro, voice: kokoroVoice), "Switching to Kokoro required a preview")
        reader.closeSettingsPreview()

        let reopened = Reader(mlxModels: library)
        defer { reopened.tearDown() }
        try LocalChecks.expect(reopened.activeLocalModel?.id == kokoro.id && reopened.localVoice(for: kokoro) == kokoroVoice,
                               "The model or voice reverted after leaving Settings")
        reopened.startLocalSample(.init(text: "你好，已切换语音。", sourceName: "Model switch check"))
        try await waitFor("The new model did not finish reading", timeout: .seconds(15)) {
            reopened.canSave && reopened.player.atEnd
        }
    }

    private static func checkMLXModelSearch(root: URL) async throws {
        let helper = URL(filePath: "Resources/mlx-model-cache.py")
        let library = LocalModelLibrary(root: root, helper: helper)
        library.lookup("qwen")
        try await waitFor("Checking the model search results timed out", timeout: .seconds(40)) {
            library.operation == nil
        }
        guard let results = library.searchResults, let result = results.first else {
            throw ReadError("The Qwen search did not return a compatible model.")
        }
        try LocalChecks.expect(results.allSatisfy {
            $0.passedCompatibility && !$0.id.contains("-Base-") && !$0.id.contains("-VoiceDesign-")
        }, "A Qwen variant requiring features outside the preview appeared in the list")
        library.inspect(result.id)
        try LocalChecks.expect(library.operation == nil && library.inspection?.revision == result.revision,
                               "Opening a result did not reuse its checked model information")

        library.lookup("Qwen3-TTS-12Hz-0.6B-Base-8bit")
        try await waitFor("Checking the Base-only search timed out", timeout: .seconds(20)) {
            library.operation == nil
        }
        try LocalChecks.expect(library.searchResults?.isEmpty == true && library.notice == nil,
                               "Searching for only the Base model did not yield an empty compatible list")
    }

    private static func checkVoiceboxCatalog() async throws {
        let library = LocalModelLibrary(provider: .voicebox)
        library.lookup("kokoro")
        try await waitFor("Voicebox search did not finish", timeout: .seconds(15)) { library.operation == nil }
        try LocalChecks.expect(library.searchResults?.map(\.id) == ["kokoro"], "Voicebox did not find its Kokoro entry")
        library.inspect("kokoro")
        try await waitFor("Voicebox did not check Kokoro", timeout: .seconds(15)) { library.operation == nil }
        let hasDownloadSize = library.inspection?.passedCompatibility == true
        let hasInstalledSize = (library.model("kokoro")?.bytes ?? 0) > 0
        try LocalChecks.expect(library.inspection?.id == "kokoro" && (hasDownloadSize || hasInstalledSize),
                               "Voicebox did not report a download or installed size for Kokoro")
        let qwen = library.model(LocalSpeechModel.voiceboxQwen.id)
        try LocalChecks.expect(qwen?.voices.contains(where: { $0.id == "qwen_custom_voice:Vivian" && $0.language == "zh" }) == true,
                               "Voicebox did not use the server's preset voice identifiers")
        library.lookup("whisper")
        try await waitFor("Voicebox search did not finish", timeout: .seconds(15)) { library.operation == nil }
        try LocalChecks.expect(library.searchResults?.isEmpty == true, "A transcription model appeared in the reading catalog")
    }

    private static func waitFor(_ message: String, timeout: Duration = .seconds(5),
                                condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            guard ContinuousClock.now < deadline else { throw ReadError("\(message)") }
            try await Task.sleep(for: .milliseconds(15))
        }
    }
}

@MainActor
struct StubSpeech: SpeechConnection {
    let respond: @MainActor (String, (Data) throws -> Void) async throws -> Void

    func start(voice: String) async throws {}

    func speak(_ text: String, onAudio: (Data) throws -> Void) async throws {
        try await respond(text, onAudio)
    }

    func close() {}
}
