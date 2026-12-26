import AVFoundation
import Foundation
import CoreMedia

@main
enum LocalChecks {
    @MainActor
    static func main() async throws {
        setlinebuf(stdout)
        if CommandLine.arguments == [CommandLine.arguments[0], "--local-only"] {
            SpeechPlayer.useOfflineRendering = true
            do {
                // Reader creates a Voicebox client even for cloud fixtures. Keep its pairing lookup isolated.
                let root = (LocalRuntime.isolatedRoot ?? FileManager.default.temporaryDirectory)
                    .appendingPathComponent(UUID().uuidString, isDirectory: true)
                guard setenv("READTEXT_LOCAL_ROOT", root.path, 1) == 0, LocalModelLibrary.supportRoot == root else {
                    throw ReadError("Could not isolate local speech checks")
                }
                try checkOfflineAudio()
                try await LocalServiceChecks.run()
                try await LocalServiceChecks.checkSpeechPreflight()
                try await LocalServiceChecks.checkStreamCompletion()
                try await LocalServiceChecks.checkSharedModelDeletion()
                try await checkReadingBasics()
                await ReadingChecks.runPrivacyChecks()
            } catch { print("FAIL \(error.localizedDescription)"); exit(1) }
            return
        }
        let env = ProcessInfo.processInfo.environment
        if env["READTEXT_PAIRED_CHECK"] == "1" || (env["READTEXT_PAIRED_SPEECH"] ?? "0") != "0" ||
            CommandLine.arguments.contains("--paired-client") {
            SpeechPlayer.useOfflineRendering = true
            do { try await checkPairedServices() }
            catch { print("FAIL \(error.localizedDescription)"); exit(1) }
            return
        }
        if CommandLine.arguments == [CommandLine.arguments[0], "--openai-playback"] {
            do { try await RealtimeChecks.playback() }
            catch { print("FAIL \(error.localizedDescription)"); exit(1) }
            return
        }
        if CommandLine.arguments == [CommandLine.arguments[0], "--openai-comparison"] {
            do { try await RealtimeChecks.compare() }
            catch { print("FAIL \(error.localizedDescription)"); exit(1) }
            return
        }
        if ProcessInfo.processInfo.environment["READTEXT_LIBRARY_CHECK"] == "1" {
            do { try await LocalServiceChecks.checkSharedModelDeletion() }
            catch { print("FAIL \(error.localizedDescription)"); exit(1) }
            return
        }
        if ProcessInfo.processInfo.environment["READTEXT_SLOW_OPENING_CHECK"] == "1" {
            try await LocalSpeechTimingChecks.checkSlowOpening(repetitions: 3)
            return
        }
        if let sample = ProcessInfo.processInfo.environment["READTEXT_ALIGNMENT_CHECK"] {
            do {
                if sample.hasPrefix("build25-") { try await LocalSpeechTimingChecks.checkBuild25(sample) }
                else if sample.hasPrefix("build24-") { try await LocalSpeechTimingChecks.checkBuild24(sample) }
                else if sample == "voicebox" { try await LocalSpeechTimingChecks.checkVoiceboxOpening() }
                else { try checkMixedRanges(); try await LocalSpeechTimingChecks.checkMixed() }
            } catch {
                print("FAIL \(error.localizedDescription)")
                exit(1)
            }
            return
        }
        do { try await LocalServiceChecks.run() }
        catch { print("FAIL \(error.localizedDescription)"); exit(1) }
        do { try await LocalServiceChecks.checkStreamCompletion() }
        catch { print("FAIL \(error.localizedDescription)"); exit(1) }
        try await checkReadingBasics()
        if ProcessInfo.processInfo.environment["READTEXT_TIMING_CHECK"] == "1" {
            try await LocalSpeechTimingChecks.checkRecordings()
        }
        try checkExport()
        try checkMP3EncoderProbe()
        if ProcessInfo.processInfo.environment["READTEXT_AUDIO_CHECK"] == "1" {
            try await checkPlayback()
            await ReadingChecks.run()
        }
        if ProcessInfo.processInfo.environment["READTEXT_LIVE_CHECK"] == "1" {
            try await checkOpenAI()
        }
    }

    private static let japaneseSamples = [
        "朝の光が水面に揺れています。一羽の白鷺が翼を広げ、飛び立ちます。",
        "今日は2026年4月15日です。午前9時30分から、Macで新しいアプリを試します。",
        "「おはようございます」と彼女は言いました。今日はいい天気ですね。少し散歩しませんか？"
    ]
    private static let extraSentenceSample = "駅の前で友達を待ちます。赤い電車が到着しました。"

    @MainActor
    private static func checkPairedServices() async throws {
        // The Python launcher checks the whole tree and selected listeners before sandboxing this process.
        let env = ProcessInfo.processInfo.environment
        let speech = env["READTEXT_PAIRED_SPEECH"] ?? "0"
        let timing = speech.hasSuffix("-ja-timing")
        let sentences = speech.hasSuffix("-ja-sentences")
        let japanese = timing || sentences || speech.hasSuffix("-ja")
        let providers = LocalSpeechProvider.allCases.filter {
            let name = $0.launcherArgument
            return ["0", "1", name, name + "-ja", name + "-ja-timing", name + "-ja-sentences"].contains(speech)
        }
        let ports = providers.map(\.defaultPort)
        guard !providers.isEmpty, env["READTEXT_PAIRED_CHECK"] == "1", env["READTEXT_SILENT_QA"] == "1",
              CommandLine.arguments.dropFirst().elementsEqual(["--paired-client"] + ports.map(String.init)),
              let root = LocalRuntime.isolatedRoot, root.path == root.resolvingSymlinksInPath().path,
              root.path.hasPrefix(URL(filePath: ".build").standardizedFileURL.path + "/"),
              let home = env["HOME"], env["CFFIXED_USER_HOME"] == home, env["TMPDIR"] == home + "/",
              LocalRuntime.childEnvironment["HOME"] == home,
              URL(filePath: home).resolvingSymlinksInPath().deletingLastPathComponent().path == root.path,
              let marker = try? FileManager.default.attributesOfItem(atPath: root.appendingPathComponent(".read-text-test").path),
              marker[.type] as? FileAttributeType == .typeRegular, marker[.referenceCount] as? Int == 1 else {
            throw ReadError("Run paired checks with Scripts/check.sh and a marked disposable runtime")
        }
        if timing || sentences { _ = try await JapaneseTimingChecks.transcriber() }
        for provider in providers {
            let status = await LocalSpeech.probe(provider, port: provider.defaultPort)
            try expect(status == .connected, "Cannot verify \(provider.label)")
            if let other = providers.first(where: { $0 != provider }) {
                let mismatch = await LocalSpeech.probe(provider, port: other.defaultPort)
                try expect(mismatch == .unexpectedResponse, "Wrong service identity for \(provider.label)")
            }
        }
        if providers.contains(.voicebox) {
            let cache = try await VoiceboxModelService(port: LocalSpeechProvider.voicebox.defaultPort).cacheDirectory()
            try expect(cache.path == root.appendingPathComponent("models").path, "Unexpected Voicebox model folder")
        }

        var readings = [(LocalSpeechProvider, LocalSpeechModel, LocalSpeechVoice)]()
        for provider in providers {
            let library = LocalModelLibrary(helper: URL(filePath: "Resources/mlx-model-cache.py"), provider: provider)
            let id = provider == .mlxAudio ? LocalSpeechModel.qwenID : LocalSpeechModel.voiceboxQwen.id
            library.applyConnection(.connected)
            try await library.ensureCatalog(for: id)
            try expect(library.operation == nil && library.failure == nil, "Failed to load \(provider.label) catalog")
            print("PASS \(provider.label) TLS, catalog count \(library.installed.count)")
            guard speech != "0" else { continue }
            let speaker = japanese ? "ono_anna" : "serena"
            let preset = provider == .mlxAudio ? speaker : "qwen_custom_voice:\(speaker)"
            guard let model = library.model(id), library.repository(for: id) == LocalSpeechModel.qwenID,
                  let voice = model.voices.first(where: { $0.id.lowercased() == preset }) else {
                throw ReadError("Missing isolated Qwen model or \(speaker) voice")
            }
            if japanese {
                let language = VoiceLanguage(voice.language ?? "", modelKind: model.kind)
                try expect(language?.identifier == "ja", "Expected a Japanese Qwen preset")
            }
            try await library.waitForVoicebox(modelID: id)
            readings.append((provider, model, voice))
        }
        for (provider, model, voice) in readings {
            let client = LocalSpeech(provider: provider, port: provider.defaultPort, model: model)
            defer { client.close() }
            let start = ContinuousClock.now
            try await client.start(voice: voice.id)
            print("\(provider.label) probe \(start.duration(to: .now))")
            var samples = japanese ? japaneseSamples : Array(repeating: "今天早上，蓝色的邮车经过安静的河岸。", count: 2)
            if sentences { samples.append(extraSentenceSample) }
            for (index, sample) in samples.enumerated() {
                var audio = PairedAudio()
                var packets = [JapaneseTimingChecks.Packet]()
                var playback = JapaneseSentenceChecks.Playback()
                var energy = SpeechPauses(onsetWindows: 2)
                var detected: Double?
                let probe = sentences ? JapaneseSentenceChecks(sample, ranges: SentenceRanges(text: sample).ranges) : nil
                let (stream, feed) = AsyncStream<Data>.makeStream()
                let sent = ContinuousClock.now
                async let trace = probe?.listen(stream, sent: sent)
                defer { feed.finish() }
                try await client.speak(sample) { pcm in
                    let now = ContinuousClock.now
                    let arrival = sent.duration(to: now) / .seconds(1)
                    try audio.append(pcm)
                    if timing || sentences { packets.append((now, pcm)) }
                    if sentences {
                        feed.yield(pcm)
                        playback.append(bytes: audio.samples * 2, at: arrival)
                        if detected == nil, audio.onset != nil { detected = sent.duration(to: .now) / .seconds(1) }
                        if !energy.reachedSpeech { _ = energy.append(pcm) }
                    }
                    if audio.packets == 1 { print("first packet \(arrival) seconds") }
                }
                let finished = ContinuousClock.now
                feed.finish()
                try expect(audio.valid, "Expected streamed, non-silent paired speech")
                if japanese {
                    print("Ono Anna: \(audio.activeWindows * 20) ms active, \(audio.longestQuiet * 20) ms longest quiet interval")
                    try expect(audio.validJapaneseSample, "Insufficient sustained audio for a multi-sentence sample")
                }
                print("PASS \(provider.label) \(index + 1), \(audio.packets) packets, \(audio.samples * 2) bytes, \(audio.seconds)s audio in \(sent.duration(to: finished))")
                if timing { try await JapaneseTimingChecks.measure(sample, packets: packets, finished: finished) }
                if let probe, let result = try await trace {
                    playback.append(bytes: audio.samples * 2, at: sent.duration(to: finished) / .seconds(1), sealed: true)
                    guard let onset = audio.onset else { throw ReadError("Missing Japanese speech onset") }
                    print("first energy onset", energy.reachedSpeech ? String(energy.leadingSilence) : "missing")
                    print("sustained quiet intervals", audio.pauses)
                    let signal = JapaneseSentenceChecks.Signal(onset: onset, energy: energy.reachedSpeech ? energy.leadingSilence : nil,
                        quiet: audio.pauses, completed: JapaneseSentenceChecks.resumptions(audio.completedPauses, packets: packets))
                    try probe.report(result, playback: playback, duration: audio.seconds, signal: signal, detected: detected)
                    // Alternate order to avoid giving one arm all the warm starts.
                    let earlyFirst = index.isMultiple(of: 2) == (provider == .voicebox)
                    for early in [earlyFirst, !earlyFirst] {
                        try await probe.replay(packets, sent: sent, finished: finished, early: early,
                                               cuts: audio.cuts, signal: signal)
                    }
                }
            }
        }
    }

