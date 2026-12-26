import Combine
import Foundation

@MainActor
enum LocalServiceChecks {
    static func checkStreamCompletion() async throws {
        // A real truncated 2.88 s reading ended exactly on a WAV boundary.
        // Use six distinct, deterministic packets in the distribution tree, which contains no recordings.
        let audio = Data((0..<138_240).map { UInt8(truncatingIfNeeded: $0 &* 13 + $0 / 23_040) })
        try LocalChecks.expect(audio.count == 138_240, "Wrong interruption fixture")
        var frames = Data()
        for offset in stride(from: 0, to: audio.count, by: 23_040) {
            frames.append(LocalChecks.wave(rate: 24_000, channels: 1, pcm: audio.subdata(in: offset..<offset + 23_040)))
        }
        let end = Data("RT-SPEECH-OK".utf8)
        let health = Data(#"{"message":"Welcome to the MLX Audio API server!"}"#.utf8)
        for (body, valid) in [(frames, false), (frames.dropLast(), false), (end, false),
                              (frames + end.dropLast(), false), (frames + end + end, false),
                              (frames + end + Data([0]), false), (frames + end, true)] {
            ServiceFixture.install { req in .reply(200, req.httpMethod == "POST" ? body : health) }
            let speech = LocalSpeech(provider: .mlxAudio, port: 47897, configuration: ServiceFixture.configuration())
            defer { speech.close() }
            try await speech.start(voice: LocalSpeechModel.mlxQwen.voices[0].id)
            var delivered = Data()
            do {
                try await speech.speak("今天早上，邮车送来了 2 本书和 3 封信。") { delivered.append($0) }
                try LocalChecks.expect(valid && delivered == audio, "Accepted an interrupted WAV stream (\(body.count) bytes)")
            } catch LocalSpeechError.invalidAudio {
                try LocalChecks.expect(!valid, "Rejected a complete, marked stream")
            }
            try LocalChecks.expect(ServiceFixture.methods == ["GET", "POST"], "Replayed a speech stream")
        }
        print("PASS local speech requires a final marker after complete WAV packets")
    }

    static func checkSpeechPreflight() async throws {
        let voice = LocalSpeechModel.mlxQwen.voices[0].id
        let port = 47897
        let wave = Data(base64Encoded: "UklGRigAAABXQVZFZm10IBAAAAABAAEAwF0AAIC7AAACABAAZGF0YQQAAAAAAAAA")!
        let mlx = Data(#"{"message":"Welcome to the MLX Audio API server!"}"#.utf8)
        let voicebox = Data(#"{"status":"healthy","backend_type":"mlx"}"#.utf8)

        for code in ["readtext_model_not_ready", "unrelated"] {
            ServiceFixture.install { request in
                if request.httpMethod == "GET" { return .reply(200, voicebox) }
                return .reply(503, Data(#"{"error":{"code":"\#(code)"}}"#.utf8))
            }
            let speech = LocalSpeech(provider: .voicebox, port: port, configuration: ServiceFixture.configuration())
            defer { speech.close() }
            try await speech.start(voice: voice)
            do {
                try await speech.speak("Fixture") { _ in }
                throw ReadError("Accepted a rejected speech request")
            } catch LocalSpeechError.voiceboxNotReady where code == "readtext_model_not_ready" {
            } catch LocalSpeechError.rejected(_, 503) where code == "unrelated" {}
            try LocalChecks.expect(ServiceFixture.methods == ["GET", "POST"], "Replayed a rejected speech request")
        }

        func read(_ count: Int) async throws {
            let speech = LocalSpeech(provider: .mlxAudio, port: port, configuration: ServiceFixture.configuration())
            defer { speech.close() }
            try await speech.start(voice: voice)
            for _ in 0..<count {
                try await speech.speak("Local test text.") { _ in }
            }
        }

        ServiceFixture.install { request in
            guard request.url?.scheme == "https" else { return .failure(.secureConnectionFailed) }
            if request.httpMethod == "POST" {
                guard request.value(forHTTPHeaderField: "X-Read-Text-Stream") == "1" else { return .reply(400, Data()) }
                return .reply(200, wave + Data("RT-SPEECH-OK".utf8))
            }
            return .reply(200, mlx)
        }
        try await read(2)
        let correctRequests = ServiceFixture.methods

        // The port had a valid service in the previous session.
        for response in [ServiceFixture.Response.reply(200, voicebox), .failure(.cannotConnectToHost)] {
            ServiceFixture.install { request in request.httpMethod == "POST" ? .reply(200, wave) : response }
            var rejected = false
            do { try await read(1) }
            catch is LocalSpeechError { rejected = true }
            try LocalChecks.expect(rejected && ServiceFixture.methods == ["GET"],
                                   "An unchecked service received the selected text")
        }
        try LocalChecks.expect(correctRequests == ["GET", "POST", "POST"],
                               "One health request should cover all segments in a session")

        ServiceFixture.install { request in request.httpMethod == "POST" ? .reply(200, wave) : .pending }
        let interrupted = Task { try await read(1) }
        defer { interrupted.cancel() }
        try await wait { !ServiceFixture.methods.isEmpty }
        interrupted.cancel()
        var cancelled = false
        do { try await interrupted.value }
        catch is CancellationError { cancelled = true }
        try LocalChecks.expect(cancelled && ServiceFixture.methods == ["GET"],
                               "Cancelling the probe allowed a later speech request")
    }

    nonisolated private static func voiceboxFixture(qwenInstalled: Bool = false,
                                        extra: @escaping (String) -> ServiceFixture.Response) {
        let id = LocalSpeechModel.voiceboxQwen.id, repo = LocalSpeechModel.qwenID
        ServiceFixture.install { request in
            func json(_ object: [String: Any]) -> ServiceFixture.Response {
                .reply(200, try! JSONSerialization.data(withJSONObject: object))
            }
            let path = request.url?.path ?? ""
            switch path {
            case "/models/status":
                return json(["models": [(id, repo), ("kokoro", "hexgrad/Kokoro-82M")].map { name, repo in
                    ["model_name": name, "display_name": name, "hf_repo_id": repo, "engine": name,
                     "downloaded": name == "kokoro" || qwenInstalled, "available": true,
                     "downloading": false] as [String: Any]
                }])
            case "/v1/audio/voices":
                return json(["data": [id, "kokoro"].map {
                    ["id": "\($0):test", "name": "Test", "engine": $0, "kind": "preset", "source": "engine"]
                }])
            default: return extra(path)
            }
        }
    }

    private static func checkOptionalVerification() async throws {
        let qwen = LocalSpeechModel.voiceboxQwen.id
        for status in [500, -1, 409, 404, 200, 201] {
            voiceboxFixture { path in
                guard path == "/readtext/shared-qwen" else { return .reply(404, Data()) }
                if status == -1 { return .failure(.timedOut) }
                if status == 201 {
                    ServiceFixture.install { _ in .reply(500, Data()) }
                    return .reply(200, Data(#"{"repaired":true,"missing_bytes":0}"#.utf8))
                }
                return .reply(status, Data(#"{"repaired":false,"missing_bytes":null}"#.utf8))
            }
            let lib = LocalModelLibrary(provider: .voicebox, configuration: ServiceFixture.configuration())
            lib.refresh()
            try await wait { lib.operation == nil }
            try LocalChecks.expect(lib.catalogState == .ready && lib.model("kokoro") != nil &&
                lib.model(qwen) == nil && lib.failure == nil, "Optional Qwen check \(status) hid Kokoro")
        }
        voiceboxFixture { _ in
            Thread.sleep(forTimeInterval: 0.3)
            return .failure(.timedOut)
        }
        let slow = LocalModelLibrary(provider: .voicebox, configuration: ServiceFixture.configuration())
        try await slow.ensureCatalog(for: "kokoro")
        try LocalChecks.expect(slow.operation != nil && slow.model("kokoro") != nil, "Slow Qwen blocked Kokoro")
        try await slow.ensureCatalog(for: qwen)
        try LocalChecks.expect(slow.operation == nil && slow.model(qwen) == nil, "Published unverified Qwen")
        voiceboxFixture { _ in .failure(.secureConnectionFailed) }
        let untrusted = LocalModelLibrary(provider: .voicebox, configuration: ServiceFixture.configuration())
        untrusted.refresh()
        try await wait { untrusted.operation == nil }
        try LocalChecks.expect(untrusted.catalogState == .failed, "A failed identity check left the catalog ready")
        for failure in [ServiceFixture.Response.failure(.secureConnectionFailed), .reply(500, Data())] {
            ServiceFixture.install { _ in failure }
            let lib = LocalModelLibrary(provider: .voicebox, configuration: ServiceFixture.configuration())
            lib.refresh()
            try await wait { lib.operation == nil }
            try LocalChecks.expect(lib.catalogState == .failed && lib.installed.isEmpty, "Trusted a failed base catalog")
        }
        print("PASS optional Qwen failures preserve Kokoro and base failures still block")
    }

    private static func checkRecoveryFeedback() async throws {
        let qwen = LocalSpeechModel.voiceboxQwen.id
        for (status, body, expected) in [
            (409, "", "busy"),
            (200, #"{"repaired":false,"missing_bytes":null,"busy":true}"#, "busy"),
            (200, #"{"repaired":false,"missing_bytes":null}"#, "unverifiedFiles"),
            (500, "", "unverifiedFiles"),
            (404, "", "unknownSize")
        ] {
            voiceboxFixture { path in
                if path == "/system/readiness" {
                    return .reply(200, Data(#"{"capabilities":[{"id":"speech","model_name":"\#(qwen)","state":"not_downloaded"}]}"#.utf8))
                }
                return .reply(status, Data(body.utf8))
            }
            let lib = LocalModelLibrary(provider: .voicebox, configuration: ServiceFixture.configuration())
            lib.inspect(qwen)
            try await wait { lib.operation == nil }
            try LocalChecks.expect(lib.inspection?.issue?.rawValue == expected && lib.inspection?.bytes == nil,
                                   "Expected \(expected) for \(status), got \(String(describing: lib.inspection?.issue))")
            let posts = ServiceFixture.methods.filter { $0 == "POST" }.count
            try LocalChecks.expect(posts == (expected == "busy" ? 2 : 1), "Unexpected verification retry count")
            voiceboxFixture { path in
                guard path == "/readtext/shared-qwen" else { return .reply(404, Data()) }
                return .reply(200, Data(#"{"repaired":false,"missing_bytes":682293092}"#.utf8))
            }
            lib.inspect(qwen)
            try await wait { lib.operation == nil }
            try LocalChecks.expect(lib.inspection?.bytes == 682_293_092 && lib.inspection?.issue == nil &&
                                   ServiceFixture.methods.filter { $0 == "POST" }.count == 1,
                                   "Recheck did not restore the verified missing-byte estimate")
        }
        voiceboxFixture { _ in .reply(200, Data(#"{"repaired":false,"missing_bytes":0,"cache_ready":true}"#.utf8)) }
        let cached = LocalModelLibrary(provider: .voicebox, configuration: ServiceFixture.configuration())
        cached.inspect(qwen)
        try await wait { cached.operation == nil }
        try LocalChecks.expect(cached.inspection?.bytes == 0 && cached.inspection?.passedCompatibility == true &&
                               cached.model(qwen) == nil, "Cached files still need setup, not another full download")
        // A writer can finish during the one automatic recheck.
        voiceboxFixture { _ in
            voiceboxFixture(qwenInstalled: true) { _ in .reply(404, Data()) }
            return .reply(409, Data())
        }
        let recovered = LocalModelLibrary(provider: .voicebox, configuration: ServiceFixture.configuration())
        recovered.inspect(qwen)
        try await wait { recovered.operation == nil }
        try LocalChecks.expect(recovered.model(qwen) != nil && recovered.inspection?.issue == nil &&
                               !ServiceFixture.methods.contains("POST"), "Busy recovery requested a second download")
        print("PASS busy, uncertain files and unknown size offer separate bounded recovery")
    }

    private static func checkSilentPreparation() async throws {
        let defaults = UserDefaults.standard
        let keys = ["speechSource", "localSpeechProvider", "voiceboxSpeechModel", "voiceboxSpeechVoice",
                    "autoManageLocalServices"]
        let saved = keys.map { ($0, defaults.object(forKey: $0)) }
        defer { for (key, value) in saved { defaults.set(value, forKey: key) } }
        defaults.set("local", forKey: "speechSource")
        defaults.set("voicebox", forKey: "localSpeechProvider")
        defaults.set("kokoro", forKey: "voiceboxSpeechModel")
        defaults.set("kokoro:test", forKey: "voiceboxSpeechVoice")
        defaults.set(true, forKey: "autoManageLocalServices")
        voiceboxFixture { _ in .reply(404, Data()) }
        let manager = LocalServiceManager(probe: { _, _ in .connected }, installed: { _ in true },
                                          launch: { _, _, _ in throw LocalSpeechError.startFailed })
        let lib = LocalModelLibrary(provider: .voicebox, configuration: ServiceFixture.configuration())
        let reader = Reader(readKey: { nil }, selectionAuthorized: { true }, voiceboxModels: lib, localServices: manager)
        defer { reader.tearDown() }
        var requests: [String] = []
        var release = false
        reader.makeLocalSpeech = { _, _, _ in
            StubSpeech { text, audio in
                requests.append(text)
                if text == "Hello." {
                    while !release { try await Task.sleep(for: .milliseconds(5)) }
                    throw LocalSpeechError.invalidAudio
                }
                try audio(Data(repeating: 0, count: 4800))
            }
        }
        reader.restoreSpeechSetup()
        try await wait { requests.count == 1 }
        lib.refresh()
        try await wait { lib.operation == nil }
        try LocalChecks.expect(reader.modelPreparation == .preparing && requests == ["Hello."] &&
                               !reader.previewing && !reader.canReplay, "Preparation created a preview or ran twice")
        reader.startLocalSample(.init(text: "Read only this.", sourceName: "Test"))
        try await Task.sleep(for: .milliseconds(50))
        try LocalChecks.expect(requests == ["Hello."] && reader.preparingReading, "Concurrent cold loads")
        release = true
        try await wait { reader.canReplay }
        try LocalChecks.expect(requests == ["Hello.", "Read only this."] && reader.modelPreparation == .ready,
                               "Failed preparation blocked direct reading or leaked warm-up text")
        reader.stop()
        reader.autoManageLocalServices = false
        try await wait { manager.state == .ready && lib.operation == nil }
        try LocalChecks.expect(requests.count == 2 && reader.modelPreparation == .idle, "Manual mode warmed a model")
        print("PASS silent model preparation coalesces, preserves direct reading on failure and respects manual mode")
    }

    private static func checkWarmSelection() async throws {
        let qwen = LocalSpeechModel.voiceboxQwen.id
        let defaults = UserDefaults.standard
        let saved = ["speechSource", "localSpeechProvider", "voiceboxSpeechModel", "voiceboxSpeechVoice", "interfaceLanguage"]
            .map { ($0, defaults.object(forKey: $0)) }
        defer { for (key, value) in saved { defaults.set(value, forKey: key) } }
        defaults.set("local", forKey: "speechSource")
        defaults.set("voicebox", forKey: "localSpeechProvider")
        defaults.set(qwen, forKey: "voiceboxSpeechModel")
        defaults.set(qwen + ":test", forKey: "voiceboxSpeechVoice")
        func stream(_ state: String) {
            voiceboxFixture(qwenInstalled: true) { path in
                guard path == "/readtext/stream" else { return .reply(404, Data()) }
                return .reply(200, Data(#"{"model":"\#(qwen)","state":"\#(state)"}"#.utf8))
            }
        }
        stream("warming")
        var authorized = true
        var requests: [String] = []
        let manager = LocalServiceManager(probe: { _, _ in .connected }, installed: { _ in false },
                                          launch: { _, _, _ in throw LocalSpeechError.startFailed })
        let lib = LocalModelLibrary(provider: .voicebox, configuration: ServiceFixture.configuration())
        let reader = Reader(readKey: { nil }, selectionAuthorized: { authorized },
                            voiceboxModels: lib, localServices: manager)
        defer { reader.tearDown() }
        reader.makeLocalSpeech = { _, _, _ in
            StubSpeech { text, audio in
                requests.append(text)
                try audio(Data(repeating: 0, count: 4800))
            }
        }
        reader.restoreSpeechSetup()
        try await wait { lib.voiceboxAcceleration == .warming && lib.model(qwen) != nil }
        func select(_ text: String) { reader.startLocalSample(.init(text: text, sourceName: "Test")) }
        do {
            try await lib.waitForVoicebox(modelID: qwen, timeout: .zero)
            throw ReadError("Warm-up wait exceeded its deadline")
        } catch LocalSpeechError.voiceboxNotReady {}
        select("Stop.")
        try await Task.sleep(for: .milliseconds(80))
        try LocalChecks.expect(reader.preparingReading && requests.isEmpty, "Selection sent while Voicebox was warming")
        reader.stop()
        select("Revoked.")
        try await Task.sleep(for: .milliseconds(50))
        authorized = false
        stream("ready")
        try await wait { !reader.preparingReading }
        try LocalChecks.expect(requests.isEmpty && !reader.canRetryReading, "Revoked selection sent or retained")
        authorized = true
        stream("warming")
        await lib.refreshAcceleration()
        select("Revoked before regrant.")
        authorized = false
        reader.refreshSelectionPermission()
        authorized = true
        reader.refreshSelectionPermission()
        try LocalChecks.expect(!reader.preparingReading && !reader.canRetryReading, "Regrant revived pending text")
        select("Old.")
        await Task.yield()
        select("Latest.")
        reader.language = .japanese
        try await Task.sleep(for: .milliseconds(50))
        stream("ready")
        try await wait { reader.canReplay }
        try LocalChecks.expect(requests == ["Latest."], "Warm-up did not send exactly the latest selection")
        let recording = reader.player.recording
        for language in [AppLanguage.simplifiedChinese, .english] {
            reader.language = language
            try LocalChecks.expect(reader.canReplay && reader.player.recording === recording &&
                                   reader.localProvider == .voicebox && reader.voiceboxModelID == qwen &&
                                   reader.voiceboxVoiceID == qwen + ":test",
                                   "Changing the interface language affected the local voice or reading")
        }
        reader.stop()
        stream("ready")
        select("Hot.")
        try await wait { reader.canReplay }
        try LocalChecks.expect(requests == ["Latest.", "Hot."] && ServiceFixture.methods.isEmpty,
                               "Ready Voicebox performed an extra readiness check")
        reader.stop()
        stream("warming")
        await lib.refreshAcceleration()
        guard let model = lib.model(qwen), let voice = model.voices.first else { throw LocalSpeechError.missingModel }
        reader.previewLocalModel(model, voice: voice)
        try await Task.sleep(for: .milliseconds(50))
        try LocalChecks.expect(reader.previewing && requests.count == 2, "Preview bypassed warm-up")
        stream("ready")
        try await wait { requests.count == 3 }
        reader.stopPreview()
        stream("unavailable")
        await lib.refreshAcceleration()
        select("Retry once.")
        try await wait { reader.canRetryReading }
        try LocalChecks.expect(requests.count == 3, "Unavailable model received the text")
        stream("ready")
        reader.retryReading()
        try await wait { reader.canReplay }
        try LocalChecks.expect(requests.count == 4 && requests.last == "Retry once.", "Explicit retry lost the passage")
        reader.stop()
        stream("warming")
        await lib.refreshAcceleration()
        select("Do not forward.")
        try await Task.sleep(for: .milliseconds(50))
        reader.selectProvider(.openAI)
        try LocalChecks.expect(!reader.preparingReading && !reader.canRetryReading && requests.count == 4,
                               "Pending selection survived a provider change")
        print("PASS Voicebox waits for warm-up, keeps authorized text, gates previews and preserves reading across interface languages")
    }

    static func checkSharedModelDeletion() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("ReadText-ModelTest-\(UUID())", isDirectory: true)
        let cache = root.appendingPathComponent("models", isDirectory: true)
        defer { try? files.removeItem(at: root) }
        let qwenRepo = LocalSpeechModel.qwenID
        let kokoroRepo = LocalSpeechModel.kokoroID
        let voiceboxQwen = LocalSpeechModel.voiceboxQwen.id
        func directory(_ repo: String) -> URL {
            cache.appendingPathComponent("models--" + repo.replacingOccurrences(of: "/", with: "--"))
        }
        let qwen = directory(qwenRepo)
        let kokoro = directory(kokoroRepo)
        let voiceboxKokoro = directory("hexgrad/Kokoro-82M")
        let log = cache.appendingPathComponent("unloaded")
        let revision = String(repeating: "a", count: 40)
        let digest = String(repeating: "b", count: 64)
        let config = String(repeating: "c", count: 40)
        let tree = Data("""
        {"format_version":1,"files":{"config.json":{"size":2,"blob_id":"\(config)"},
        "model.safetensors":{"size":2,"blob_id":"\(config)","lfs_sha256":"\(digest)","lfs_size":2},
        "README.md":{"size":17,"blob_id":"\(config)"}}}
        """.utf8)
        let record = Data("""
        {"commit":"\(revision)","files":["config.json","model.safetensors"]}
        """.utf8)
        let locks = cache.appendingPathComponent(".locks/" + kokoro.lastPathComponent)
        let lockPath = locks.appendingPathComponent(digest + ".lock").path
        var moved = [String]()
        var trashUnavailable = false
        func trash(_ url: URL) throws {
            if trashUnavailable { throw CocoaError(.fileWriteNoPermission) }
            if url.path == kokoro.path {
                let writer = open(lockPath, O_WRONLY | O_EXLOCK | O_NONBLOCK)
                if writer >= 0 { close(writer) }
                try LocalChecks.expect(writer < 0 && errno == EWOULDBLOCK, "Released the writer lock before the move")
            }
            try files.moveItem(at: url, to: root.appendingPathComponent(url.lastPathComponent))
            moved.append(url.lastPathComponent)
        }
        let legacy = root.appendingPathComponent("legacy")
        let resumed = root.appendingPathComponent("resumed")
        let lostReply = root.appendingPathComponent("lost-reply")
        let hiddenQwen = root.appendingPathComponent("hidden-qwen")
        let unreachableMLX = root.appendingPathComponent("unreachable-mlx")
        let downloading = root.appendingPathComponent("downloading")
        let marker = root.appendingPathComponent("downloading-main")
        let transfer = root.appendingPathComponent("voicebox-request")
        let unknown = root.appendingPathComponent("unknown-cache")
        let offline = root.appendingPathComponent("offline")
        for model in [qwen, kokoro, voiceboxKokoro] {
            let snapshot = model.appendingPathComponent("snapshots/" + revision)
            try files.createDirectory(at: snapshot, withIntermediateDirectories: true)
            try files.createDirectory(at: model.appendingPathComponent("refs"), withIntermediateDirectories: true)
            try files.createDirectory(at: model.appendingPathComponent("blobs"), withIntermediateDirectories: true)
            try Data(revision.utf8).write(to: model.appendingPathComponent("refs/main"))
            try Data([7, 8]).write(to: model.appendingPathComponent("blobs/" + digest))
            try Data("{}".utf8).write(to: model.appendingPathComponent("blobs/" + config))
            try files.createSymbolicLink(atPath: snapshot.appendingPathComponent("config.json").path,
                                         withDestinationPath: "../../blobs/" + config)
            let weight = model == voiceboxKokoro ? "kokoro-v1_0.pth" : "model.safetensors"
            try files.createSymbolicLink(atPath: snapshot.appendingPathComponent(weight).path,
                                         withDestinationPath: "../../blobs/" + digest)
            if model != voiceboxKokoro {
                try files.createDirectory(at: model.appendingPathComponent("trees"), withIntermediateDirectories: true)
                try tree.write(to: model.appendingPathComponent("trees/\(revision).json"))
            }
        }
        try files.createDirectory(at: qwen.appendingPathComponent(".voicebox"), withIntermediateDirectories: true)
        let verified = qwen.appendingPathComponent(".voicebox/verified-main.json")
        try record.write(to: verified)
        let bin = root.appendingPathComponent("mlx/v2/venv/bin", isDirectory: true)
        try files.createDirectory(at: bin, withIntermediateDirectories: true)
        let interpreter = bin.appendingPathComponent("python")
        try "#!/bin/sh\n[ \"$1\" = -I ] || exit 1\nshift\nexec /bin/sh \"$@\"\n".write(to: interpreter, atomically: true, encoding: .utf8)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: interpreter.path)
        let helper = root.appendingPathComponent("models.sh")
        try """
        if [ "$2" = inspect ]; then
            size=900000000000000
            if [ -f "$1/small" ]; then size=1; fi
            echo '{"inspection":{"id":"\(qwenRepo)","bytes":'"$size"',"revision":"fixture"}}'
            exit 0
        fi
        if [ "$2" = download ]; then
            touch "$1/request"
            if [ ! -f "$1/retry" ]; then
                echo '{"error":"[Errno 28] No space left on device"}'
                exit 1
            fi
            mkdir "$1/\(qwen.lastPathComponent)" || exit 1
        fi
        printf '{"models":['
        separator=''
        for id in '\(qwenRepo)' '\(kokoroRepo)'; do
            folder=$(printf '%s' "$id" | sed 's|/|--|')
            if [ -d "$1/models--$folder" ]; then
                printf '%s{"id":"%s","kind":"test","bytes":1,"voices":[{"id":"test"}]}' "$separator" "$id"
                separator=','
            fi
        done
        printf ']}\n'
        """.write(to: helper, atomically: true, encoding: .utf8)

        ServiceFixture.install { request in
            func json(_ object: [String: Any]) -> ServiceFixture.Response {
                .reply(200, (try? JSONSerialization.data(withJSONObject: object)) ?? Data())
            }
            switch (request.httpMethod, request.url?.path) {
            case ("GET", "/"): return json(["message": "MLX Audio API server"])
            case ("GET", "/health"): return json(["status": "healthy", "backend_type": "mlx"])
            case ("GET", "/readtext/stream"):
                return json(["model": voiceboxQwen, "state": files.fileExists(atPath: log.path) ? "model_missing" : "ready"])
            case ("GET", "/system/readiness"):
                return json(["capabilities": [["id": "speech", "model_name": voiceboxQwen,
                    "state": "not_downloaded", "size_mb": 900_000_000]]])
            case ("POST", "/models/download"):
                try? Data().write(to: transfer)
                return .reply(500, Data())
            case ("POST", "/readtext/shared-qwen"):
                if request.url?.query == "resume=true" {
                    try? Data().write(to: resumed)
                    return json(["repaired": true])
                }
                guard files.fileExists(atPath: marker.path) else { return .reply(404, Data()) }
                if !files.fileExists(atPath: qwen.path) { return json(["missing_bytes": 42, "repaired": false]) }
                try? files.removeItem(at: marker)
                return json(["missing_bytes": 0, "repaired": true])
            case ("GET", "/models/cache-dir"):
                if files.fileExists(atPath: offline.path) { return .failure(.cannotConnectToHost) }
                return files.fileExists(atPath: unknown.path) ? .reply(503, Data()) : json(["path": cache.path])
            case ("GET", "/models/status"):
                return json(["models": [(voiceboxQwen, qwenRepo, qwen), ("kokoro", "hexgrad/Kokoro-82M", voiceboxKokoro)].map { id, repo, file in
                    ["model_name": id, "display_name": id, "hf_repo_id": repo, "engine": id,
                     "downloaded": files.fileExists(atPath: file.path) &&
                        !(id == voiceboxQwen && files.fileExists(atPath: marker.path)),
                     "available": !(id == voiceboxQwen && files.fileExists(atPath: hiddenQwen.path)),
                     "downloading": id == voiceboxQwen && files.fileExists(atPath: downloading.path)] as [String: Any]
                }])
            case ("GET", "/v1/audio/voices"):
                return json(["data": [voiceboxQwen, "kokoro"].map {
                    ["id": "\($0):test", "name": "Test", "engine": $0, "kind": "preset", "source": "engine"]
                }])
            case ("DELETE", "/v1/models"):
                return files.fileExists(atPath: unreachableMLX.path) ? .failure(.notConnectedToInternet) : .reply(204, Data())
            case ("DELETE", "/readtext/loaded-models/\(voiceboxQwen)"):
                guard !files.fileExists(atPath: legacy.path),
                      request.url?.query?.removingPercentEncoding == "repository=" + qwenRepo else { return .reply(403, Data()) }
                do {
                    try Data("\(qwenRepo)\n".utf8).write(to: log)
                    if files.fileExists(atPath: lostReply.path) { return .failure(.networkConnectionLost) }
                    return json(["repository": qwenRepo])
                } catch { return .reply(404, Data()) }
            default: return .reply(404, Data())
            }
        }

        let defaults = UserDefaults.standard
        let keys = ["speechSource", "localSpeechProvider", "mlxSpeechModel", "mlxSpeechVoice", "voiceboxSpeechModel", "localSpeechPorts"]
        let previous = keys.map { ($0, defaults.object(forKey: $0)) }
        defer { for (key, value) in previous { defaults.set(value, forKey: key) } }
        defaults.set("local", forKey: "speechSource")
        defaults.set(["mlxAudio": 47897, "voicebox": 47898], forKey: "localSpeechPorts")
        let mlx = LocalModelLibrary(root: root, helper: helper, port: 47897, configuration: ServiceFixture.configuration(), trash: trash)
        let voicebox = LocalModelLibrary(root: root, provider: .voicebox, port: 47898, configuration: ServiceFixture.configuration(), trash: trash)
        let pending = LocalModelLibrary(root: root, helper: helper, port: 47897, configuration: ServiceFixture.configuration())
        pending.refresh()
        do {
            try await pending.ensureCatalog { false }
            throw ReadError("A cancelled selection outlived a pending model list")
        } catch is CancellationError {}
        try await wait { pending.operation == nil }
        try LocalChecks.expect(pending.catalogState == .ready, "Cancelling the reader discarded the catalog")
        // The other service is still cold, with no saved selection.
        defaults.removeObject(forKey: "mlxSpeechModel")
        defaults.set("kokoro", forKey: "voiceboxSpeechModel")
        defaults.set("voicebox", forKey: "localSpeechProvider")
        voicebox.refresh()
        try await wait { voicebox.operation == nil }
        let cold = Reader(mlxModels: mlx, voiceboxModels: voicebox)
        guard let selected = voicebox.model(voiceboxQwen) else { throw ReadError("Missing Voicebox fixture") }
        func review(_ library: LocalModelLibrary, _ model: LocalSpeechModel) async throws -> ModelRemoval {
            var review: ModelRemoval?
            library.reviewRemoval(model) { review = $0 }
            try await wait { library.operation == nil }
            guard let review else { throw ReadError("Could not inspect a managed model") }
            return review
        }
        let selectedReview = try await review(voicebox, selected)
        try LocalChecks.expect(selectedReview.bytes == 44 + tree.count + record.count, "Size must count each blob once")
        guard let legacyModel = voicebox.model("kokoro") else { throw ReadError("Missing Kokoro fixture") }
        _ = try await review(voicebox, legacyModel)
        cold.deleteLocalModel(selectedReview, in: voicebox)
        try await wait { voicebox.operation == nil && mlx.operation == nil }
        try LocalChecks.expect(files.fileExists(atPath: qwen.path),
                               "A cold MLX catalog lost its default model")
        defaults.set("missing-model", forKey: "mlxSpeechModel")
        let stale = Reader(mlxModels: mlx, voiceboxModels: voicebox)
        stale.deleteLocalModel(selectedReview, in: voicebox)
        try await wait { voicebox.operation == nil && mlx.operation == nil }
        try LocalChecks.expect(files.fileExists(atPath: qwen.path), "A stale preference bypassed the fallback")
        print("PASS cold and stale peer preferences protect the shared default")
        mlx.refresh()
        try await mlx.ensureCatalog()
        try LocalChecks.expect(mlx.model(qwenRepo) != nil, "The first selection outran the initial catalog")
        mlx.refresh()
        voicebox.refresh()
        try await wait { mlx.operation == nil && voicebox.operation == nil }

        func delete(from library: LocalModelLibrary, id: String, mlxChoice: String, voiceboxChoice: String) async throws {
            defaults.set(library.provider.rawValue, forKey: "localSpeechProvider")
            defaults.set(mlxChoice, forKey: "mlxSpeechModel")
            defaults.set(voiceboxChoice, forKey: "voiceboxSpeechModel")
            let reader = Reader(mlxModels: mlx, voiceboxModels: voicebox)
            guard let model = library.model(id) else { throw ReadError("The test model is missing.") }
            reader.deleteLocalModel(try await review(library, model), in: library)
            try await wait { mlx.operation == nil && voicebox.operation == nil }
        }

        try await delete(from: voicebox, id: voiceboxQwen, mlxChoice: qwenRepo, voiceboxChoice: "kokoro")
        try LocalChecks.expect(files.fileExists(atPath: qwen.path), "Voicebox deleted MLX Audio's selected Qwen weights")
        try await delete(from: mlx, id: qwenRepo, mlxChoice: kokoroRepo, voiceboxChoice: "missing-model")
        try LocalChecks.expect(files.fileExists(atPath: qwen.path), "MLX Audio deleted Voicebox's fallback Qwen weights")

        guard let independent = mlx.model(kokoroRepo) else { throw ReadError("Missing MLX test model") }
        let reviewed = try await review(mlx, independent)
        let snapshot = kokoro.appendingPathComponent("snapshots/" + revision)
        func expectBlocked(_ reason: String) async throws {
            var allowed = false
            mlx.reviewRemoval(independent) { _ in allowed = true }
            try await wait { mlx.operation == nil }
            try LocalChecks.expect(!allowed && mlx.failure != nil && moved.isEmpty, reason)
        }
        try files.createDirectory(at: locks, withIntermediateDirectories: true)
        let writer = open(lockPath, O_WRONLY | O_CREAT | O_EXLOCK | O_NONBLOCK, 0o600)
        guard writer >= 0 else { throw ReadError("Could not lock the model fixture") }
        do {
            defer { close(writer) }
            try await expectBlocked("Active download allowed removal")
        }
        let otherCache = root.appendingPathComponent("other-cache")
        try files.moveItem(at: cache, to: otherCache)
        try files.createSymbolicLink(at: cache, withDestinationURL: otherCache)
        try await expectBlocked("Redirected cache allowed removal")
        try files.removeItem(at: cache)
        try files.moveItem(at: otherCache, to: cache)
        let other = "snapshots/" + String(repeating: "c", count: 40)
        for path in ["notes.txt", "snapshots/" + revision + "/personal.mp3", "blobs/" + digest + ".incomplete", other] {
            let extra = kokoro.appendingPathComponent(path)
            if path == other { try files.createDirectory(at: extra, withIntermediateDirectories: true) }
            else { try Data("personal".utf8).write(to: extra) }
            try await expectBlocked("Unrecognized model contents allowed removal")
            try files.removeItem(at: extra)
        }
        let link = snapshot.appendingPathComponent("sample.wav")
        try files.createSymbolicLink(at: link, withDestinationURL: root)
        try await expectBlocked("An outside link was accepted")
        try files.removeItem(at: link)
        try files.createSymbolicLink(atPath: link.path, withDestinationPath: "../../blobs/" + digest)
        try await expectBlocked("A link absent from the cached tree was accepted")
        try files.removeItem(at: link)
        let treePath = kokoro.appendingPathComponent("trees/\(revision).json")
        try Data("personal".utf8).write(to: treePath)
        try await expectBlocked("An unrelated file in place of a tree was accepted")
        try tree.write(to: treePath)
        let blob = kokoro.appendingPathComponent("blobs/" + digest)
        try Data([7]).write(to: blob)
        try await expectBlocked("Truncated weights were accepted")
        try Data([7, 8]).write(to: blob)
        let ref = kokoro.appendingPathComponent("refs/main")
        try files.removeItem(at: ref)
        try await expectBlocked("A snapshot with no current revision was accepted")
        try Data(revision.utf8).write(to: ref)
        let fragment = kokoro.appendingPathComponent("blobs/" + digest + ".12345678.incomplete")
        try Data([8]).write(to: fragment)
        try await expectBlocked("Mismatched partial content was accepted")
        try Data([7]).write(to: fragment)
        _ = try await review(mlx, independent)
        try Data("{}".utf8).write(to: verified)
        var invalidRecordAccepted = false
        voicebox.reviewRemoval(selected) { _ in invalidRecordAccepted = true }
        try await wait { voicebox.operation == nil }
        try LocalChecks.expect(!invalidRecordAccepted && voicebox.failure != nil, "Bad Voicebox record accepted")
        try record.write(to: verified)
        defaults.set("mlxAudio", forKey: "localSpeechProvider")
        defaults.set(qwenRepo, forKey: "mlxSpeechModel")
        let reader = Reader(mlxModels: mlx, voiceboxModels: voicebox)
        reader.folder = snapshot
        reader.deleteLocalModel(try await review(mlx, independent), in: mlx)
        try await wait { mlx.operation == nil }
        try LocalChecks.expect(mlx.failure != nil && moved.isEmpty, "An export folder was moved")
        reader.folder = nil
        try Data().write(to: unreachableMLX)
        reader.deleteLocalModel(try await review(mlx, independent), in: mlx)
        try await wait { mlx.operation == nil }
        try LocalChecks.expect(mlx.failure != nil && moved.isEmpty, "An ambiguous connection error allowed removal")
        try files.removeItem(at: unreachableMLX)
        reader.deleteLocalModel(reviewed, in: mlx)
        try await wait { mlx.operation == nil }
        try LocalChecks.expect(mlx.failure != nil && moved.isEmpty, "Stale folder review was accepted")
        let backup = root.appendingPathComponent("saved-model")
        for swap in [false, true] {
            let export = (swap ? kokoro : snapshot).appendingPathComponent("personal.mp3")
            var checks = 0
            mlx.delete(try await review(mlx, independent), sharingWith: nil) { _ in
                checks += 1
                if checks == 3 { // Last idle check after unloading and rescanning.
                    if swap {
                        try files.moveItem(at: kokoro, to: backup)
                        try files.createDirectory(at: kokoro, withIntermediateDirectories: false)
                    }
                    try Data([42]).write(to: export)
                }
            }
            try await wait { mlx.operation == nil }
            try LocalChecks.expect(mlx.failure != nil && moved.isEmpty && files.fileExists(atPath: export.path),
                                   "A changed folder was moved")
            try files.removeItem(at: export)
            if swap {
                try files.removeItem(at: kokoro)
                try files.moveItem(at: backup, to: kokoro)
            }
        }
        print("PASS model removal protects personal files, exports, multiple revisions, downloads and stale reviews")

        try Data().write(to: hiddenQwen)
        try await delete(from: mlx, id: qwenRepo, mlxChoice: kokoroRepo, voiceboxChoice: "kokoro")
        try LocalChecks.expect(mlx.failure != nil && moved.isEmpty, "Incomplete peer catalog allowed shared deletion")
        try files.removeItem(at: hiddenQwen)
        try Data().write(to: marker)
        try await delete(from: mlx, id: qwenRepo, mlxChoice: kokoroRepo, voiceboxChoice: voiceboxQwen)
        try LocalChecks.expect(mlx.failure != nil && moved.isEmpty, "A selected but temporarily unavailable peer model was removed")
        try files.removeItem(at: marker)
        try Data().write(to: downloading)
        try await delete(from: mlx, id: qwenRepo, mlxChoice: kokoroRepo, voiceboxChoice: "kokoro")
        try LocalChecks.expect(files.fileExists(atPath: qwen.path), "A Voicebox download in progress lost its weights")
        try files.removeItem(at: downloading)
        try Data().write(to: unknown)
        try await delete(from: mlx, id: qwenRepo, mlxChoice: kokoroRepo, voiceboxChoice: "kokoro")
        try LocalChecks.expect(files.fileExists(atPath: qwen.path), "Unknown Voicebox cache status allowed deletion")
        try files.removeItem(at: unknown)
        try Data().write(to: offline)
        try await delete(from: mlx, id: qwenRepo, mlxChoice: kokoroRepo, voiceboxChoice: "kokoro")
        try LocalChecks.expect(files.fileExists(atPath: qwen.path), "An offline peer was treated as independent")
        try files.removeItem(at: offline)

        try Data().write(to: legacy)
        try await delete(from: mlx, id: qwenRepo, mlxChoice: kokoroRepo, voiceboxChoice: "kokoro")
        try LocalChecks.expect(mlx.failure != nil && moved.isEmpty && !files.fileExists(atPath: log.path),
                               "An older Voicebox service allowed unsafe deletion")
        try files.removeItem(at: legacy)
        try Data().write(to: lostReply)
        try await delete(from: mlx, id: qwenRepo, mlxChoice: kokoroRepo, voiceboxChoice: "kokoro")
        try LocalChecks.expect(mlx.failure != nil && moved.isEmpty && files.fileExists(atPath: resumed.path),
                               "A lost unload reply left Voicebox without its model")
        try files.removeItem(at: lostReply)
        try files.removeItem(at: resumed)
        trashUnavailable = true
        try await delete(from: voicebox, id: voiceboxQwen, mlxChoice: kokoroRepo, voiceboxChoice: "kokoro")
        try LocalChecks.expect(voicebox.failure != nil && moved.isEmpty && files.fileExists(atPath: qwen.path)
                               && files.fileExists(atPath: resumed.path), "Trash failure lost the model or its warm-up")
        trashUnavailable = false
        try files.removeItem(at: log)
        try await delete(from: mlx, id: qwenRepo, mlxChoice: kokoroRepo, voiceboxChoice: "kokoro")
        let deletions = try String(contentsOf: log, encoding: .utf8)
        try LocalChecks.expect(!files.fileExists(atPath: qwen.path) && deletions == "\(qwenRepo)\n" &&
                               mlx.model(qwenRepo) == nil && voicebox.model(voiceboxQwen) == nil,
                               "Idle shared weights were not deleted once and refreshed in both lists")
        try await delete(from: mlx, id: kokoroRepo, mlxChoice: qwenRepo, voiceboxChoice: "kokoro")
        try LocalChecks.expect(!files.fileExists(atPath: kokoro.path) && files.fileExists(atPath: voiceboxKokoro.path)
                               && moved == [qwen.lastPathComponent, kokoro.lastPathComponent],
                               "An independent Kokoro repository was blocked or its sibling was removed")

        defaults.set("mlxAudio", forKey: "localSpeechProvider")
        defaults.set(qwenRepo, forKey: "mlxSpeechModel")
        defaults.set("test", forKey: "mlxSpeechVoice")
        var granted = false
        let managed = LocalServiceManager(probe: { _, _ in .connected }, installed: { _ in true },
                                          launch: { _, _, _ in throw LocalSpeechError.startFailed })
        let testReader = Reader(readKey: { nil }, selectionAuthorized: { granted },
                                mlxModels: mlx, voiceboxModels: voicebox, localServices: managed)
        defer { testReader.tearDown() }
        var warmed: [String] = []
        var finishWarmup = false
        testReader.makeLocalSpeech = { provider, _, model in
            StubSpeech { _, audio in
                warmed.append(provider.rawValue + "/" + model.id)
                while !finishWarmup { try await Task.sleep(for: .milliseconds(10)) }
                try audio(Data(repeating: 0, count: 4800))
            }
        }
        testReader.restoreSpeechSetup()
        let menu = ProviderMenu(reader: testReader, mlx: mlx, voicebox: voicebox, settings: { _ in })
        voicebox.applyConnection(.connected)
        try await wait { managed.state == .ready && mlx.operation == nil && voicebox.operation == nil }
        // Both catalogs now lack Qwen. A huge estimate must never reach either downloader.
        for (lib, id) in [(mlx, qwenRepo), (voicebox, voiceboxQwen)] {
            lib.inspect(id)
            try await wait { lib.operation == nil }
            try LocalChecks.expect(lib.inspection?.bytes == 900_000_000_000_000, "Missing size fixture")
            testReader.downloadLocalModel(in: lib)
            try await wait { lib.operation == nil }
            try LocalChecks.expect(lib.failure.map { testReader.text($0) }.map { $0.contains("disk space") } == true &&
                !files.fileExists(atPath: cache.appendingPathComponent("request").path) &&
                !files.fileExists(atPath: transfer.path), "A full volume reached the downloader")
        }
        try Data().write(to: marker)
        voicebox.inspect(voiceboxQwen)
        try await wait { voicebox.operation == nil }
        try LocalChecks.expect(voicebox.inspection?.bytes == 42, "Expected just the missing shared weights")
        try Data().write(to: cache.appendingPathComponent("small"))
        mlx.inspect(qwenRepo)
        try await wait { mlx.operation == nil }
        testReader.downloadLocalModel(in: mlx)
        try LocalChecks.expect(testReader.text(menu.status.1).contains("Downloading"), "Menu hid the transfer")
        testReader.downloadLocalModel(in: voicebox)
        try LocalChecks.expect(mlx.operation != nil && voicebox.operation == nil,
                               "The peer submitted a second download of the same weights")
        try await wait { mlx.operation == nil }
        try LocalChecks.expect(mlx.failure.map { testReader.text($0) }.map { $0.contains("disk space") } == true &&
            files.fileExists(atPath: cache.appendingPathComponent("request").path),
            "A write-time disk error was lost")
        try Data().write(to: cache.appendingPathComponent("retry"))
        testReader.downloadLocalModel(in: mlx)
        try await wait { mlx.operation == nil && voicebox.operation == nil }
        try LocalChecks.expect(mlx.model(qwenRepo) != nil && mlx.failure == nil, "Download could not recover")
        try await wait { !warmed.isEmpty }
        try LocalChecks.expect(testReader.text(menu.status.1) == "Preparing model…" &&
                               warmed == ["mlxAudio/" + qwenRepo], "Wrong provider, duplicate load or premature ready")
        testReader.startLocalSample(.init(text: "Permission revoked.", sourceName: "Test"))
        try await Task.sleep(for: .milliseconds(40))
        finishWarmup = true
        try await wait { !testReader.preparingReading && testReader.modelPreparation == .ready }
        try LocalChecks.expect(warmed.count == 1 && !testReader.canReplay, "Text sent without permission after waiting")
        print("PASS MLX download warms only the selected model and pending reads recheck access")
        try LocalChecks.expect(voicebox.model(voiceboxQwen) != nil, "Peer missed shared download completion")
        try LocalChecks.expect(!files.fileExists(atPath: marker.path), "Stale Voicebox marker after MLX completion")
        try Data().write(to: marker)
        voicebox.applyConnection(.checking)
        voicebox.applyConnection(.connected)
        try await wait { voicebox.operation == nil }
        try LocalChecks.expect(voicebox.model(voiceboxQwen) != nil && !files.fileExists(atPath: marker.path)
            && !files.fileExists(atPath: transfer.path), "Reconnect did not recover Qwen locally")
        print("PASS shared Qwen size, completion and offline peer recovery without download")
        testReader.promptForSelectionAccess = {}
        testReader.openAccessibilitySettings = { false }
        testReader.requestSelectionPermission()
        try LocalChecks.expect(testReader.text(menu.status.1) == "Allow Selection Access", "Premature ready state")
        granted = true
        try await wait { testReader.setupStep == nil && testReader.text(menu.status.1) == "Ready to Read" }
        try LocalChecks.expect(!testReader.requestedSelectionAccess, "Grant left the recovery actions visible")
        for access in [false, true, false, true] {
            granted = access
            testReader.refreshSelectionPermission()
            let expected = access ? "Ready to Read" : "Allow Selection Access"
            try LocalChecks.expect(testReader.text(menu.status.1) == expected &&
                                   (testReader.setupStep == nil) == access, "Stale selection permission in menu")
        }
        print("PASS active transfer status, shared completion and permission changes")
        print("PASS both volume checks, shared transfer exclusion, disk error and retry")
    }

    private static func wait(line: Int = #line, until condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() {
            guard ContinuousClock.now < deadline else { throw ReadError("The local service test timed out at line \(line).") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

final class ServiceFixture: URLProtocol, @unchecked Sendable {
    enum Response {
        case reply(Int, Data), failure(URLError.Code), pending, redirect
    }

    private static let lock = NSLock()
    private static var handler: (URLRequest) -> Response = { _ in .failure(.unsupportedURL) }
    private static var received: [String] = []

    static var methods: [String] { lock.withLock { received } }

    static func install(_ respond: @escaping (URLRequest) -> Response) {
        lock.withLock {
            handler = respond
            received.removeAll()
        }
    }

    static func configuration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Self.self]
        return configuration
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let respond = Self.lock.withLock {
            Self.received.append(request.httpMethod ?? "")
            return Self.handler
        }
        switch respond(request) {
        case .redirect:
            let target = URL(string: "https://example.invalid/other")!
            let response = HTTPURLResponse(url: request.url!, statusCode: 302, httpVersion: nil,
                                           headerFields: ["Location": target.absoluteString])!
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: target), redirectResponse: response)
            // Deliver the original response when the delegate declines the redirect.
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
        case let .reply(status, data):
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        case let .failure(code):
            client?.urlProtocol(self, didFailWithError: URLError(code))
        case .pending:
            break
        }
    }

    override func stopLoading() {}
}

extension LocalServiceChecks {
    // No real processes, credentials, sockets or waiting for the 90-second startup deadline.
    @MainActor private final class Services {
        var installed = true
        var response = LocalSpeech.Health.refused
        var probes: [Int] = []
        var starts: [Int] = []
        var exits: [@MainActor () -> Void] = []
        var time = 0.0
        var onWait: (() -> Void)?
        var paired = true
        var launchFails = false
        var commands: [LocalServiceManager.Command] = []

        func manager() -> LocalServiceManager {
            LocalServiceManager(
                probe: { _, port in self.probes.append(port); return self.response },
                installed: { _ in self.installed },
                launch: { _, port, exit in
                    if self.launchFails { throw LocalSpeechError.startFailed }
                    self.starts.append(port)
                    self.exits.append(exit)
                    return Process()
                },
                paired: { _ in self.paired },
                control: { _, command in self.commands.append(command) },
                now: { self.time },
                sleep: { delay in self.time += delay; self.onWait?() }
            )
        }
    }

    private static func checkPartialFiles() async throws {
        let fm = FileManager.default
        let cache = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: cache) }
        let blobs = cache.appendingPathComponent("models--owner--model/blobs")
        let locks = cache.appendingPathComponent(".locks/models--owner--model")
        try fm.createDirectory(at: blobs, withIntermediateDirectories: true)
        try fm.createDirectory(at: locks, withIntermediateDirectories: true)
        func count() -> Int64 { LocalModelLibrary.idlePartialBytes(in: cache, repository: "owner/model") }
        let hash = String(repeating: "a", count: 64)
        let partial = blobs.appendingPathComponent(hash + ".1234abcd.incomplete")
        let lock = locks.appendingPathComponent(hash + ".lock")
        let data = Data(repeating: 1, count: 12)
        try data.write(to: partial)
        try data.write(to: blobs.appendingPathComponent("unrelated.incomplete"))
        try fm.createSymbolicLink(at: blobs.appendingPathComponent(hash + ".incomplete"), withDestinationURL: partial)
        try LocalChecks.expect(count() == 0, "Counted a partial without a known lock")
        try Data().write(to: lock)
        let writer = open(lock.path, O_RDWR | O_EXLOCK | O_NONBLOCK)
        guard writer >= 0 else { throw ReadError("Test lock unavailable") }
        let busy = count()
        close(writer)
        try LocalChecks.expect(busy == 0 && count() == 12, "Active, linked or unknown fragment counted")
        let unchanged = try Data(contentsOf: partial)
        try LocalChecks.expect(unchanged == data && LocalModelLibrary.idlePartialBytes(in: cache, repository: "../other") == 0,
                               "Inspected unrelated files or modified a partial")
        let folder = "models--" + LocalSpeechModel.qwenID.replacingOccurrences(of: "/", with: "--")
        for parent in [cache, cache.appendingPathComponent(".locks")] {
            try fm.moveItem(at: parent.appendingPathComponent("models--owner--model"), to: parent.appendingPathComponent(folder))
        }
        let id = LocalSpeechModel.voiceboxQwen.id
        voiceboxFixture { path in
            switch path {
            case "/readtext/shared-qwen": return .reply(200, Data(#"{"missing_bytes":42,"repaired":false}"#.utf8))
            case "/models/cache-dir": return .reply(200, try! JSONEncoder().encode(["path": cache.path]))
            case "/system/readiness":
                return .reply(200, Data(#"{"capabilities":[{"id":"speech","model_name":"\#(id)","state":"not_downloaded"}]}"#.utf8))
            case "/models/download": return .reply(200, Data())
            case "/models/progress/" + id:
                let events = [
                    #"data: {"model_name":"other","status":"downloading","current":1,"total":5}"#,
                    #"data: {"model_name":"\#(id)","status":"downloading","filename":"Qwen","current":7,"total":42,"cancellable":true}"#,
                    #"data: {"model_name":"\#(id)","status":"downloading","filename":"Qwen","current":12,"total":42,"cancellable":true}"#,
                    #"data: {"model_name":"\#(id)","status":"cancelled","current":12,"total":42}"#
                ]
                return .reply(200, Data((events.joined(separator: "\n\n") + "\n\n").utf8))
            default: return .reply(404, Data())
            }
        }
        let library = LocalModelLibrary(root: cache, provider: .voicebox, configuration: ServiceFixture.configuration())
        library.inspect(id)
        try await wait { library.operation == nil }
        var updates: [LocalModelLibrary.DownloadProgress] = []
        let observer = library.$downloadProgress.compactMap { $0 }.sink { updates.append($0) }
        defer { observer.cancel() }
        library.downloadInspectedModel(peer: LocalModelLibrary(root: cache))
        try await wait { library.operation == nil }
        try LocalChecks.expect(updates.map(\.receivedBytes) == [7, 12] &&
                               updates.allSatisfy { $0.totalBytes == 42 && $0.cancellable == true && $0.stage == .transferring }
                               && library.downloadProgress == nil, "Voicebox progress or cancellation state was lost")
        print("PASS Voicebox publishes Qwen byte progress, ignores unrelated events and clears on cancellation")
        let message = library.cancellationNotice.map { String(localized: $0) } ?? ""
        try LocalChecks.expect(library.failure == nil && message.contains("12") && library.inspection?.bytes == 42,
                               "Cancelled transfer lost its idle partial size or retry estimate")
        print("PASS read-only cancelled transfer estimate excludes active and unidentified fragments")
    }

    private static func checkProvisioning() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let dir = LocalRuntime.directory(.mlxAudio, root: root)
        try LocalModelLibrary.checkDownloadSpace(1, at: dir)
        try LocalChecks.expect(!FileManager.default.fileExists(atPath: dir.path), "Space check created the runtime")
        try LocalChecks.expect(!LocalRuntime.hasComponents(.mlxAudio, root: root), "Empty install offered repair")
        let runtime = Reader.InstallProgress("runtime 12000000 24000000", provider: .mlxAudio)
        let library = Reader.InstallProgress("component 400 0", provider: .voicebox)
        let backend = Reader.InstallProgress("backend 2 8", provider: .voicebox)
        try LocalChecks.expect(runtime?.stage == 1 && runtime?.stages == 3 && runtime?.fraction == 0.5 &&
                              library?.stage == 2 && library?.received == 400 && library?.fraction == nil &&
                              backend?.stage == 3 && backend?.fraction == 0.25 &&
                              Reader.InstallProgress("checking", provider: .voicebox)?.stage == 4 &&
                              Reader.InstallProgress("checking", provider: .mlxAudio)?.stage == 3 &&
                              Reader.InstallProgress("installed 21", provider: .mlxAudio)?.installed == 21,
                              "Progress must reflect the provider, actual bytes and installed packages")
        for bad in ["runtime -1", "runtime invalid", "backend", "component 10 9", "component 1 2 extra",
                    "installed 0", "runtime 99999999999999999999999", "unknown 0"] {
            try LocalChecks.expect(Reader.InstallProgress(bad, provider: .mlxAudio) == nil, "Accepted invalid progress")
        }
        print("PASS provider-specific installation stages, real counts, unknown lengths and invalid progress")
        let reasons = (10...16).map { String(localized: Reader.installationFailure(Int32($0))) }
        try LocalChecks.expect(Set(reasons).count == 7, "Lost a specific installation failure")
        let bin = dir.appendingPathComponent("venv/bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let alias = root.appendingPathComponent("audio")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: bin)
        try LocalChecks.expect(Reader.containsAudioFolder(alias, in: dir) && Reader.containsAudioFolder(dir, in: dir)
            && !Reader.containsAudioFolder(dir.appendingPathExtension("other"), in: dir),
            "Runtime protection missed an export alias or blocked a sibling folder")
        try FileManager.default.createSymbolicLink(at: bin.appendingPathComponent("python"),
                                                   withDestinationURL: URL(fileURLWithPath: "/usr/bin/true"))
        let stamp = dir.appendingPathComponent("provisioned")
        try LocalChecks.expect(!LocalRuntime.isInstalled(.mlxAudio, root: root) && LocalRuntime.hasComponents(.mlxAudio, root: root),
                               "Incomplete runtime must be repairable")
        try "other".write(to: stamp, atomically: true, encoding: .utf8)
        try LocalChecks.expect(!LocalRuntime.isInstalled(.mlxAudio, root: root), "Old version was accepted")
        try LocalRuntime.version.write(to: stamp, atomically: true, encoding: .utf8)
        try LocalChecks.expect(LocalRuntime.isInstalled(.mlxAudio, root: root), "Fresh service cannot start before pairing")
        try LocalChecks.expect(!LocalRuntime.isInstalled(.voicebox, root: root), "Installing MLX affected Voicebox")
        print("PASS fresh installs, incomplete environments and independent providers")
    }

    private static func checkSelectionAccess() async throws {
        var granted = false
        var checks = 0, prompts = 0, links = 0
        let reader = Reader(readKey: { nil }, selectionAuthorized: {
            checks += 1
            return granted
        })
        reader.promptForSelectionAccess = { prompts += 1 }
        reader.openAccessibilitySettings = { links += 1; return false }
        reader.refreshSelectionPermission()
        try LocalChecks.expect(!reader.hasSelectionPermission && prompts == 0 && links == 0,
                               "A passive trust check opened a dialog")
        reader.requestSelectionPermission()
        try LocalChecks.expect(prompts == 1 && links == 0 && !reader.hasSelectionPermission,
                               "First click must ask macOS for this process before offering the Settings link")
        let beforeGrant = checks
        granted = true
        try await wait { checks > beforeGrant }
        try LocalChecks.expect(reader.hasSelectionPermission, "Delayed grant missed the first permission poll")
        let afterGrant = checks
        try await Task.sleep(for: .milliseconds(600))
        try LocalChecks.expect(checks == afterGrant, "Polling continued after approval")
        reader.requestSelectionPermission()
        try LocalChecks.expect(prompts == 1 && links == 0, "Already trusted app prompted again")
        granted = false
        reader.refreshSelectionPermission()
        try LocalChecks.expect(!reader.hasSelectionPermission, "Revoked grant stayed enabled")
        reader.requestSelectionPermission()
        reader.recheckSelectionPermission()
        guard !reader.hasSelectionPermission, prompts == 2, links == 0, let hint = reader.permissionError else {
            throw ReadError("Failed recheck prompted, unlocked reading or lost permission help")
        }
        let resources = URL(fileURLWithPath: "Resources", isDirectory: true)
        let help = LocalizedStringResource(hint.defaultValue, bundle: .atURL(resources))
        try LocalChecks.expect(AppLanguage.allCases.allSatisfy { $0.text(help).contains(Bundle.main.bundlePath) } &&
                               AppLanguage.simplifiedChinese.text(help).contains("辅助功能") &&
                               AppLanguage.japanese.text(help).contains("アクセシビリティ"),
                               "Permission help lost the running copy’s path or permission name")
        reader.requestSelectionPermission()
        guard prompts == 2, links == 1, let error = reader.permissionError else {
            throw ReadError("Dismissed prompt lost the Settings fallback")
        }
        let fallback = LocalizedStringResource(error.defaultValue, bundle: .atURL(resources))
        try LocalChecks.expect(AppLanguage.allCases.allSatisfy { $0.text(fallback).contains(Reader.appDisplayName) } &&
                               AppLanguage.english.text(fallback).contains("Device Control and Data Access") &&
                               AppLanguage.simplifiedChinese.text(fallback).contains("设备控制和数据访问") &&
                               AppLanguage.japanese.text(fallback).contains("デバイスの制御とデータへのアクセス"),
                               "Permission fallback does not identify the app and macOS settings pane")
        var closed = 0
        reader.onOpeningPermission = { closed += 1 }
        reader.openAccessibilitySettings = { links += 1; return true }
        reader.requestSelectionPermission()
        try LocalChecks.expect(closed == 1 && links == 2 && reader.permissionError == nil &&
                               !reader.hasSelectionPermission, "Opening Settings does not prove trust")
        granted = true
        reader.recheckSelectionPermission()
        try LocalChecks.expect(reader.hasSelectionPermission && reader.permissionError == nil,
                               "Returning after a grant left stale permission feedback")
        granted = false
        reader.requestSelectionPermission()
        let beforeExit = checks
        reader.tearDown()
        try await Task.sleep(for: .milliseconds(600))
        try LocalChecks.expect(checks == beforeExit, "Permission checks continued after teardown")
        print("PASS native request, delayed grant, polling stop, revocation and Settings fallback")
    }

    static func run() async throws {
        let qwen = LocalSpeechModel.qwenID
        let pin = "6415d95f88be018ff9e46813119dc3bc12261328"
        let linked = ModelSource(qwen, revision: pin)
        try LocalChecks.expect(linked?.reviewed == true && linked?.url.absoluteString.contains(pin) == true &&
                               ModelSource(qwen, revision: String(repeating: "a", count: 40))?.reviewed == false &&
                               ModelSource("someone/another", revision: nil)?.reviewed == false &&
                               ModelSource("https://example.org/bad/id", revision: nil) == nil &&
                               ModelSource("../bad", revision: nil) == nil &&
                               ModelSource(nil, revision: nil) == nil, "Model source or revision overclaimed")
        try LocalChecks.expect(LocalModelLibrary.suggestedIDs.allSatisfy { ModelSource.revisions[$0] != nil },
                               "Undocumented default recommendation")
        print("PASS model source links, exact reviewed revisions and unreviewed repositories")
        try await checkSelectionAccess()
        try checkProvisioning()
        try await checkPartialFiles()
        try await checkOptionalVerification()
        try await checkRecoveryFeedback()
        try await checkWarmSelection()
        try await checkSilentPreparation()
        let modelRoot = FileManager.default.temporaryDirectory.appendingPathComponent("Isolated Model Test")
        let modelEnv = LocalModelLibrary.helperEnvironment(root: modelRoot)
        let allowed = Set(["HOME", "LANG", "PATH", "TMPDIR", "HF_HOME", "HF_ENDPOINT",
                           "HF_HUB_OFFLINE", "HF_HUB_DISABLE_IMPLICIT_TOKEN", "HF_HUB_DISABLE_TELEMETRY",
                           "HF_HUB_DISABLE_PROGRESS_BARS", "HF_HUB_DISABLE_XET", "HF_HUB_DOWNLOAD_TIMEOUT"])
        try LocalChecks.expect(Set(modelEnv.keys) == allowed &&
            modelEnv["HF_HOME"] == modelRoot.appendingPathComponent("hugging-face").path &&
            modelEnv["HF_HUB_DISABLE_IMPLICIT_TOKEN"] == "1" &&
            modelEnv["HF_HUB_DISABLE_TELEMETRY"] == "1" &&
            modelEnv["HF_ENDPOINT"] == "https://huggingface.co", "Unexpected model subprocess environment")
        print("PASS model helper uses only explicit runtime and model settings")
        let mlx = 48101, vb = 48102
        let update = Services()
        let updating = update.manager()
        update.response = .connected
        updating.activate(.mlxAudio, port: mlx, automatic: true)
        try await updating.ensure(.mlxAudio, port: mlx)
        try LocalChecks.expect(!updating.canUpdate && update.commands.isEmpty, "External service offered an update")
        update.response = .refused
        update.onWait = { update.response = .connected }
        updating.retry()
        try await updating.ensure(.mlxAudio, port: mlx)
        updating.setBusy([.mlxAudio])
        try LocalChecks.expect(!updating.canUpdate, "Offered update during download")
        updating.setBusy([])
        try LocalChecks.expect(updating.canUpdate, "Idle owned service could not update")
        do {
            try await updating.stopForUpdate()
            throw ReadError("A shared service ignored quit but the update proceeded")
        } catch is LocalSpeechError {}
        updating.finishUpdate()
        try await updating.ensure(.mlxAudio, port: mlx)
        try LocalChecks.expect(update.commands == [.quit, .keep], "Shared service forcibly stopped")
        update.onWait = { update.response = .refused; update.exits[0]() }
        try await updating.stopForUpdate()
        updating.activate(.mlxAudio, port: mlx, automatic: true, force: true)
        await Task.yield()
        try LocalChecks.expect(update.starts == [mlx] && !updating.canUpdate, "Restarted in the middle of an update")
        update.onWait = { update.response = .connected }
        updating.finishUpdate()
        try await updating.ensure(.mlxAudio, port: mlx)
        try LocalChecks.expect(update.starts == [mlx, mlx] && updating.canUpdate, "No reconnect after update")
        update.onWait = nil
        print("PASS runtime update waits for an owned exit and respects busy, shared and external services")
        func failed(_ manager: LocalServiceManager, retry: Bool = false) async throws {
            do { try await manager.ensure(.mlxAudio, port: mlx, retry: retry) }
            catch is LocalSpeechError { return }
            throw ReadError("An unavailable service was reported ready")
        }

        let local = Services()
        let fresh = Services()
        fresh.installed = false
        let setup = fresh.manager()
        setup.activate(.mlxAudio, port: mlx, automatic: true)
        try await failed(setup)
        fresh.installed = true
        fresh.paired = false
        fresh.response = .unreachable
        fresh.onWait = {
            if fresh.starts.isEmpty { fresh.response = .refused }
            else if fresh.response == .refused { fresh.response = .unexpectedResponse }
            else { fresh.paired = true; fresh.response = .connected }
        }
        setup.retry(afterInstallation: true)
        try await setup.ensure(.mlxAudio, port: mlx)
        try LocalChecks.expect(fresh.starts == [mlx] && fresh.probes.count == 4, "First startup probed before pairing or started twice")
        fresh.onWait = nil
        for status in [LocalSpeech.Health.unreachable, .unexpectedResponse] {
            fresh.response = status
            let before = fresh.probes.count
            setup.retry(afterInstallation: true)
            try await failed(setup)
            try LocalChecks.expect(fresh.probes.count - before == (status == .unreachable ? 3 : 1) &&
                                   fresh.starts == [mlx], "Unbounded retry or conflict ignored")
        }
        fresh.response = .unreachable
        fresh.onWait = { setup.deactivate() }
        setup.retry(afterInstallation: true)
        do { try await setup.ensure(.mlxAudio, port: mlx); throw ReadError("Retry survived deactivation") }
        catch is CancellationError {}
        fresh.onWait = nil
        print("PASS post-install startup waits for pairing, bounds retries and rejects conflicts")
        let manager = local.manager()
        try LocalChecks.expect(local.probes.isEmpty && local.starts.isEmpty, "Unselected provider was contacted")
        local.onWait = { local.response = .connected }
        for _ in 0..<3 { manager.activate(.mlxAudio, port: mlx, automatic: true) }
        try await manager.ensure(.mlxAudio, port: mlx)
        try await manager.ensure(.mlxAudio, port: mlx)
        try LocalChecks.expect(manager.state == .ready && local.starts == [mlx] && local.probes == [mlx, mlx],
                               "Cold starts must coalesce and cached readiness must not add a probe")
        manager.activate(.mlxAudio, port: mlx, automatic: true, force: true)
        try await manager.ensure(.mlxAudio, port: mlx)
        try LocalChecks.expect(local.starts == [mlx] && local.probes.count == 3, "Wake must recheck and reuse")
        local.response = .refused
        // The passive Settings probe may finish just before Process reports its exit.
        manager.observe(.unreachable, provider: .mlxAudio, port: mlx)
        local.exits[0]()
        try LocalChecks.expect(manager.state == .checking, "A settings refresh suppressed owned-process recovery")
        try await manager.ensure(.mlxAudio, port: mlx)
        local.response = .refused
        local.exits[1]()
        try await failed(manager)
        manager.activate(.mlxAudio, port: mlx, automatic: true, force: true)
        try await failed(manager)
        try LocalChecks.expect(local.starts.count == 2, "Repeated crashes created a recovery loop")
        manager.retry()
        try await manager.ensure(.mlxAudio, port: mlx)
        try LocalChecks.expect(local.starts.count == 3, "Explicit retry did not re-arm startup")
        local.onWait = nil
        manager.deactivate()
        local.exits[2]()
        try LocalChecks.expect(manager.state == .idle && local.starts.count == 3, "Deactivation reactivated a child")

        for (response, installed, automatic) in [(LocalSpeech.Health.unexpectedResponse, true, true),
                                                 (.unreachable, true, true), (.refused, false, true),
                                                 (.refused, true, false)] {
            let bad = Services()
            bad.installed = installed
            bad.response = response
            let manager = bad.manager()
            manager.activate(.mlxAudio, port: mlx, automatic: automatic)
            try await failed(manager)
            try await failed(manager, retry: true)
            try LocalChecks.expect(bad.starts.isEmpty, "Conflict, timeout, missing V2 or manual mode triggered launch")
            bad.response = .connected
            try await manager.ensure(.mlxAudio, port: mlx)
            try LocalChecks.expect(manager.state == .ready && bad.starts.isEmpty, "Existing service was not reused")
        }

        let broken = Services()
        let repairable = broken.manager()
        broken.onWait = { broken.exits[0]() }
        repairable.activate(.mlxAudio, port: mlx, automatic: true)
        try await failed(repairable)
        try LocalChecks.expect(repairable.canRepair, "Failed startup did not offer repair")
        broken.response = .unexpectedResponse
        repairable.retry()
        try await failed(repairable)
        try LocalChecks.expect(!repairable.canRepair, "Port conflict suggested replacing the runtime")

        let slow = Services()
        let timed = slow.manager()
        timed.activate(.mlxAudio, port: mlx, automatic: true)
        try await failed(timed)
        try LocalChecks.expect(slow.starts == [mlx] && slow.time <= 90 && slow.time >= 85 &&
                               slow.probes.count < 110, "Startup did not back off and stop by deadline")
        slow.response = .connected
        try await timed.ensure(.mlxAudio, port: mlx)
        try LocalChecks.expect(slow.starts == [mlx], "Replaced a still-starting process")
        slow.response = .refused
        timed.activate(.mlxAudio, port: mlx, automatic: false)
        slow.exits[0]()
        try await failed(timed)
        try LocalChecks.expect(slow.starts == [mlx], "Automatic recovery was not disabled")

        let switched = Services()
        let selection = switched.manager()
        switched.onWait = {
            switched.onWait = nil
            switched.response = .connected
            selection.activate(.voicebox, port: vb, automatic: true)
        }
        selection.activate(.mlxAudio, port: mlx, automatic: true)
        do {
            try await selection.ensure(.mlxAudio, port: mlx)
            throw ReadError("A stale startup completed after switching providers")
        } catch is CancellationError {}
        try await selection.ensure(.voicebox, port: vb)
        switched.exits[0]()
        try LocalChecks.expect(selection.state == .ready && switched.starts == [mlx] && switched.probes == [mlx, vb],
                               "Stale callbacks started or updated the new target")

        let racing = Services()
        let winner = racing.manager()
        racing.onWait = { racing.exits[0](); racing.response = .connected }
        winner.activate(.mlxAudio, port: mlx, automatic: true)
        try await winner.ensure(.mlxAudio, port: mlx)
        racing.onWait = nil
        try LocalChecks.expect(winner.state == .ready && racing.starts.count == 1, "Failed to verify a competing winner")
        let failedStart = Services()
        failedStart.launchFails = true
        let unavailable = failedStart.manager()
        unavailable.activate(.mlxAudio, port: mlx, automatic: true)
        try await failed(unavailable)
        try LocalChecks.expect(failedStart.probes == [mlx] && failedStart.time == 0, "Launch error was silently retried")
        failedStart.launchFails = false
        unavailable.activate(.mlxAudio, port: mlx, automatic: true, force: true)
        try await failed(unavailable)
        try LocalChecks.expect(failedStart.starts.isEmpty, "Wake bypassed the explicit retry requirement")

        let portChange = Services()
        let changing = portChange.manager()
        changing.activate(.voicebox, port: vb, automatic: true)
        changing.activate(.voicebox, port: vb + 1, automatic: true)
        portChange.onWait = { portChange.response = .connected }
        try await changing.ensure(.voicebox, port: vb + 1)
        portChange.onWait = nil
        changing.observe(.unexpectedResponse, provider: .voicebox, port: vb)
        try LocalChecks.expect(changing.state == .ready && portChange.starts == [vb + 1],
                               "A cancelled port selection started or clobbered the new service")

        try await checkServiceDemand(port: mlx)
        try await checkShutdown(mlx, vb)
        print("PASS selected service reuse, bounded startup, manual mode, conflicts, switching and recovery")
    }

    private static func checkShutdown(_ mlx: Int, _ vb: Int) async throws {
        let local = Services()
        let manager = local.manager()
        local.onWait = { local.response = .connected }
        manager.activate(.mlxAudio, port: mlx, automatic: true)
        try await manager.ensure(.mlxAudio, port: mlx)
        local.response = .unreachable
        manager.activate(.voicebox, port: vb, automatic: true)
        do { try await manager.ensure(.voicebox, port: vb) } catch is LocalSpeechError {}
        try LocalChecks.expect(local.commands.isEmpty, "A failed switch released the last working service")
        local.response = .connected
        try await manager.ensure(.voicebox, port: vb)
        try LocalChecks.expect(local.commands == [.idle], "Switch did not retire the old child after readiness")
        manager.activate(.mlxAudio, port: mlx, automatic: true)
        try await manager.ensure(.mlxAudio, port: mlx)
        manager.deactivate()
        try LocalChecks.expect(local.commands == [.idle, .keep, .idle], "Returning to the child or choosing cloud lost the idle policy")
        manager.setBusy([.mlxAudio])
        manager.setBusy([])
        try LocalChecks.expect(local.commands.suffix(2) == [.keep, .idle], "Model work did not reset the idle clock")
        manager.activate(.voicebox, port: vb, automatic: false)
        try await manager.ensure(.voicebox, port: vb)
        try LocalChecks.expect(local.commands.last == .manual, "Manual mode left an idle service scheduled to exit")
        manager.activate(.mlxAudio, port: mlx, automatic: true)
        try await manager.ensure(.mlxAudio, port: mlx)
        manager.activate(.mlxAudio, port: mlx, automatic: false)
        try await manager.ensure(.mlxAudio, port: mlx)
        manager.shutdown()
        try LocalChecks.expect(local.commands.suffix(3) == [.manual, .keep, .manual] && !local.commands.contains(.quit),
                               "Manual handoff or resuming automatic management lost the service lifetime policy")

        let other = Services()
        let app = other.manager()
        other.onWait = { other.response = .connected }
        app.activate(.mlxAudio, port: mlx, automatic: true)
        try await app.ensure(.mlxAudio, port: mlx)
        app.activate(.voicebox, port: vb, automatic: true)
        try await app.ensure(.voicebox, port: vb)
        app.shutdown()
        other.exits[0]()
        await Task.yield()
        try LocalChecks.expect(other.starts == [mlx] && other.commands == [.idle, .quit] && app.state == .idle,
                               "Exit affected a reused process or restarted a managed child")
        print("PASS only child services retire on switch and quit, with manual and model work guards")
    }

    private static func checkServiceDemand(port: Int) async throws {
        let running = Services()
        let manager = running.manager()
        running.response = .connected
        manager.activate(.mlxAudio, port: port, automatic: true)
        try await manager.ensure(.mlxAudio, port: port)
        let speech = LocalSpeech(provider: .mlxAudio, port: port,
                                 configuration: ServiceFixture.configuration(), manager: manager)
        defer { speech.close() }
        ServiceFixture.install { request in
            if request.httpMethod == "POST" { return .failure(.networkConnectionLost) }
            return .reply(200, Data(#"{"message":"MLX Audio API server"}"#.utf8))
        }
        try await speech.start(voice: "Vivian")
        do {
            try await speech.speak("Unsent or interrupted.") { _ in }
            throw ReadError("A failed POST looked successful")
        } catch is LocalSpeechError {}
        try LocalChecks.expect(running.probes == [port] && ServiceFixture.methods == ["GET", "POST"],
                               "Hot reading added a redundant probe or replayed a failed POST")

        running.response = .refused
        manager.observe(.unreachable, provider: .mlxAudio, port: port)
        try LocalChecks.expect(running.starts.isEmpty && manager.connection == .unreachable,
                               "Passive checks started a service")
        running.onWait = { running.response = .connected }
        try await manager.ensure(.mlxAudio, port: port)
        running.onWait = nil
        try LocalChecks.expect(running.starts == [port] && ServiceFixture.methods == ["GET", "POST"],
                               "Demand recovery failed or unexpectedly repeated interrupted text")
        ServiceFixture.install { _ in .failure(.secureConnectionFailed) }
        do {
            try await speech.start(voice: "Vivian")
            throw ReadError("Untrusted service was accepted")
        } catch LocalSpeechError.unexpectedService {}
        try LocalChecks.expect(manager.connection == .unexpectedResponse && ServiceFixture.methods == ["GET"] &&
                               running.starts == [port], "An identity mismatch triggered recovery or leaked text")
        manager.observe(.connected, provider: .mlxAudio, port: port)
        try LocalChecks.expect(manager.state == .ready, "Manual service startup was not observed")
    }
}

extension LocalServiceChecks {
    static func checkProviderSwitch() async throws {
        let defaults = UserDefaults.standard
        let keys = ["speechSource", "localSpeechProvider", "voiceboxSpeechModel", "voiceboxSpeechVoice",
                    "autoManageLocalServices", "localSpeechPorts"]
        let saved = keys.map { ($0, defaults.object(forKey: $0)) }
        defer { for (key, value) in saved { defaults.set(value, forKey: key) } }
        defaults.set("openAI", forKey: "speechSource")
        defaults.set("mlxAudio", forKey: "localSpeechProvider")
        defaults.set("kokoro", forKey: "voiceboxSpeechModel")
        defaults.set("kokoro:test", forKey: "voiceboxSpeechVoice")
        defaults.removeObject(forKey: "autoManageLocalServices")
        ServiceFixture.install { request in
            switch request.url?.path {
            case "/models/status":
                return .reply(200, Data(#"{"models":[{"model_name":"kokoro","display_name":"Kokoro","engine":"kokoro","available":true,"downloaded":true,"downloading":false}]}"#.utf8))
            case "/v1/audio/voices":
                return .reply(200, Data(#"{"data":[{"id":"kokoro:test","name":"Test","engine":"kokoro","kind":"preset","source":"engine"}]}"#.utf8))
            default: return .reply(404, Data())
            }
        }
        var probes: [LocalSpeechProvider] = []
        var completedProbes = 0
        var requests: [String] = []
        var ready = false, finish = false
        let manager = LocalServiceManager(probe: { provider, _ in
            probes.append(provider)
            while !ready && !Task.isCancelled { try? await Task.sleep(for: .milliseconds(5)) }
            completedProbes += 1
            return .connected
        }, installed: { _ in false }, launch: { _, _, _ in throw LocalSpeechError.startFailed })
        let library = LocalModelLibrary(provider: .voicebox, port: 48108, configuration: ServiceFixture.configuration())
        let reader = Reader(makeSpeech: { _, _ in
            StubSpeech { text, _ in requests.append("Cloud: \(text)") }
        }, readKey: { "fixture" }, voiceboxModels: library, localServices: manager)
        defer { reader.tearDown() }
        // Keep the destination usable without prewarming a real cloud connection.
        reader.model = "fixture-cloud"
        reader.makeLocalSpeech = { _, _, _ in
            StubSpeech { text, audio in
                requests.append(text)
                try audio(Data(repeating: 0, count: 48_000))
                while !finish { try await Task.sleep(for: .milliseconds(5)) }
            }
        }
        reader.restoreSpeechSetup()
        try LocalChecks.expect(probes.isEmpty && reader.autoManageLocalServices, "Cloud launch started a service")
        reader.selectProvider(.local, local: .voicebox)
        reader.selectProvider(.local, local: .voicebox)
        func select(_ text: String) { reader.startLocalSample(.init(text: text, sourceName: "Test")) }
        select("Cancelled.")
        try await wait { reader.preparingReading && probes.count == 1 }
        reader.cancelPendingReading()
        try LocalChecks.expect(!reader.preparingReading && requests.isEmpty, "Cancel sent the pending selection")
        select("Old.")
        await Task.yield()
        select("Latest.")
        ready = true
        try await wait { !requests.isEmpty || reader.notice != nil }
        if let notice = reader.notice { throw ReadError("Request failed: \(reader.text(notice.message))") }
        try LocalChecks.expect(requests == ["Latest."] && probes == [.voicebox], "Switch or consecutive selections submitted stale text")
        reader.selectProvider(.openAI)
        try LocalChecks.expect(!reader.canSwitchProvider && reader.speechSource == .local, "Switched during generation")
        finish = true
        try await wait { reader.canReplay }
        guard let recording = reader.player.recording else { throw ReadError("Missing provider test audio") }
        reader.replayFromStart()
        reader.togglePause()
        // Offline playback has no advancing clock. A reset to zero must still fail this check.
        reader.seek(to: 0.25)
        reader.selectProvider(.openAI)
        try LocalChecks.expect(reader.paused && reader.player.elapsed == 0.25 && reader.player.recording === recording &&
                               reader.canSave && reader.speechSource == .openAI, "Switch lost paused audio or the export")
        reader.replayFromStart()
        ready = false
        reader.selectProvider(.local, local: .voicebox)
        try LocalChecks.expect(reader.player.recording === recording && reader.canReplay, "Switch stopped cached playback")
        select("Never forward this.")
        try await wait { probes.count == 2 }
        reader.selectProvider(.openAI)
        ready = true
        try await wait { completedProbes == 2 }
        try LocalChecks.expect(reader.speechSource == .openAI && reader.hasKey &&
                               !reader.preparingReading && requests == ["Latest."] && reader.canSave &&
                               reader.player.recording === recording, "Switching forwarded old text or replaced its recording")
        reader.stop(keepingCompleteAudio: true)
        defaults.set("kokoro:removed", forKey: "voiceboxSpeechVoice")
        let stale = Reader(readKey: { nil }, voiceboxModels: library, localServices: manager)
        defer { stale.tearDown() }
        stale.makeLocalSpeech = reader.makeLocalSpeech
        stale.selectProvider(.local, local: .voicebox)
        stale.startLocalSample(.init(text: "No fallback.", sourceName: "Test"))
        try await wait { !stale.preparingReading }
        try LocalChecks.expect(!stale.isLocalChoiceValid && stale.notice != nil && requests == ["Latest."],
                               "An unavailable voice silently fell back to a different one")
    }
}