    @MainActor
    private static func checkReadingBasics() async throws {
        try checkAppLanguage()
        try await checkAppUpdates()
        try checkAccessibleFootnotes()
        try checkAlignedFootnotes()
        try checkAlignedLinkSpaces()
        try checkDirectSelection()
        try checkWordHighlights()
        try checkMandarinHomophoneHighlights()
        try checkMixedRanges()
        try LocalSpeechTimingChecks.checkMerge()
        try LocalSpeechTimingChecks.checkFastOpening()
        try checkSpeechPauseTiming()
        try checkReflowedWordRanges()
        try await checkBraveTextLayout()
        try checkWrappedWordBounds()
        try checkSentenceHighlights()
        try checkJapaneseSentences()
        try checkJapaneseSentenceTiming()
        try checkSentenceWashBounds()
        try checkSegmentation()
        try checkResponses()
        try await RealtimeChecks.check()
        print("PASS Realtime latency, configuration and isolation")
        try checkMLXModelQueries()
        try checkVoiceLanguages()
        try checkLocalWave()
        try checkPairedAudio()
        try await checkLimits()
    }

    @MainActor
    private static func checkOfflineAudio() throws {
        let engine = AVAudioEngine()
        let player = SpeechPlayer(engine: engine)
        defer { player.stop() }
        try expect(engine.isInManualRenderingMode && engine.manualRenderingMode == .offline,
                   "Local checks require audio rendering without an output device")
        try player.append(Data(repeating: 0, count: 4_800))
        try player.seal()
        guard let buffer = AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: 2_400) else {
            throw ReadError("Could not allocate the offline test buffer")
        }
        let status = try engine.renderOffline(buffer.frameCapacity, to: buffer)
        try expect(status == .success && buffer.frameLength == buffer.frameCapacity,
                   "The offline engine did not render the complete buffer")
        print("PASS local audio renders without a system output device")
    }

    static func expect(_ condition: Bool, _ problem: String) throws {
        guard condition else { throw ReadError("\(problem)") }
    }

    static func checkMLXModelQueries() throws {
        let repo = "mlx-community/Kokoro-82M-bf16"
        for entry in [repo, "https://huggingface.co/\(repo)", "huggingface.co/\(repo)/tree/main?show=files"] {
            let query = try LocalModelQuery(entry)
            try expect(query == .repository(repo), "A model link did not resolve to its repository")
        }
        for suffix in ["/tree/v2", "/tree/" + String(repeating: "a", count: 40),
                       "/blob/main/config.json", "/resolve/main/file", "?revision=other", "/tree/main/extra"] {
            let url = "https://huggingface.co/\(repo)" + suffix
            try expect((try? LocalModelQuery(url)) == nil, "A version or file link silently selected the default model")
        }
        let name = try LocalModelQuery("  Kokoro 82M  ")
        try expect(name == .search("Kokoro 82M"), "A model name was not preserved for search")
        for entry in ["https://example.com/\(repo)", "https://huggingface.co/datasets/\(repo)"] {
            try expect((try? LocalModelQuery(entry)) == nil, "A non-model URL was accepted")
        }
        print("PASS MLX model lookup routes names, IDs and model links without accepting other sites")
    }

    static func checkVoiceLanguages() throws {
        let mlxVoice = LocalSpeechVoice(id: "serena", language: "chinese")
        let japanese = LocalSpeechVoice(id: "qwen_custom_voice:Ono_Anna", language: "ja", serviceName: "Ono Anna")
        let unlabeled = LocalSpeechVoice(id: "vivian", language: nil)
        let unknown = LocalSpeechVoice(id: "Unknown", language: "und")
        let qwen = LocalSpeechModel(id: "qwen-test", kind: "qwen_custom_voice", bytes: 0,
                                    voices: [mlxVoice, japanese, unlabeled, unknown])

        try expect(qwen.voiceLabel(mlxVoice, in: .english) == "Serena (Recommended for Chinese)" &&
                   qwen.voiceLabel(japanese, in: .english) == "Ono Anna (Recommended for Japanese)",
                   "Recommended voice languages were not read from both catalog formats")
        try expect(qwen.voiceLabel(unlabeled, in: .english) == "Vivian" &&
                   qwen.voiceLabel(unknown, in: .english) == "Unknown" &&
                   VoiceLanguage("root", modelKind: "kokoro") == nil &&
                   VoiceLanguage("a", modelKind: "qwen_custom_voice") == nil,
                   "A voice acquired a language label without declared metadata")
        try expect(qwen.voiceLanguages.languages.map(\.identifier) == ["zh", "ja"] &&
                   qwen.previewText(for: japanese).hasPrefix("こんにちは"),
                   "The known languages or the Japanese preview were lost")

        let french = LocalSpeechVoice(id: "ff_siwis", language: "f", serviceName: "Siwis")
        let alphaJA = LocalSpeechVoice(id: "kokoro:jf_alpha", language: "ja", serviceName: "Alpha")
        let alphaHI = LocalSpeechVoice(id: "kokoro:hf_alpha", language: "hi", serviceName: "Alpha")
        let kokoro = LocalSpeechModel(id: "kokoro-test", kind: "kokoro", bytes: 0, voices: [french, alphaJA, alphaHI])
        try expect(kokoro.voiceLabel(french, in: .english) == "Siwis (French)" &&
                   kokoro.voiceLabel(alphaJA, in: .english) == "Alpha (Japanese)" &&
                   kokoro.voiceLabel(alphaHI, in: .english) == "Alpha (Hindi)" &&
                   kokoro.previewText(for: french).hasPrefix("Bonjour") &&
                   kokoro.previewText(for: alphaHI).hasPrefix("नमस्ते"),
                   "Voice names or samples did not distinguish Kokoro's languages")

        let checked = try JSONDecoder().decode(LocalModelLibrary.Inspection.self, from: Data("""
            {"id":"example/model","bytes":2048,"voiceLanguages":{"kind":"kokoro","codes":["a","en-US","j","auto"]}}
            """.utf8))
        try expect(checked.voiceLanguages?.languages.map(\.identifier) == ["en-US", "ja"],
                   "Download inspection did not deduplicate verified language codes")
        print("PASS known voice languages, matching preview text and download language summaries")
    }

    static func checkLimits() async throws {
        var bytes = AsyncStream<UInt8>.makeStream()
        bytes.continuation.yield(65)
        bytes.continuation.finish()
        let one = try await LocalInput.read(bytes.stream, limit: 1)
        try expect(one == Data([65]), "A reply at the limit was refused")
        bytes = AsyncStream<UInt8>.makeStream()
        for v: UInt8 in [65,66] { bytes.continuation.yield(v) }
        bytes.continuation.finish()
        do {
            _ = try await LocalInput.read(bytes.stream, limit: 1)
            throw ReadError("An oversized reply was accepted")
        } catch LocalSpeechError.invalidResponse {}
        var line = LocalInput.Line(limit: 1)
        _ = try line.append(65)
        do {
            _ = try line.append(66)
            throw ReadError("An unterminated progress line exceeded its limit")
        } catch LocalSpeechError.invalidResponse {}
        try expect(WordHighlightOrigin.valid(location: 2, length: 2)
            && !WordHighlightOrigin.valid(location: Int.max, length: 1)
            && !WordHighlightOrigin.valid(location: -1, length: 1)
            && !WordHighlightOrigin.valid(location: 0, length: -1), "Unsafe AX range")
        print("PASS bounded reply, progress line and accessibility offsets")

        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let held = try Recording(root: root)
        let abandoned = root.appendingPathComponent("ReadText-\(UUID())")
        try files.createDirectory(at: abandoned, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let saved = root.appendingPathComponent("saved.mp3")
        try Data([7]).write(to: saved)
        try Data().write(to: abandoned.appendingPathComponent(".inuse"))
        try Data().write(to: abandoned.appendingPathComponent("speech.pcm"))
        let link = root.appendingPathComponent("ReadText-\(UUID())")
        try files.createSymbolicLink(at: link, withDestinationURL: root)
        let unfamiliar = root.appendingPathComponent("ReadText-\(UUID())")
        try files.createDirectory(at: unfamiliar, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        for item in [".inuse", "speech.pcm", "other"] {
            try Data().write(to: unfamiliar.appendingPathComponent(item))
        }
        Recording.reclaim(in: root)
        try expect(files.fileExists(atPath: unfamiliar.appendingPathComponent("speech.pcm").path),
                   "Files in an unrecognized cache layout were removed")
        try expect(files.fileExists(atPath: held.url.path) && files.fileExists(atPath: saved.path)
            && !files.fileExists(atPath: abandoned.path) && files.fileExists(atPath: link.path),
            "Reclaiming an interrupted recording affected other files or an active recording")
        try expect(Recording.canWrite(1, available: Recording.reserve + 1)
            && !Recording.canWrite(2, available: Recording.reserve + 1), "Low disk space was ignored")
        print("PASS interrupted cache reclamation, held recording and disk reserve")
    }

    static func wave(rate: UInt32, channels: UInt16, pcm: Data) -> Data {
        var data = Data("RIFF".utf8)
        func appendInteger<T: FixedWidthInteger>(_ integer: T) {
            var value = integer.littleEndian
            withUnsafeBytes(of: &value) { data.append(contentsOf: $0) }
        }
        appendInteger(UInt32(36 + pcm.count))
        data.append(Data("WAVEfmt ".utf8))
        appendInteger(UInt32(16))
        appendInteger(UInt16(1))
        appendInteger(channels)
        appendInteger(rate)
        appendInteger(rate * UInt32(channels) * 2)
        appendInteger(channels * 2)
        appendInteger(UInt16(16))
        data.append(Data("data".utf8))
        appendInteger(UInt32(pcm.count))
        data.append(pcm)
        return data
    }

    // LocalWave supplies 24 kHz mono Int16. Measure variation in 20 ms windows
    // across packet boundaries so a DC offset or a single pop can't pass.
    private struct PairedAudio {
        private let window = Int(SpeechPlayer.sampleRate / 50)
        private var sum = 0.0
        private var squares = 0.0
        private var peak = 0.0
        private var sustained = 0
        private(set) var onset: Double?
        private var quietStart: Double?
        private(set) var completedPauses = [Range<Double>]()
        private(set) var cuts = [JapaneseSentenceChecks.Cut]()
        var pauses: [Range<Double>] {
            guard let quietStart else { return completedPauses }
            return completedPauses + [quietStart..<seconds]
        }
        private(set) var activeWindows = 0
        private var quiet = 0
        private(set) var longestQuiet = 0
        private(set) var samples = 0
        private(set) var packets = 0
        var seconds: Double { Double(samples) / SpeechPlayer.sampleRate }
        var valid: Bool { packets > 1 && seconds > 0.2 && activeWindows >= 5 }
        // Conservative signal floor for these fixed multi-sentence fixtures only.
        // Two active seconds, covering at least a third of the received audio.
        var validJapaneseSample: Bool {
            valid && activeWindows >= 100 && activeWindows * window * 3 >= samples
        }

        mutating func append(_ pcm: Data) throws {
            guard !pcm.isEmpty, pcm.count.isMultiple(of: 2) else { throw LocalSpeechError.invalidAudio }
            packets += 1
            var pendingCut: Int?
            pcm.withUnsafeBytes { bytes in
                for offset in stride(from: 0, to: bytes.count, by: 2) {
                    let raw = bytes.loadUnaligned(fromByteOffset: offset, as: Int16.self)
                    let sample = Double(Int16(littleEndian: raw)) / 32768
                    sum += sample
                    squares += sample * sample
                    peak = max(peak, abs(sample))
                    samples += 1
                    if samples.isMultiple(of: window) {
                        let mean = sum / Double(window)
                        // A single loud click in every window can exceed the absolute
                        // threshold. Require variation above 10% of the peak too.
                        let variance = squares / Double(window) - mean * mean
                        if variance > max(0.001 * 0.001, 0.01 * peak * peak) {
                            pendingCut = nil
                            activeWindows += 1
                            quiet = 0
                            sustained += 1
                            if sustained == 2 {
                                let start = Double(samples - 2 * window) / SpeechPlayer.sampleRate
                                if onset == nil { onset = start }
                                if let quietStart {
                                    completedPauses.append(quietStart..<start)
                                    self.quietStart = nil
                                }
                            }
                        } else {
                            sustained = 0
                            quiet += 1
                            if quiet == 18, onset != nil, quietStart == nil {
                                quietStart = Double(samples - quiet * window) / SpeechPlayer.sampleRate
                                // The cut is 100 ms into silence, only knowable after 360 ms.
                                pendingCut = samples - (quiet - 5) * window
                            }
                            longestQuiet = max(longestQuiet, quiet)
                        }
                        sum = 0
                        squares = 0
                        peak = 0
                    }
                }
            }
            // Recognition receives the entire packet before the request. A
            // resumption in this packet has already ended the opportunity.
            if let pendingCut { cuts.append(.init(packet: packets, frame: pendingCut)) }
        }
    }

    // Simulated anchors test original UTF-16 ranges and seeking, not Japanese transcription.
    private static func checkJapaneseSentences() throws {
        let first = "朝の光🌅が揺れます。"
        let text = first + "一羽の白鷺が飛びます。"
        let source = text as NSString
        let second = first.utf16.count
        let firstRange = NSRange(location: 0, length: second)
        let secondRange = NSRange(location: second, length: source.length - second)
        // Supply the boundary so CI doesn't depend on a specific tokenizer revision.
        let sentences = SentenceRanges(text: text, paragraphEnds: [second])
        try expect(sentences.ranges == [firstRange, secondRange], "Japanese original ranges changed")
        let anchors = [TimedWord(range: source.range(of: "朝"), start: 0.2, end: 0.4),
                       TimedWord(range: source.range(of: "一羽"), start: 3, end: 3.4)]
        func sentence(_ time: Double, keeping previous: NSRange? = nil) -> NSRange? {
            sentences.sentence(at: time, segments: [(0, 0)], words: [0: anchors], keeping: previous)
        }
        try expect(sentence(0.1) == nil && sentence(0.2) == firstRange && sentence(2.9, keeping: firstRange) == firstRange &&
                   sentence(3, keeping: firstRange) == secondRange && sentence(1) == firstRange,
                   "Japanese sentence switch failed with simulated timings")
        var availability = JapaneseTimingChecks.Availability()
        let revised = TimedWord(range: anchors[0].range, start: 0.25, end: 0.4)
        availability.update(anchors, at: 1)
        availability.update([revised, anchors[1]], at: 2)
        try expect(availability.since(anchors[0]) == nil && availability.since(revised) == 2 &&
                   availability.since(anchors[1]) == 1, "Changed timing retained a stale arrival time")
        availability.update([], at: 3)
        availability.update([revised], at: 4)
        try expect(availability.since(revised) == 4, "Withdrawn timing was counted as continuously available")
        let firstRun = SpeechWordRun(text: "朝", start: 0, end: 0.4)
        let lastRun = SpeechWordRun(text: "です", start: 0.4, end: 1)
        try expect(JapaneseTimingChecks.validTimeline([firstRun, lastRun], duration: 1),
                   "Valid adjacent Japanese timestamps were rejected")
        for (start, end) in [(-0.1, 0.2), (0.3, 0.5), (0.5, 0.5), (0.8, 0.6), (0.5, 1.1), (.nan, 1), (0.5, .infinity)] {
            let bad = SpeechWordRun(text: "日", start: start, end: end)
            try expect(!JapaneseTimingChecks.validTimeline([firstRun, bad], duration: 1),
                       "An invalid Japanese time range passed alongside a valid word")
        }
        let punctuation = SpeechWordRun(text: "。", start: 0, end: 0.1)
        try expect(!JapaneseTimingChecks.validTimeline([punctuation], duration: 1), "Punctuation passed as timed speech")
        for sample in japaneseSamples {
            let parts = ReadingText.segments(sample, limit: 20)
            try expect(parts.count > 1 && parts.joined().utf16.elementsEqual(sample.utf16), "Japanese passage changed")
        }
        print("PASS Japanese UTF-16 sentence ranges, simulated anchors and segmentation")
    }

    private static func checkJapaneseSentenceTiming() throws {
        typealias Probe = JapaneseSentenceChecks
        func probe(_ parts: String...) -> Probe {
            var offset = 0
            let ranges = parts.map { part in
                defer { offset += part.utf16.count }
                return NSRange(location: offset, length: part.utf16.count)
            }
            return Probe(parts.joined(), ranges: ranges)
        }
        func runs(_ pieces: String...) -> [SpeechWordRun] {
            pieces.enumerated().map { SpeechWordRun(text: $1, start: Double($0), end: Double($0 + 1)) }
        }
        let date = probe("🌸今日は15日です。", "「午前９時」からMacで試します。")
        let spoken = runs("今日は日です。", "午", "前", "9", "時からマックで試します")
        let next = Probe.Head(range: date.ranges[1], start: 1)
        try expect(date.following(spoken, duration: 5) == [next] &&
                   date.opening(offset: 2, time: 1) == nil && date.opening(offset: next.range.location, time: 1) == next,
                   "Lost a quoted Japanese sentence, width variant or UTF-16 segment boundary")
        let early = Probe.Head(range: date.ranges[0], start: 1.2)
        let delayed = [SpeechWordRun(text: "今", start: 2.7, end: 3)]
        try expect(date.timingConflict(early, runs: delayed, quiet: []) &&
                   date.timingConflict(next, runs: spoken, quiet: [0.9..<1.5]) &&
                   date.timingConflict(next, runs: spoken, quiet: [0.9..<2]) &&
                   date.timingConflict(next, runs: spoken, quiet: [0.9..<2.1]) &&
                   !date.timingConflict(next, runs: spoken, quiet: [0.5..<1, 2..<2.4]),
                   "Counted an early sound or a pause inside a timestamp as an accurate start")
        let first = Probe.Head(range: date.ranges[0], start: 0.55)
        try expect(!date.timingConflict(first, runs: [.init(text: "今日は", start: 0.4, end: 1)], quiet: []) &&
                   date.timingConflict(first, runs: [.init(text: "今日は", start: 0.39, end: 1)], quiet: []) &&
                   date.timingConflict(first, runs: [.init(text: "午前9時", start: 0.55, end: 1)], quiet: []),
                   "Lost the inclusive 150 ms tolerance or accepted the wrong opening text")
        let gap = [SpeechWordRun(text: "今日は日です", start: 0, end: 0.3),
                   SpeechWordRun(text: "。", start: 0.3, end: 1), spoken[1]]
        try expect(date.timingConflict(next, runs: gap, quiet: [0.3..<0.8]) &&
                   !date.timingConflict(next, runs: gap, quiet: [0.3..<0.9]),
                   "Missed a late timestamp after sustained speech resumed between words")
        let repeated = probe("今日は晴れです。", "今日は雨です。", "今日は雪です。")
        try expect(repeated.following(runs("今日は晴れです", "今日は雨です", "今日は雪です"), duration: 3)
            .map(\.start) == [1, 2], "Shared Japanese prefixes did not extend to unique text")
        let identical = probe("同じです。", "同じです。")
        try expect(identical.following(runs("同じです", "同じです"), duration: 2).isEmpty &&
                   repeated.following(runs("今日は晴れです", "今日は雪です"), duration: 2).isEmpty &&
                   repeated.following(runs("です", "今日は雨です"), duration: 2).isEmpty &&
                   repeated.following(runs("今日は晴れです", "今日は雪です", "今日は雨です"), duration: 3).isEmpty &&
                   repeated.following(runs("今日は晴れです", "今日は雪です", "今日は雨です", "今日は雪です"), duration: 4).isEmpty,
                   "Jumped over a missing Japanese sentence or guessed between duplicates")
        let bird = probe("揺れています。", "一羽の白鷺が翼を広げます。")
        let kana = probe("朝です。", "がんばろう。")
        let unvoiced = probe("明日です。", "かんじます。")
        try expect(bird.following(runs("揺れています", "湿母の白が翼を広げます"), duration: 2).isEmpty &&
                   unvoiced.following(runs("明日です", "か", "\u{3099}んじます"), duration: 3).isEmpty &&
                   kana.following(runs("朝です", "かんばろう"), duration: 2).isEmpty,
                   "Matched a damaged sentence head or discarded kana voicing")
        try expect(date.following(runs("今日は日です午", "前9時"), duration: 2).isEmpty &&
                   date.following(runs("今日は日です", "9時30分"), duration: 2).isEmpty &&
                   date.following(runs("今日は日です", "午前9時と再び", "午前9時"), duration: 3).isEmpty &&
                   date.following(runs("日", "で", "し"), duration: 3).isEmpty,
                   "Inferred a head inside a run or from ambiguous repeated characters")

        var playback = Probe.Playback()
        playback.append(bytes: 2400, at: 0.1)
        playback.append(bytes: 24000, at: 0.5)
        playback.append(bytes: 98400, at: 1.5)
        try expect(playback.expired(at: 4, end: nil) == nil, "A temporary stall ended an unsealed stream")
        playback.append(bytes: 98400, at: 4, sealed: true)
        try expect(playback.due(0) == 0.5 && playback.due(0.25) == 0.75 && playback.due(1) == 2 &&
                   playback.due(2) == 4, "A partial packet, stall or unsealed tail advanced the simulated playhead")
        try expect(playback.expired(at: 2, end: 1) == true && playback.expired(at: 1.9, end: 1) == false &&
                   playback.expired(at: 4, end: nil) == nil && playback.expired(at: 4.1, end: nil) == true,
                   "Guessed a missing boundary or accepted a result after playback ended")
        var evidence = Probe.Evidence(onset: 0.25)
        func observe(_ at: Double, _ heads: [Probe.Head], final: Bool = false) {
            evidence.observe(.init(at: at, heads: heads, end: 2, final: final), playback: playback)
        }
        observe(0.8, [next])
        observe(1.6, [next])
        try expect(evidence.ready.isEmpty, "Counted a result before its audio arrived")
        observe(1.8, [next])
        try expect(evidence.ready.first?.at == 1.8, "Backdated a provisional Japanese match")
        observe(1.9, [])
        try expect(evidence.ready.isEmpty && evidence.withdrawn.isEmpty, "Displayed a withdrawn future match")
        observe(1.92, [next])
        observe(1.95, [next])
        observe(2, [])
        try expect(evidence.withdrawn == [next.range], "Lost a withdrawal exactly at the playback deadline")
        observe(2.1, [next])
        observe(2.2, [next])
        observe(2.3, [.init(range: next.range, start: 1.2)], final: true)
        try expect(evidence.ready.first?.at == 2.3 && evidence.withdrawn == [next.range],
                   "Corrected timings concealed an earlier possible wrong highlight")
        observe(2.4, [.init(range: next.range, start: 0.1)], final: true)
        try expect(evidence.ready.isEmpty, "A later sentence appeared before the PCM onset")
        evidence = Probe.Evidence(onset: 0.25)
        observe(1.6, [], final: true)
        observe(1.7, [next])
        try expect(evidence.ready.isEmpty, "Finalizing the previous sentence confirmed the next one")
        observe(1.8, [next], final: true)
        try expect(evidence.ready.first?.at == 1.8, "Backdated a split final result")
        let trace = Probe.Trace(updates: [
            .init(at: 1.6, heads: [], end: 1, final: true),
            .init(at: 1.7, heads: [next], end: 2, final: false),
            .init(at: 1.8, heads: [next], end: 2, final: false),
            .init(at: 2.1, heads: [next], end: 2, final: true)
        ])
        try expect(trace.confirmation(of: next, since: 1.8, playback: playback) == 2.1,
                   "Counted stable provisional timing as a final confirmation")
        // Reconstruct an early ASR start inside a pause. The second voiced
        // window arrives in a separate packet, after the text confirmation.
        var arrival = Probe.Playback()
        arrival.append(bytes: 72_960, at: 0.8)
        func suggestion(_ quiet: [Range<Double>], at: Double = 0.9) -> (start: Double, ready: Double)? {
            Probe.correction(for: next, in: spoken, completed: quiet.map { ($0, $0.upperBound) },
                             finalized: at, playback: arrival)
        }
        try expect(suggestion([0.9..<1.5]) == nil, "Used a future packet for pause recovery")
        arrival.append(bytes: 73_920, at: 1.2)
        func checked(_ energy: Double?) -> Double? {
            Probe.correction(for: next, in: spoken, completed: [(0.9..<1.5, energy)],
                             finalized: 0.9, playback: arrival)?.ready
        }
        try expect(checked(1.52) == nil, "Backdated the independent energy check")
        arrival.append(bytes: 96_000, at: 1.7)
        try expect(checked(1.52) == 1.7 && checked(1.65) == 1.7 && checked(1.66) == nil && checked(nil) == nil,
                   "Ignored a missing or inconsistent resumption")
        let correction = suggestion([0.9..<1.5])
        try expect(correction?.start == 1.5 && correction?.ready == 1.2 &&
                   suggestion([0.9..<1.5], at: 2.2)?.ready == 2.2 && next.start == 1,
                   "Backdated a correction or overwrote the raw timestamp")
        try expect(suggestion([0.7..<1.15]) == nil && suggestion([0.9..<1.6]) != nil &&
                   suggestion([0.9..<1.62]) == nil && suggestion([1.1..<1.55]) == nil &&
                   suggestion([0.9..<2]) == nil && suggestion([0.9..<1.3, 1.4..<1.9]) == nil &&
                   suggestion([0.95..<1.2]) == nil && suggestion([]) == nil,
                   "Accepted an ambiguous, short, unrelated or out-of-bounds pause")
        var short = spoken
        short[1] = .init(text: "午", start: 1, end: 1.53)
        try expect(Probe.correction(for: next, in: short, completed: [(0.9..<1.5, 1.5)],
                                    finalized: 1.8, playback: arrival) == nil,
                   "Borrowed the next run's audio to corroborate a sentence head")
        let quiet = 0.9..<1.5
        let signal = Probe.Signal(onset: 0.88, energy: 1.16, quiet: [quiet], completed: [(quiet, nil)])
        try expect(signal.uncertain(first, opening: true, runs: spoken) &&
                   signal.uncertain(next, opening: false, runs: spoken) &&
                   Probe.Signal.agrees(0.88, 1.03) && !Probe.Signal.agrees(0.88, nil),
                   "Ignored inconsistent opening detectors or an unverified resumption")
        let cut = Probe.Cut(packet: 1, frame: 24_000)
        try expect(cut.phase(received: 1.5, completed: signal.completed) == "quiet" &&
                   cut.phase(received: 1.51, completed: signal.completed) == "resumed" &&
                   cut.phase(received: 1.5, completed: []) == "open",
                   "Attributed a queued request or trailing silence to a mid-stream pause")
        print("PASS Japanese sentence heads, repeated text, streaming revisions and simulated playback")
    }

    private static func checkPairedAudio() throws {
        func valid(_ chunks: [Data]) throws -> Bool {
            var audio = PairedAudio()
            for chunk in chunks { try audio.append(chunk) }
            return audio.valid
        }
        let silence = Data(repeating: 0, count: 6_000)
        let dc = Data(repeating: 0x40, count: 6_000)
        let quiet = Data((0..<3_000).flatMap { _ in [UInt8(1), 0, 255, 255] })
        let tone = Data((0..<6_000).flatMap { i in i % 120 < 60 ? [UInt8(0), 16] : [0, 240] })
        var click = silence
        click[1] = 0x80
        for chunks in [[silence, silence], [dc, dc], [quiet, quiet], [silence, click], [tone],
                       [tone.prefix(4_800), tone.suffix(4_800)]] {
            try expect(try !valid(chunks), "Accepted silent, short or single-packet speech")
        }
        // Even when every packet is smaller than one analysis window.
        let pieces = stride(from: 0, to: tone.count, by: 300).map { tone[$0..<$0 + 300] }
        try expect(try valid([silence] + pieces), "Rejected speech across packet boundaries")
        var measured = PairedAudio()
        for chunk in pieces + [silence, silence] + pieces { try measured.append(chunk) }
        try expect(measured.longestQuiet == 12 && measured.activeWindows == 25, "Lost a quiet interval across packets")
        try expect(!measured.validJapaneseSample, "Short burst passed as a full Japanese sample")
        for _ in 0..<6 {
            for chunk in pieces { try measured.append(chunk) }
        }
        try expect(measured.validJapaneseSample, "Sustained multi-packet signal was rejected")
        try measured.append(Data(repeating: 0, count: 5 * 48_000))
        try expect(!measured.validJapaneseSample, "Mostly silent Japanese stream passed")
        var impulse = Data(repeating: 0, count: 960)
        impulse[1] = 120
        var clicks = PairedAudio()
        for _ in 0..<100 { try clicks.append(impulse) }
        try expect(!clicks.validJapaneseSample, "Repeated clicks passed as sustained signal")
        try clicks.append(dc)
        try clicks.append(silence)
        try expect(clicks.onset == nil, "Clicks or DC triggered a sentence opening")
        var opening = PairedAudio()
        try opening.append(Data(count: 48_000))
        try opening.append(tone.prefix(1500))
        try expect(opening.onset == nil, "Accepted one active window as a sentence opening")
        try opening.append(tone.dropFirst(1500))
        try expect(opening.onset == 1, "Lost the first voiced window across packets")
        try opening.append(Data(count: 24_480))
        try opening.append(tone.prefix(960))
        try expect(opening.pauses == [1.26..<1.78], "A single window was counted as resumed speech")
        try expect(opening.completedPauses.isEmpty && opening.cuts.count == 1 &&
                   opening.cuts.first?.packet == 4 && opening.cuts.first?.frame == 32_640,
                   "Open quiet produced a resumption or an incorrect early cut")
        try opening.append(tone.dropFirst(960))
        try expect(opening.completedPauses == [1.26..<1.76] && opening.onset == 1 && opening.cuts.count == 1,
                   "Lost a pause or replaced the first onset")
        // Finish the tone's half window, then stop one sample short of 360 ms.
        try opening.append(Data(count: 480 + 18 * 960 - 2))
        try expect(opening.cuts.count == 1, "Requested finalization before 360 ms of quiet")
        try opening.append(Data(count: 2))
        try expect(opening.cuts.count == 2 && opening.cuts.last?.packet == 8 && opening.completedPauses.count == 1,
                   "Missed a second pause at the packet boundary or inferred a trailing resumption")
        var combined = PairedAudio()
        try combined.append(tone.prefix(1_920))
        try combined.append(Data(count: 18 * 960) + tone.prefix(1_920))
        try expect(combined.completedPauses.count == 1 && combined.cuts.isEmpty,
                   "Requested early finalization after the same packet already resumed speech")
        print("PASS paired audio rejects silence, DC, low-level noise, clicks and short or unstreamed output")
    }

    static func checkLocalWave() throws {
        let mono = Data([0x04, 0x08, 0x04, 0x08])
        let decoded = try LocalWave.pcm(wave(rate: 24_000, channels: 1, pcm: mono))
        try expect(decoded == mono, "The existing 24 kHz local audio changed")
        do {
            _ = try LocalWave.pcm(wave(rate: 24_000, channels: 1, pcm: mono), remaining: 3)
            throw ReadError("A cumulative PCM overrun was accepted")
        } catch LocalSpeechError.invalidAudio {}
        let stereo = Data(repeating: 0x10, count: 48_000 * 4 / 10)
        let converted = try LocalWave.pcm(wave(rate: 48_000, channels: 2, pcm: stereo))
        try expect(abs(converted.count - 4_800) <= 4 && converted.contains { $0 != 0 },
                   "48 kHz stereo audio did not reach the playback format")
        print("PASS local audio preserves native PCM and converts other sample rates")
    }

    @MainActor
    static func checkWordHighlights() throws {
        let prefix = "📖 Frontier"
        let original = prefix + "earlier controls2. 2 stays."
        let boundary = Selection.LinkSpaceEvidence(prefix: prefix, suffix: "earlier controls2. 2 stays.",
                                                   nextValue: " earlier controls")
        let selection = Selection.correctedPassage(from: original, linkSpaces: [boundary],
                                                    markedFootnotes: [NSRange(location: "📖 Frontierearlier controls".utf16.count, length: 1)])
        try expect(selection.text == "📖 Frontier earlier controls. 2 stays.", "Highlighter altered the spoken text")
        let originalString = original as NSString
        let spokenString = selection.text as NSString
        for word in ["Frontier", "earlier", "controls", "2 stays"] {
            let range = selection.originalRange(for: spokenString.range(of: word))
            try expect(range.map { originalString.substring(with: $0) } == word,
                       "Highlighter mapping drifted at a text correction")
        }
        try expect(selection.originalRange(for: spokenString.range(of: "Frontier earlier")) == nil,
                   "A span that includes an inserted character was treated as contiguous original text")

        func run(_ word: String, _ start: Double, _ duration: Double) -> SpeechWordRun {
            SpeechWordRun(text: word, start: start, end: start + duration)
        }
        let en = WordMatcher(text: "Frontier earlier controls.", locale: Locale(identifier: "en-US"))
        let marks = en.match([run("Frontier", 0.1, 0.4), run("earlier", 0.5, 0.3),
                              run("two", 0.8, 0.1), run("controls.", 0.9, 0.4)])
        try expect(marks.count == 3 && marks.last?.range == NSRange(location: 17, length: 8),
                   "An unverified spoken word displaced the original words")
        try expect(marks.word(at: 0.7)?.range == NSRange(location: 9, length: 7) && marks.word(at: 0.8) == nil,
                   "Seeking landed at an adjacent word or an unconfirmed gap")
        try expect(marks.word(at: 0.11) == marks.first, "Replay did not use the first word on the same timeline")
        try expect(marks.word(at: 0.85, holdingPrevious: true) == marks[1],
                   "Pausing in a gap lost the last aligned word")
        try expect(marks.word(at: 0.08, holdingPrevious: true) == nil,
                   "A seek before the first word reused a highlight from later in the recording")

        let zh = WordMatcher(text: "河岸散步。", locale: Locale(identifier: "zh-CN"))
        let chars = [run("河", 0, 0.15), run("岸", 0.15, 0.18), run("散", 0.34, 0.13), run("步", 0.47, 0.15)]
        let words = zh.match(chars)
        let grouped = zh.match([run("河岸散步", 0.2, 0.8)])
        try expect(grouped.map(\.range) == [NSRange(location: 0, length: 2), NSRange(location: 2, length: 2)] &&
                   grouped.first?.start == 0.2 && grouped.last?.end == 1,
                   "One confirmed phrase lost both original words")
        try expect(zh.match([run("河岸散步", 0, 2)], final: false).isEmpty,
                   "A volatile full-phrase timestamp displaced individual words")
        let follow = WordFollow(text: "河岸散步。", offset: 10, start: 2)
        let river = TimedWord(range: NSRange(location: 10, length: 2), start: 2.2, end: 2.6)
        let walk = TimedWord(range: NSRange(location: 12, length: 2), start: 2.9, end: 3.25)
        follow.append(Data(count: 48000))
        try expect(follow.bridge(at: 2.1, words: [], opening: nil) == nil &&
                   follow.bridge(at: 2.95, words: [river], opening: nil) == nil,
                   "Leading silence or a long quiet gap triggered a prediction")
        follow.append(Array(repeating: Int16(2000), count: 48000).withUnsafeBytes { Data($0) })
        try expect(follow.bridge(at: 3.1, words: [river], opening: nil)?.range == walk.range &&
                   follow.bridge(at: 4.2, words: [river], opening: nil) == nil,
                   "Missing timing must bridge voiced audio only for a bounded interval")
        try expect(follow.bridge(at: 3.4, words: [walk], opening: nil) == nil,
                   "Followed past the last word")
        let pause = WordFollow(text: "河岸散步。", offset: 10, start: 2)
        pause.append(Array(repeating: Int16(2000), count: 16800).withUnsafeBytes { Data($0) })
        pause.append(Data(count: 28800))
        try expect(pause.bridge(at: 2.68, words: [river], opening: nil)?.range == walk.range &&
                   pause.bridge(at: 3.0, words: [river], opening: nil)?.range == walk.range &&
                   pause.bridge(at: 3.25, words: [river], opening: nil) == nil,
                   "A short break flashed the same word or left it visible through a long pause")
        _ = pause.display(at: 2.3, words: [river], opening: nil, keepingOpening: false)
        try expect(pause.display(at: 2.4, words: [], opening: nil, keepingOpening: false) == river,
                   "A provisional withdrawal removed the active word")
        pause.reset()
        try expect(pause.display(at: 2.4, words: [], opening: nil, keepingOpening: false) == nil,
                   "Seek retained a withdrawn word")
        try expect(words.first?.range == NSRange(location: 0, length: 2) && abs((words.first?.end ?? 0) - 0.33) < 0.001,
                   "Mandarin characters did not combine into a word at their actual times")
        try expect(zh.match(Array(chars.dropFirst())).first?.range.location == 2,
                   "The unverified half of a Mandarin word was highlighted")
        print("PASS word timing follows original Unicode ranges, confirmed footnotes and Brave link spacing")
    }

    static func checkMixedRanges() throws {
        let text = "今天早上，我们读到 Frontier earlier，然后看见一只白鹭。"
        let matcher = WordMatcher(text: text, locale: Locale(identifier:"zh-CN"))
        let tokens = ["今","天","早","上","我","们","读","到","Friendterarliar","然","后","看","见","一","只","白","鹿"]
        let runs = tokens.enumerated().map { i, token in SpeechWordRun(text: token, start: Double(i), end: Double(i+1)) }
        let result = matcher.match(runs)
        func mark(_ word: String, _ start: Double, _ end: Double) -> TimedWord {
            TimedWord(range: (text as NSString).range(of: word), start: start, end: end)
        }
        try expect(result.contains(mark("早上",2,4)) && result.contains(mark("白鹭",15,17)),
                   "Chinese ranges disappeared beside Latin text or a final homophone")
        try expect(!result.contains { $0.range.location == 10 }, "A single uncertain run supplied two English times")
        var wrong = runs
        wrong[16] = SpeechWordRun(text: "路口", start: 16, end: 17)
        try expect(!matcher.match(wrong).contains(mark("白鹭",15,17)), "An unmatched ending acquired an invented time")
        try expect(!matcher.match(Array(runs.dropLast())).contains(mark("白鹭",15,17)),
                   "An incomplete word received the missing final syllable")
        let english = WordMatcher(text: text, locale: Locale(identifier: "en-US"))
        let ambiguous = ["friend", "here", "earlier"].enumerated().map {
            SpeechWordRun(text: $0.element, start: Double($0.offset), end: Double($0.offset + 1))
        }
        try expect(english.match(ambiguous) == [mark("earlier", 2, 3)],
                   "An unsupported English guess displaced the exact neighbouring word")
        let duplicate = WordMatcher(text: "读到 Frontier 和 Frontier", locale: Locale(identifier: "en-US"))
        try expect(duplicate.match([SpeechWordRun(text: "Frontier", start: 1, end: 2)]).isEmpty,
                   "An ambiguous English word was assigned to the wrong occurrence")
        print("PASS original mixed-script words, anchored ending and unconfirmed syllables")
    }

    static func checkMandarinHomophoneHighlights() throws {
        let source = "蓝色的邮车经过白鹭身旁。" as NSString
        let matcher = WordMatcher(text: source as String, locale: Locale(identifier: "zh-CN"))
        let recognition = ["蓝色", "的", "油", "车", "经过", "白鹿", "身旁"]
        let runs = recognition.enumerated().map { index, text in
            SpeechWordRun(text: text, start: Double(index) / 10, end: Double(index + 1) / 10)
        }
        let corrected = matcher.match(runs)
        let postalVan = source.range(of: "邮车")
        let egret = source.range(of: "白鹭")
        try expect(corrected.word(at: 0.21) == TimedWord(range: postalVan, start: 0.2, end: 0.4),
                   "The original 邮车 did not receive the timing of 油 and 车")
        try expect(corrected.word(at: 0.51) == TimedWord(range: egret, start: 0.5, end: 0.6),
                   "The original 白鹭 did not receive the timing of a whole-word 白鹿 result")

        var wrongTone = runs
        wrongTone[2] = SpeechWordRun(text: "又", start: 0.2, end: 0.3)
        try expect(matcher.match(wrongTone).word(at: 0.21) == nil,
                   "A different Mandarin tone was treated as a homophone")
        var missing = runs
        missing.remove(at: 2)
        try expect(matcher.match(missing).word(at: 0.21) == nil,
                   "A missing sound was assigned an invented word timing")
        var overlapping = runs
        overlapping[2] = SpeechWordRun(text: "油", start: 0.19, end: 0.3)
        try expect(!matcher.match(overlapping).contains { $0.range == postalVan },
                   "An overlapping recognition was used to fill the gap between exact matches")

        let boundary = WordMatcher(text: "蓝色的。邮车经过", locale: Locale(identifier: "zh-CN"))
        try expect(boundary.match(Array(runs.prefix(5))).word(at: 0.21) == nil,
                   "A homophone was inferred across a sentence boundary")
        let leading = WordMatcher(text: "邮车经过", locale: Locale(identifier: "zh-CN"))
        try expect(leading.match(Array(runs[2...4])).word(at: 0.21) == nil,
                   "A homophone was inferred with no preceding exact match")
        // A short, finalized excerpt may end at a word inside the selection.
        let excerpt = Array(runs.prefix(5)) + [SpeechWordRun(text: "白", start: 0.5, end: 0.65),
                                              SpeechWordRun(text: "鹿", start: 0.65, end: 0.8)]
        try expect(matcher.match(excerpt, excerpt: true).word(at: 0.55)?.range == egret &&
                   matcher.match(excerpt, final: false, excerpt: true).word(at: 0.55) == nil &&
                   matcher.match(excerpt).word(at: 0.55) == nil &&
                   matcher.match(Array(excerpt.dropLast()), excerpt: true).word(at: 0.55) == nil &&
                   matcher.match(Array(runs.prefix(6)), excerpt: true).word(at: 0.55) == nil,
                   "Only an adjacent timed syllable completing an exact word prefix can close an excerpt")
        for tail in [SpeechWordRun(text: "炉", start: 0.65, end: 0.8),
                     SpeechWordRun(text: "鹿", start: 0.65, end: 0.65),
                     SpeechWordRun(text: "鹿", start: 0.80, end: 0.95)] {
            try expect(matcher.match(Array(excerpt.dropLast()) + [tail], excerpt: true).word(at: 0.55) == nil,
                       "An ambiguous excerpt ending received a word time")
        }
        print("PASS Mandarin homophones keep original words and use only bracketed speech timings")
    }

    static func checkSpeechPauseTiming() throws {
        func pcm(_ frameCount: Int, level: Int16 = 0) -> Data {
            Array(repeating: level.littleEndian, count: frameCount).withUnsafeBytes { Data($0) }
        }
        var pauses = SpeechPauses()
        try expect(pauses.append(pcm(12_000)) == nil, "Leading silence created a speech boundary")
        try expect(pauses.append(pcm(4_800, level: 2_000)) == nil, "Speech alone created a pause")
        try expect(abs(pauses.leadingSilence - 0.5) < 0.001 && pauses.reachedSpeech,
                   "The playback budget did not account for the actual leading silence")
        try expect(pauses.append(pcm(7_200)) == nil, "A brief break created a boundary")
        let boundary = pauses.append(pcm(1_440))
        try expect(boundary == CMTime(value: 19_200, timescale: 24_000),
                   "A sustained pause did not place its boundary inside measured silence across PCM packets")
        try expect(pauses.append(pcm(12_000)) == nil, "One pause was emitted twice")
        print("PASS word timing finalizes inside sustained silence without counting initial silence")
    }

    @MainActor
    static func checkBraveTextLayout() async throws {
        let layout = BraveTextLayout()
        var states: [pid_t: Bool] = [1: false, 2: true]
        var writes: [pid_t] = []
        var allowed = true
        @discardableResult
        func switchWindow(_ pid: pid_t?) -> Task<Void, Never>? {
            return layout.update(pid: pid, canRequest: { _ in allowed }, read: { states[$0] }, write: { id, value in
                states[id] = value
                writes.append(id)
            })
        }
        switchWindow(1)
        // Switching to Finder must not restart Chromium's two-second layout delay.
        layout.follow(nil)
        switchWindow(nil)
        try expect(states[1] == false && writes == [1, 1],
                   "An unrelated activation lost ownership before shutdown")
        writes.removeAll()
        switchWindow(1)
        switchWindow(1)
        try expect(states[1] == true && writes == [1], "Brave layout was not requested once")
        states[1] = false
        switchWindow(1)
        try expect(states[1] == true && writes == [1, 1], "Brave reset layout while still in front")
        switchWindow(2)
        switchWindow(3)
        switchWindow(nil)
        try expect(states == [1: false, 2: true] && writes == [1, 1, 1], "Changed another client's layout preference")
        print("PASS Brave text layout restores only the state requested by this reader")
        let pending = switchWindow(3)
        layout.follow(nil)
        states[3] = false
        await pending?.value
        try expect(states[3] == true, "Transient failure at activation left Brave layout unavailable")
        let revoked = switchWindow(4)
        states[4] = false
        allowed = false
        await revoked?.value
        try expect(states[4] == false, "A deferred layout request ignored permission loss")
        allowed = true
        let cancelled = switchWindow(5)
        states[5] = false
        switchWindow(nil)
        await cancelled?.value
        try expect(states[3] == false && states[5] == false && cancelled?.isCancelled == true,
                   "Delayed activation survived shutdown")
        print("PASS Brave layout preparation survives unrelated activations and cancels at shutdown")
    }

    @MainActor
    static func checkReflowedWordRanges() throws {
        let prefix = "📖 Frontier"
        let suffix = "earlier controls2. 2 stays."
        let joined = prefix + suffix
        let spaced = prefix + " " + suffix
        let evidence = Selection.LinkSpaceEvidence(prefix: prefix, suffix: suffix, nextValue: " " + suffix)
        for (original, reflowed) in [(joined, spaced), (spaced, joined)] {
            let raw = original as NSString
            let footnote = NSRange(location: NSMaxRange(raw.range(of: "controls")), length: 1)
            let passage = Selection.correctedPassage(from: original, linkSpaces: [evidence], markedFootnotes: [footnote])
            let layout = passage.layoutPassage(for: reflowed)
            let spoken = passage.text as NSString
            let visible = reflowed as NSString
            for word in ["Frontier", "earlier", "controls", "2 stays"] {
                let range = passage.originalRange(for: spoken.range(of: word)).flatMap { layout?.originalRange(for: $0) }
                try expect(range.map { visible.substring(with: $0) } == word,
                           "A verified link space shifted the highlight after reflow")
            }
            try expect(passage.layoutPassage(for: reflowed.replacingOccurrences(of: "2 stays", with: "2stays")) == nil,
                       "Reflow accepted an unrelated spacing change")
            try expect(passage.layoutPassage(for: reflowed.replacingOccurrences(of: "controls2", with: "controls3")) == nil,
                       "Reflow accepted a changed digit")
        }
        let noEvidence = Selection.correctedPassage(from: joined)
        try expect(noEvidence.layoutPassage(for: spaced) == nil, "Reflow accepted an unverified link space")
        print("PASS Brave reflow realigns word ranges only at confirmed link spaces")
    }

    static func checkWrappedWordBounds() throws {
        let text = "📖Cafe\u{301}"
        let word = NSRange(location: 2, length: 5)
        let glyphs: [NSRange: CGRect] = [
            NSRange(location: 2, length: 1): CGRect(x: 120, y: 20, width: 8, height: 18),
            NSRange(location: 3, length: 1): CGRect(x: 128, y: 20, width: 7, height: 18),
            NSRange(location: 4, length: 1): CGRect(x: 12, y: 44, width: 5, height: 18),
            NSRange(location: 5, length: 2): CGRect(x: 17, y: 44, width: 7, height: 18)
        ]
        let fragments = WordWashGeometry.fragments(in: text as NSString, word: word) { glyphs[$0] }
        try expect(fragments == [CGRect(x: 120, y: 20, width: 15, height: 18),
                                 CGRect(x: 12, y: 44, width: 12, height: 18)],
                   "A wrapped word lost the first glyph or painted the space between lines")
        let missingFirst = WordWashGeometry.fragments(in: text as NSString, word: word) {
            $0.location == word.location ? nil : glyphs[$0]
        }
        try expect(missingFirst.isEmpty, "An unverified first glyph was skipped while painting the rest of the word")
        print("PASS wrapped word highlights preserve complete Unicode glyphs on each visual line")
    }

    @MainActor
    static func checkSentenceHighlights() throws {
        let suite = "local.readtext.highlight-check.\(UUID())"
        guard let defaults = UserDefaults(suiteName: suite) else { throw ReadError("Could not create test preferences") }
        defer { defaults.removePersistentDomain(forName: suite) }
        try expect(HighlightMode.saved(in: defaults) == .word, "Existing installations should default to word highlights")
        HighlightMode.sentence.save(in: defaults)
        try expect(HighlightMode.saved(in: defaults) == .sentence, "Sentence highlight preference was not saved")

        let english = "Dr. Lee paid 3.5 dollars. Our advice is no exception.Second, the rule applies. Given the situation, states may act."
        let nsEnglish = english as NSString
        let paragraphBreak = nsEnglish.range(of: "Second").location
        let sentences = SentenceRanges(text: english, paragraphEnds: [paragraphBreak])
        let expected = ["Dr. Lee paid 3.5 dollars.", "Our advice is no exception.",
                        "Second, the rule applies.", "Given the situation, states may act."]
        try expect(sentences.ranges.map { nsEnglish.substring(with: $0) } == expected,
                   "Sentence ranges merged a confirmed paragraph boundary or split a decimal or abbreviation")

        let chinese = "我们沿着河岸散步。今天会下雨吗？最后一句也能跟读！"
        let nsChinese = chinese as NSString
        try expect(SentenceRanges(text: chinese).ranges.map { nsChinese.substring(with: $0) }
                   == ["我们沿着河岸散步。", "今天会下雨吗？", "最后一句也能跟读！"], "Mandarin sentences were not separated")

        let line = "The river looks calm. Birds return."
        let nsLine = line as NSString
        let timeline = SentenceRanges(text: line)
        let continuation = nsLine.range(of: "looks").location
        let next = nsLine.range(of: "Birds").location
        let segments = [(time: 0.0, offset: 0), (time: 2.1, offset: continuation), (time: 4.4, offset: next)]
        func timed(_ word: String, from start: Double, through end: Double) -> TimedWord {
            TimedWord(range: nsLine.range(of: word), start: start, end: end)
        }
        let words = [
            0: [timed("The", from: 0.2, through: 0.4), timed("river", from: 1.3, through: 1.9)],
            continuation: [timed("looks", from: 2.35, through: 2.7), timed("calm", from: 3.1, through: 3.65)],
            next: [timed("Birds", from: 4.6, through: 4.95), timed("return", from: 5.0, through: 5.4)]
        ]
        func at(_ time: Double) -> NSRange? { timeline.sentence(at: time, segments: segments, words: words) }
        try expect(at(0.1) == nil && at(0.2) == timeline.ranges[0], "Replay highlighted before speech began")
        try expect([0.9, 2.2, 3.2, 4.5].allSatisfy { at($0) == timeline.ranges[0] },
                   "An intra-sentence gap or an audio segment boundary cleared the current sentence")
        try expect(at(4.6) == timeline.ranges[1] && at(5.31) == timeline.ranges[1] && at(1.5) == timeline.ranges[0],
                   "Sentence switching or seeking did not follow the cached audio times")

        let waitingForNext = words.filter { $0.key != next }
        let first = at(4.39)
        let held = timeline.sentence(at: 4.43, segments: segments, words: waitingForNext, keeping: first)
        try expect(held == timeline.ranges[0],
                   "The sentence disappeared while the next audio segment was waiting for word timings")
        try expect(timeline.sentence(at: 4.59, segments: segments, words: words, keeping: held) == first,
                   "The next sentence replaced the current one before speech began")
        let last = timeline.sentence(at: 4.6, segments: segments, words: words, keeping: held)
        try expect(last == timeline.ranges[1] &&
                   timeline.sentence(at: 5.6, segments: segments, words: words, keeping: last) == last,
                   "The last sentence did not stay highlighted past its last recognized word")

        let oneSegment = [segments[0]]
        let complete = [0: segments.flatMap { words[$0.offset, default: []] }]
        let confirmed = timeline.sentence(at: 4.6, segments: oneSegment, words: complete)
        let revised = [0: words[0, default: []]]
        try expect(confirmed == timeline.ranges[1] &&
                   timeline.sentence(at: 5.1, segments: oneSegment, words: revised, keeping: confirmed) == confirmed &&
                   timeline.sentence(at: 5.2, segments: oneSegment, words: [:], keeping: confirmed) == confirmed,
                   "A revised provisional transcript cleared the sentence or moved the highlight backward")

        let raw = "Frontierearlier controls2. Next."
        let gap = Selection.LinkSpaceEvidence(prefix: "Frontier", suffix: "earlier controls2. Next.",
                                              nextValue: " earlier controls")
        let footnote = (raw as NSString).range(of: "2")
        let passage = Selection.correctedPassage(from: raw, linkSpaces: [gap], markedFootnotes: [footnote])
        let spoken = (passage.text as NSString).range(of: "Frontier earlier controls.")
        let mapped = passage.originalSpan(for: spoken)
        try expect(mapped.map { (raw as NSString).substring(with: $0) } == "Frontierearlier controls2.",
                   "Highlighting a sentence that crosses a confirmed text edit lost its span")
        let reflowed = "Frontier earlier controls2. Next."
        let layout = passage.layoutPassage(for: reflowed)
        let display = mapped.flatMap { layout?.originalSpan(for: $0) }
        try expect(display.map { (reflowed as NSString).substring(with: $0) } == "Frontier earlier controls2.",
                   "The sentence range did not follow Brave's revised link spacing")
        print("PASS sentence boundaries, cached audio times, link corrections and saved highlight mode")
    }

    static func checkSentenceWashBounds() throws {
        let text = "AB CD\nEFGH.\n末行。" as NSString
        let span = NSRange(location: 0, length: text.length)
        let glyphs: [Int: CGRect] = [
            0: CGRect(x: 60, y: 10, width: 10, height: 18), 1: CGRect(x: 70, y: 10, width: 10, height: 18),
            3: CGRect(x: 90, y: 10, width: 10, height: 18), 4: CGRect(x: 100, y: 10, width: 10, height: 18),
            6: CGRect(x: 20, y: 38, width: 10, height: 18), 7: CGRect(x: 30, y: 38, width: 10, height: 18),
            8: CGRect(x: 40, y: 38, width: 10, height: 18), 9: CGRect(x: 50, y: 38, width: 10, height: 18),
            10: CGRect(x: 60, y: 38, width: 8, height: 18),
            12: CGRect(x: 20, y: 65, width: 18, height: 18), 13: CGRect(x: 38, y: 65, width: 18, height: 18),
            14: CGRect(x: 56, y: 65, width: 18, height: 18)
        ]
        let expected = [CGRect(x: 60, y: 10, width: 50, height: 18),
                        CGRect(x: 20, y: 38, width: 48, height: 18),
                        CGRect(x: 20, y: 65, width: 54, height: 18)]
        let visible = WordWashGeometry.sentenceFragments(in: text, sentence: span) { glyphs[$0.location] }
        try expect(visible == expected, "Sentence wash included the space between visual lines")
        let clipped = WordWashGeometry.sentenceFragments(in: text, sentence: span) {
            $0.location < 6 ? nil : glyphs[$0.location]
        }
        try expect(clipped == Array(expected.dropFirst()), "An invisible line hid the visible part of the sentence")
        print("PASS sentence wash separates visual lines and retains visible fragments")
    }

    static func checkAppUpdates() async throws {
        func release(_ tag: String, draft: Bool = false, preview: Bool = false, page: String? = nil) -> Data {
            let url = page ?? "https://github.com/jiediking/ReadText/releases/tag/\(tag)"
            return Data("""
            {"tag_name":"\(tag)","draft":\(draft),"prerelease":\(preview),"html_url":"\(url)"}
            """.utf8)
        }
        func check(_ response: ServiceFixture.Response, from current: String = "0.1.8") async throws -> AppUpdate {
            ServiceFixture.install { request in
                guard request.url?.absoluteString == "https://api.github.com/repos/jiediking/ReadText/releases/latest",
                      request.httpBody == nil, request.httpBodyStream == nil,
                      request.value(forHTTPHeaderField: "User-Agent") == "ReadText",
                      request.value(forHTTPHeaderField: "Accept") == "application/vnd.github+json",
                      request.value(forHTTPHeaderField: "Authorization") == nil,
                      request.value(forHTTPHeaderField: "Cookie") == nil else { return .failure(.badURL) }
                return response
            }
            let result = await AppUpdate.check(current: current, protocolClass: ServiceFixture.self)
            try expect(ServiceFixture.methods == ["GET"], "Expected one explicit update request")
            return result
        }
        ServiceFixture.install { _ in .failure(.badURL) }
        for version in [nil, "1.2", "0.1.8-beta"] {
            let result = await AppUpdate.check(current: version, protocolClass: ServiceFixture.self)
            try expect(result == .failed && ServiceFixture.methods.isEmpty, "Invalid local version contacted GitHub")
        }
        for (local, newer) in [("0.1.9", "0.1.10"), ("0.1.10", "0.2.0"), ("0.9.9", "1.0.0")] {
            let result = try await check(.reply(200, release("v" + newer)), from: local)
            let page = URL(string: "https://github.com/jiediking/ReadText/releases/tag/v\(newer)")!
            try expect(result == .available(current: local, latest: newer, page: page), "Wrong update or release page")
        }
        for tag in ["v0.1.8", "v0.1.7"] {
            let result = try await check(.reply(200, release(tag)))
            try expect(result == .upToDate("0.1.8"), "Installer-only change or downgrade offered")
        }
        let valid = release("v1.0.0")
        for data in [release("v1.0.0", draft: true), release("v1.0.0", preview: true),
                     release("v1.0.0-beta"), release("v1..0"), release("v1.0.0/other"), release("v1.0.0?url=bad"),
                     release("v1.00.0"), release("v18446744073709551616.0.0"), Data("{}".utf8),
                     valid + Data(repeating: 32, count: 256 * 1024)] {
            let result = try await check(.reply(200, data))
            try expect(result == .failed, "Invalid release metadata produced a version result")
        }
        let failures: [ServiceFixture.Response] = [.redirect, .reply(302, valid), .reply(403, valid), .reply(429, valid),
                                                   .failure(.timedOut), .failure(.notConnectedToInternet)]
        for response in failures {
            let result = try await check(response)
            try expect(result == .failed, "An unverified release produced a version result")
        }
        for page in ["https://example.org/other", "https://github.com/jiediking/ReadText/releases/tag/v0.1.8"] {
            let result = try await check(.reply(200, release("v1.0.0", page: page)))
            try expect(result == .failed, "Mismatched release page produced an update")
        }
        ServiceFixture.install { _ in .pending }
        let pending = Task { await AppUpdate.check(current: "0.1.8", protocolClass: ServiceFixture.self) }
        for _ in 0..<200 where ServiceFixture.methods.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        let cancelled = ContinuousClock.now
        pending.cancel()
        let result = await pending.value
        try expect(result == .failed && ServiceFixture.methods == ["GET"] && cancelled.duration(to: .now) < .seconds(2),
                   "Closing the menu did not cancel the update request promptly")
        let retried = try await check(.reply(200, release("v0.1.8")))
        try expect(retried == .upToDate("0.1.8"), "Retry after a failed update check did not recover")
        print("PASS manual update checks, numeric versions, official pages, redirects, cancellation and retry")
    }

    static func checkAppLanguage() throws {
        let suite = "local.readtext.language-check.\(UUID())"
        guard let preferences = UserDefaults(suiteName: suite) else {
            throw ReadError("Could not create test preferences")
        }
        defer { preferences.removePersistentDomain(forName: suite) }
        try expect(AppLanguage.saved(in: preferences) == .english, "A fresh install did not default to English")
        let japanese = AppLanguage.japanese
        try expect(japanese.rawValue == "ja" && japanese.name == "日本語" && AppLanguage.allCases.contains(japanese),
                   "Missing Japanese in App Language")
        for language in [AppLanguage.simplifiedChinese, japanese, .english] {
            language.save(in: preferences)
            try expect(AppLanguage.saved(in: preferences) == language, "Language choice was not saved")
        }

        let resources = URL(fileURLWithPath: "Resources", isDirectory: true)
        func strings(_ language: AppLanguage) throws -> [String: String] {
            let url = resources.appendingPathComponent("\(language.rawValue).lproj/Localizable.strings")
            let data = try Data(contentsOf: url)
            return try PropertyListDecoder().decode([String: String].self, from: data)
        }
        let chineseStrings = try strings(.simplifiedChinese)
        let japaneseStrings = try strings(japanese)
        try expect(Set(japaneseStrings.keys) == Set(chineseStrings.keys), "Japanese and Chinese translation keys differ")
        func placeholders(_ text: String) -> [String] {
            text.matches(of: #/%@|%lld/#).map { String($0.output) }
        }
        for (key, value) in japaneseStrings {
            try expect(!value.isEmpty && placeholders(key) == placeholders(value), "Invalid Japanese translation: \(key)")
        }
        let updates = LocalizedStringResource("Check for Updates…", bundle: .atURL(resources))
        try expect(AppLanguage.english.text(updates) == "Check for Updates…" &&
                   AppLanguage.simplifiedChinese.text(updates) == "检查更新…", "Missing update action")
        let release = LocalizedStringResource("View Release", bundle: .atURL(resources))
        try expect(AppLanguage.simplifiedChinese.text(release) == "查看发布页面" &&
                   japanese.text(release) == "リリースを表示", "Missing localized release action")
        let version = "0.1.10"
        let available = LocalizedStringResource("Read Text \(version) is available.", bundle: .atURL(resources))
        try expect(AppLanguage.english.text(available) == "Read Text 0.1.10 is available." &&
                   AppLanguage.simplifiedChinese.text(available) == "发现新版本 Read Text 0.1.10。", "Incorrect release version")
        let source = "Brave Browser"
        let message = LocalizedStringResource("Source: \(source)", bundle: .atURL(resources))
        let feedback = LocalizedStringResource(describing: ReadError(message))
        try expect(AppLanguage.english.text(feedback) == "Source: Brave Browser", "English feedback changed the source name")
        try expect(AppLanguage.simplifiedChinese.text(feedback) == "来源：Brave Browser", "Existing feedback did not localize")
        try expect(japanese.text(feedback) == "読み上げ元：Brave Browser", "Japanese feedback lost the source")
        try expect(AppLanguage.english.text(feedback) == "Source: Brave Browser", "Existing feedback did not switch back")
        let title = LocalizedStringResource("Read Text Settings", bundle: .atURL(resources))
        try expect(AppLanguage.english.text(title) == "Read Text Settings", "English settings title missing")
        try expect(AppLanguage.simplifiedChinese.text(title) == "Read Text 设置", "Chinese settings title missing")
        try expect(japanese.text(title) == "Read Text の設定" && japanese.text(updates) == "アップデートを確認…" &&
                   japanese.text(available) == "Read Text 0.1.10 に更新できます。", "Missing Japanese settings or update text")
        let request = LocalizedStringResource("Request Permission", bundle: .atURL(resources))
        try expect(AppLanguage.simplifiedChinese.text(request) == "请求授权" &&
                   japanese.text(request) == "アクセスをリクエスト", "Missing Accessibility action")
        let rejection = LocalSpeechError.rejected("Voicebox", 503)
        let speechError = LocalizedStringResource(rejection.message.defaultValue, bundle: .atURL(resources))
        try expect(japanese.text(speechError) == "Voicebox で音声を生成できませんでした（HTTP 503）。ローカルのモデルとサービスを確認してください。",
                   "Japanese speech error did not preserve the provider and HTTP status")
        print("PASS default English, saved language choices, localized settings and live feedback")
    }

    @MainActor
    static func checkAccessibleFootnotes() throws {
        let link = URL(string: "https://example.org/post#fn:2")
        try expect(Selection.isFootnote("2", title: nil, description: "Footnote 2", url: link),
                   "A matching accessibility footnote was not recognized")
        try expect(!Selection.isFootnote("3", title: "Footnote 3", description: nil, url: link),
                   "A different digit was mistaken for the footnote")
        try expect(!Selection.isFootnote("2", title: "Section 2", description: nil, url: link),
                   "An ordinary numbered link was mistaken for a footnote")
        try expect(!Selection.isFootnote("2", title: "Footnote 2", description: nil, url: nil),
                   "A footnote label without a matching link was accepted")
        print("PASS accessibility footnotes require matching link and label evidence")
    }

    @MainActor
    static func checkAlignedFootnotes() throws {
        let document = URL(string: "https://example.org/post#section")!
        let url = URL(string: "https://example.org/post#fn:2")!
        let heading = "📝 Keep (1), (2), (3), v1.2.3 and 3.14. Read export controls"
        let text = heading + "2. "
        let footnote = Selection.FootnoteEvidence(prefix: heading, number: "2", suffix: ". ",
                                                  title: nil, description: "Footnote 2", url: url)
        try expect(Selection.correctedReadingText(from: text, in: document, footnotes: [footnote]) == heading + ". ",
                   "The footnote inside the Brave selection was not removed exactly")

        let wrongPosition = Selection.FootnoteEvidence(prefix: "", number: "2", suffix: ". ",
                                                       title: "Footnote 2", description: nil, url: url)
        let ordinaryLink = Selection.FootnoteEvidence(prefix: heading, number: "2", suffix: ". ",
                                                       title: "Section 2", description: nil, url: url)
        let otherPage = Selection.FootnoteEvidence(prefix: heading, number: "2", suffix: ". ",
                                                    title: "Footnote 2", description: nil,
                                                    url: URL(string: "https://example.org/elsewhere#fn:2")!)
        for evidence in [[wrongPosition], [ordinaryLink], [otherPage], []] {
            try expect(Selection.correctedReadingText(from: text, in: document, footnotes: evidence) == text,
                       "Unconfirmed footnote evidence erased a selected number")
        }
        print("PASS aligned footnote removal preserves punctuation, whitespace and ordinary numbers")
    }

    @MainActor
    static func checkAlignedLinkSpaces() throws {
        let left = "We Must Pace the Frontier"
        let selected = left + "earlier"
        let boundary = Selection.LinkSpaceEvidence(prefix: left, suffix: "earlier", nextValue: " earlier this fall")
        let separated = left + " earlier"
        try expect(Selection.correctedReadingText(from: selected, linkSpaces: [boundary, boundary]) == separated,
                   "The single space confirmed by the Brave selection was lost")
        try expect(Selection.correctedReadingText(from: separated, linkSpaces: [boundary]) == separated,
                   "An existing space was doubled")

        let nextWithLeadingSpace = Selection.LinkSpaceEvidence(prefix: left, suffix: " earlier", nextValue: " earlier this fall")
        try expect(Selection.correctedReadingText(from: selected, linkSpaces: [nextWithLeadingSpace]) == separated,
                   "A space present in the accessible suffix could not be restored")

        let joined = Selection.LinkSpaceEvidence(prefix: "data", suffix: "base", nextValue: "base")
        let wrongNode = Selection.LinkSpaceEvidence(prefix: left, suffix: "earlier", nextValue: " elsewhere")
        let wrongPosition = Selection.LinkSpaceEvidence(prefix: "Frontier", suffix: "earlier", nextValue: " earlier")
        let unselectedLink = Selection.LinkSpaceEvidence(prefix: "", suffix: "earlier", nextValue: " earlier")
        let unselectedRight = Selection.LinkSpaceEvidence(prefix: left, suffix: "", nextValue: " earlier")
        for (original, evidence) in [("database", joined), (selected, wrongNode), (selected, wrongPosition),
                                     ("earlier", unselectedLink), (left, unselectedRight)] {
            try expect(Selection.correctedReadingText(from: original, linkSpaces: [evidence]) == original,
                       "Unconfirmed evidence added a space or broke a joined word")
        }

        let document = URL(string: "https://example.org/post")!
        let footnoteURL = URL(string: "https://example.org/post#fn:2")!
        let prefix = "📝 " + left
        let middle = "earlier mentioned (1), (2), (3) and export controls"
        let original = prefix + middle + "2."
        let space = Selection.LinkSpaceEvidence(prefix: prefix, suffix: middle + "2.", nextValue: " " + middle)
        let footnote = Selection.FootnoteEvidence(prefix: prefix + middle, number: "2", suffix: ".",
                                                  title: "Footnote 2", description: nil, url: footnoteURL)
        let corrected = Selection.correctedReadingText(from: original, in: document, footnotes: [footnote], linkSpaces: [space])
        try expect(ReadingText.segments(corrected).joined() == prefix + " " + middle + ".",
                   "Space restoration or speech segmentation changed the confirmed footnote or ordinary numbers")
        print("PASS exact Brave link spacing, joined words, partial selections and footnotes in speech input")
    }

    @MainActor
    static func checkDirectSelection() throws {
        try expect(Selection.verifiedPID(42, fallback: { nil }) == 42 &&
                   Selection.verifiedPID(-1, fallback: { 71 }) == 71 &&
                   Selection.verifiedPID(-1, fallback: { nil }) == nil &&
                   Selection.verifiedPID(-1, fallback: { -1 }) == nil &&
                   Selection.verifiedPID(0, fallback: { 71 }) == nil,
                   "Selection must only use a positive process ID from a verified front window")
        let samples = [
            "报价是 3.14，版本号是 v1.2.3。",
            "Option 2 and (3) export controls2.",
            "e\u{301}2."
        ]
        for selection in samples {
            try expect(try Selection.directText(selection).utf8.elementsEqual(selection.utf8),
                       "The direct reading path changed the selected text")
        }
        let unavailable: [String?] = [nil, "  "]
        for text in unavailable {
            do {
                _ = try Selection.directText(text)
                throw ReadError("An empty or unavailable selection was accepted")
            } catch is Selection.Unavailable {}
        }
        print("PASS readable selections go straight to reading and preserve ordinary numbers")
    }

    static func checkSegmentation() throws {
        let text = String(repeating: "First paragraph. 日本語の段落です。中文段落。👩🏽‍💻\r\n\n", count: 120)
        let parts = ReadingText.segments(text)
        try expect(parts.count > 1 && parts.joined() == text, "Multilingual long text changed during splitting")
        try expect(parts.allSatisfy { !$0.isEmpty && $0.count <= 420 }, "Segment exceeds limit")
        let unbroken = String(repeating: "字", count: 2_400)
        try expect(ReadingText.segments(unbroken).joined() == unbroken, "Unbroken text changed")
        try expect(ReadingText.segments("").isEmpty, "Empty input produced a segment")
        let numberFixtures = [
            (String(repeating: "ordinary words ", count: 25) + "the price is 3.14 dollars " + String(repeating: "per order ", count: 15), 420, "3.14"),
            ("zzzzv1.2.3 end", 7, "v1.2.3"),
            ("abc3.14x", 5, "3.14")
        ]
        for (original, limit, token) in numberFixtures {
            let segments = ReadingText.segments(original, limit: limit)
            try expect(segments.contains { $0.contains(token) }, "The segment boundary split a number")
            try expect(segments.joined() == original && segments.allSatisfy { $0.count <= limit },
                       "Protecting a number changed the original text or exceeded the limit")
        }
        let oversizedNumber = "v" + String(repeating: "1.", count: 430) + "2"
        try expect(ReadingText.segments(oversizedNumber).joined() == oversizedNumber,
                   "A number longer than the limit was not split safely")
        print("PASS multilingual segmentation and exact reconstruction")
    }

    static func checkResponses() throws {
        var segment = SegmentResponse(token: "active")
        _ = try segment.consume(["type": "response.created",
                                 "response": ["metadata": ["segment": "active"], "id": "current"]])
        let stale = try segment.consume(["type": "response.output_audio.delta", "response_id": "stale", "delta": "AAAA"])
        guard case .ignore = stale else { throw ReadError("Stale audio was accepted") }
        let pcm = Data([0, 0, 1, 0])
        let active = try segment.consume(["type": "response.output_audio.delta", "response_id": "current",
                                          "delta": pcm.base64EncodedString()])
        guard case let .audio(bytes) = active, bytes == pcm else { throw ReadError("Valid audio was not decoded") }
        var successful = segment
        let done = try successful.consume(["type": "response.done", "response": ["id": "current", "status": "completed"]])
        guard case .completed = done else { throw ReadError("Successful response missing") }
        var rejected = false
        do {
            _ = try segment.consume(["type": "response.done", "response": ["id": "current", "status": "incomplete"]])
        } catch { rejected = true }
        try expect(rejected, "An incomplete response passed completion")
        do {
            _ = try segment.consume([
                "type": "response.done",
                "response": [
                    "id": "current", "status": "failed",
                    "status_details": ["error": ["code": "model_not_found"]]
                ]
            ])
            throw ReadError("A failed response did not report its model error")
        } catch SpeechConfigurationError.modelUnavailable {}
        for code in ["rate_limit_exceeded", "insufficient_quota"] {
            var reported: Error?
            do {
                _ = try segment.consume([
                    "type": "response.done",
                    "response": ["id": "current", "status": "failed", "status_details": ["error": ["code": code]]]
                ])
            } catch {
                reported = error
            }
            try expect(reported != nil && (reported is RetryableSpeechError) == (code == "rate_limit_exceeded"),
                       "Rate limit and exhausted quota used the wrong retry policy")
        }
        print("PASS audio decoding, isolation from stale events, incomplete response rejection")
    }

    @MainActor
    static func checkPlayback() async throws {
        let player = SpeechPlayer()
        try player.togglePause()
        try player.append(Data(repeating: 0, count: 96_002))
        try expect(player.paused && player.hasAudio && !player.sealed, "Paused buffering did not retain audio")
        try player.togglePause()
        try await Task.sleep(for: .milliseconds(240))
        let beforePause = player.elapsed
        try expect(beforePause > 0, "Audio did not advance after resume")
        try player.togglePause()
        let pausedAt = player.elapsed
        try expect(pausedAt >= beforePause && pausedAt - beforePause < 0.08,
                   "Pausing lost the current playhead position")
        try await Task.sleep(for: .milliseconds(160))
        try expect(abs(player.elapsed - pausedAt) < 0.07, "Playback advanced while paused")
        try player.seek(to: 1.0)
        try expect(player.paused && abs(player.elapsed - 1.0) < 0.05, "Paused seek changed playback state or position")
        try player.append(Data(repeating: 0, count: 47_998))
        try expect(abs(player.availableDuration - 3) < 0.001, "Streaming did not extend seek range")
        try player.togglePause()
        try await Task.sleep(for: .milliseconds(200))
        try expect(player.elapsed > 1.07, "Playback did not resume from the selected position")
        try player.seek(to: 0.35)
        try await Task.sleep(for: .milliseconds(150))
        try expect(!player.paused && player.elapsed >= 0.35 && player.elapsed < 0.8, "Playing rewind did not advance from the selected position")
        try player.seek(to: 10)
        try expect(!player.sealed && abs(player.elapsed - 3) < 0.05, "Streaming seek exceeded available audio")
        try expect(player.waitingForAudio, "Unsealed playback at the buffer end was not waiting for audio")
        try player.append(Data(repeating: 0, count: 4_800))
        try expect(!player.waitingForAudio, "Playback did not leave the waiting state when audio arrived")
        try player.seal()
        let deadline = ContinuousClock.now + .seconds(2)
        while !player.atEnd, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        try expect(player.atEnd && abs(player.elapsed - 3.1) < 0.001, "Final stream did not finish at total duration")
        guard let recording = player.recording else { throw ReadError("Playback cache did not survive completion") }
        let cached = try Data(contentsOf: recording.url)
        try expect(cached.count == 148_800, "Seeking altered the original audio cache")
        try player.seek(to: 0.5)
        try expect(player.paused && !player.atEnd && abs(player.elapsed - 0.5) < 0.05, "Finished audio could not be cued for replay")
        try player.togglePause()
        try await Task.sleep(for: .milliseconds(150))
        try expect(player.elapsed > 0.55, "Finished audio did not replay from the new position")
        player.stop()
        try expect(!player.paused && !player.hasAudio && !player.sealed && player.elapsed == 0, "Stop did not clear playback")
        print("PASS streaming seek range, paused seek, live rewind, replay and unchanged audio cache")
    }

    static func checkExport() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ReadText-Test-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let recording = try Recording()
        let samples = (0..<24_000).map { index in
            Int16(sin(Double(index) * 2 * .pi * 440 / 24_000) * 800).littleEndian
        }
        try samples.withUnsafeBytes { try Data($0).write(to: recording.url) }
        let destination = folder.appendingPathComponent("朗读测试.mp3")
        let output = try recording.export(to: destination)
        try expect(output == destination, "Export did not return the selected file")
        let encoded = try Data(contentsOf: output)
        do {
            _ = try recording.export(to: destination)
            throw ReadError("Export silently replaced an existing file")
        } catch MP3ExportError.fileAlreadyExists {}
        try expect(try Data(contentsOf: output) == encoded, "Existing file changed after a rejected export")

        try Data("placeholder".utf8).write(to: output)
        _ = try recording.export(to: destination, replacingExisting: true)
        let decoder = Process()
        decoder.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg")
        decoder.arguments = ["-v", "error", "-xerror", "-i", output.path, "-f", "null", "-"]
        try decoder.run()
        decoder.waitUntilExit()
        try expect(decoder.terminationStatus == 0, "Exported MP3 failed to decode")
        let invalid = folder.appendingPathComponent("missing", isDirectory: true).appendingPathComponent("audio.mp3")
        do {
            _ = try recording.export(to: invalid)
            throw ReadError("Invalid destination accepted")
        } catch MP3ExportError.destinationUnavailable {}
        do {
            let empty = try Recording()
            _ = try empty.export(to: folder.appendingPathComponent("empty.mp3"))
            throw ReadError("An empty recording was exported")
        } catch MP3ExportError.encodingFailed {}
        let files = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        try expect(files == [output.lastPathComponent], "Failed export left a file")
        print("PASS MP3 encode/decode, chosen file path, confirmed replacement and failed export cleanup")
    }

    static func checkMP3EncoderProbe() throws {
        guard case .encoderUnavailable = Recording.probeMP3Encoder(nil) else {
            throw ReadError("Encoder probe did not report a missing FFmpeg")
        }
        guard case .encodingFailed = Recording.probeMP3Encoder(URL(fileURLWithPath: "/usr/bin/false")) else {
            throw ReadError("Encoder probe treated an executable that cannot encode MP3 as available")
        }
        try expect(Recording.probeMP3Encoder(Recording.mp3Encoder()) == nil,
                   "Encoder probe rejected a working MP3 encoder")
        print("PASS settings can detect a missing, unusable, or working MP3 encoder")
    }

    @MainActor
    static func checkOpenAI() async throws {
        guard let key = ProcessInfo.processInfo.environment["OPENAI_API_KEY"], !key.isEmpty else {
            throw ReadError("Set OPENAI_API_KEY in the local shell for the optional live check.")
        }
        let config = SpeechConfiguration(model: SpeechConfiguration.defaultModel, voice: SpeechConfiguration.defaultVoice)
        let connection = RealtimeSpeech(key: key, configuration: config)
        defer { connection.close() }
        try await connection.start(voice: config.voice)
        for sample in ["This is a short English sample.", "これは日本語のサンプルです。", "这是一段普通话试听。",
                       "Tonight's menu is 讃岐うどん, also called 赞岐乌冬。"] {
            var count = 0
            try await connection.speak(sample) { count += $0.count }
            try expect(count > 0, "Realtime returned no audio for a sample")
        }
        print("PASS OpenAI returned audio for four language samples; listening still required")
    }
}
