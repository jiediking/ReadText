import AVFoundation
import Foundation
import Security

// The installation, never the listening port, supplies the expected certificate.
enum LocalRuntime {
    // Never inherit credentials, tracing flags or unrelated service settings from the parent.
    static var childEnvironment: [String: String] {
        ["HOME": FileManager.default.homeDirectoryForCurrentUser.path,
         "LANG": "en_US.UTF-8", "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
         "TMPDIR": FileManager.default.temporaryDirectory.path]
    }

    static let version: String = {
        var file = Bundle.main.url(forResource: "runtime-version", withExtension: nil, subdirectory: "LocalSpeech")
        #if READTEXT_CHECKS
        file = URL(filePath: "Resources/LocalSpeech/runtime-version")
        #endif
        guard let file, let value = try? String(contentsOf: file, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
              let number = Int(value), (1...9999).contains(number) else { return "invalid" }
        return String(number)
    }()

    static var isolatedRoot: URL? {
        #if READTEXT_CHECKS || READTEXT_CANDIDATE
        if let path = ProcessInfo.processInfo.environment["READTEXT_LOCAL_ROOT"], path.hasPrefix("/") {
            return URL(filePath: path, directoryHint: .isDirectory)
        }
        #if READTEXT_CANDIDATE
        return Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("Local Speech")
        #endif
        #endif
        #if !READTEXT_CANDIDATE
        return nil
        #endif
    }

    static func directory(_ provider: LocalSpeechProvider, root: URL = LocalModelLibrary.supportRoot) -> URL {
        root.appendingPathComponent("\(provider.launcherArgument)/v\(version)", isDirectory: true)
    }

    enum Inventory { case current, outdated, unknown }

    static func inventory(_ provider: LocalSpeechProvider) async -> Inventory {
        let runtime = directory(provider)
        guard isInstalled(provider) else { return .unknown }
        // Both providers can retain matching package receipts on an older interpreter.
        guard let script = Bundle.main.url(forResource: "runtime-check", withExtension: "py",
                                          subdirectory: "LocalSpeech") else { return .unknown }
        return await Task.detached(priority: .utility) { () -> Inventory in
            let check = Process()
            check.currentDirectoryURL = runtime
            check.executableURL = runtime.appendingPathComponent("venv/bin/python")
            check.arguments = ["-I", "-B", script.path, provider.launcherArgument, "--status"]
            check.environment = childEnvironment
            check.standardInput = FileHandle.nullDevice
            check.standardError = FileHandle.nullDevice
            check.standardOutput = FileHandle.nullDevice
            do { try check.run() } catch { return .unknown }
            check.waitUntilExit()
            guard check.terminationReason == .exit else { return .unknown }
            switch check.terminationStatus {
            case 0: return .current
            case 3: return .outdated
            default: return .unknown
            }
        }.value
    }

    static func hasComponents(_ provider: LocalSpeechProvider, root: URL = LocalModelLibrary.supportRoot) -> Bool {
        let dir = directory(provider, root: root)
        return ["venv", "provisioned", ".repair-previous"].contains {
            FileManager.default.fileExists(atPath: dir.appendingPathComponent($0).path)
        }
    }

    static func isInstalled(_ provider: LocalSpeechProvider, root: URL = LocalModelLibrary.supportRoot) -> Bool {
        let runtime = directory(provider, root: root)
        // The launcher commits this only after installation. Pairing occurs on the first start.
        let stamp = runtime.appendingPathComponent("provisioned")
        return version != "invalid" &&
            FileManager.default.isExecutableFile(atPath: runtime.appendingPathComponent("venv/bin/python").path) &&
            (try? String(contentsOf: stamp, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)) == version
    }
}

final class LocalTrust: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    // Process-scoped attribution only. Pairing and certificate checks still authorize every request.
    static let clientID = UUID().uuidString
    private struct Pair: Decodable {
        let pin: Data
        let speech: String
        let manage: String
    }
    private let pin: Data?
    private init(_ pin: Data?) { self.pin = pin }

    static func session(_ provider: LocalSpeechProvider, management: Bool = false,
                        configuration: URLSessionConfiguration? = nil,
                        timeout: TimeInterval, total: TimeInterval) -> URLSession {
        let file = LocalRuntime.directory(provider).appendingPathComponent("identity/pair.json")
        var pair: Pair?
        if configuration == nil, let bytes = try? Data(contentsOf: file), bytes.count < 16_384 {
            pair = try? JSONDecoder().decode(Pair.self, from: bytes)
        }
        let settings = configuration ?? .ephemeral
        settings.timeoutIntervalForRequest = timeout
        settings.timeoutIntervalForResource = total
        settings.httpShouldSetCookies = false
        settings.urlCredentialStorage = nil
        settings.urlCache = nil
        settings.connectionProxyDictionary = [:]
        if let pair {
            let token = management ? pair.manage : pair.speech
            settings.httpAdditionalHeaders = ["Authorization": "Bearer \(token)", "X-Read-Text-Client": clientID]
        }
        return URLSession(configuration: settings, delegate: LocalTrust(pair?.pin), delegateQueue: nil)
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        guard space.host == "127.0.0.1", space.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = space.serverTrust, let pin,
              let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let leaf = chain.first, SecCertificateCopyData(leaf) as Data == pin else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }

    // AsyncBytes uses a per-task delegate. Validate the same leaf on every new connection.
    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        urlSession(session, didReceive: challenge, completionHandler: completionHandler)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? { nil }
}


enum SpeechSource: String, CaseIterable {
    case openAI, local

    var label: LocalizedStringResource { self == .openAI ? "OpenAI" : "Local" }
}

enum LocalSpeechProvider: String, CaseIterable {
    case mlxAudio, voicebox

    enum Connection: Equatable {
        case checking, unreachable, unexpectedResponse, connected
    }

    var label: String { self == .mlxAudio ? "MLX Audio" : "Voicebox" }
    var defaultPort: Int {
        #if READTEXT_CHECKS || READTEXT_CANDIDATE
        if LocalRuntime.isolatedRoot != nil { return self == .mlxAudio ? 28582 : 28583 }
        #endif
        return self == .mlxAudio ? 8000 : 17494
    }
    var launcherArgument: String { self == .mlxAudio ? "mlx" : "voicebox" }
    var healthPath: String { self == .mlxAudio ? "/" : "/health" }

    func recognizesHealthResponse(_ data: Data) -> Bool {
        struct Health: Decodable {
            let message: String?
            let status: String?
            let backend_type: String?
        }

        guard let health = try? JSONDecoder().decode(Health.self, from: data) else { return false }
        switch self {
        case .mlxAudio: return health.message?.contains("MLX Audio API server") == true
        case .voicebox: return health.status == "healthy" && health.backend_type != nil
        }
    }
}

struct LocalSpeechModel: Decodable, Equatable, Identifiable {
    static let qwenID = "mlx-community/Qwen3-TTS-12Hz-0.6B-CustomVoice-bf16"
    static let kokoroID = "mlx-community/Kokoro-82M-bf16"
    static let largeQwenID = "mlx-community/Qwen3-TTS-12Hz-1.7B-CustomVoice-bf16"
    static let mlxQwen = LocalSpeechModel(id: qwenID, kind: "qwen3_tts", bytes: 0, voices: LocalSpeechVoice.presetVoices)
    static let voiceboxQwen = LocalSpeechModel(id: "qwen-custom-voice-0.6B", kind: "qwen3_tts", bytes: 0, voices: LocalSpeechVoice.presetVoices)

    let id: String
    let kind: String
    let bytes: Int64
    let voices: [LocalSpeechVoice]
    let serviceName: String?

    init(id: String, kind: String, bytes: Int64, voices: [LocalSpeechVoice], serviceName: String? = nil) {
        self.id = id
        self.kind = kind
        self.bytes = bytes
        self.voices = voices
        self.serviceName = serviceName
    }

    var name: String { serviceName ?? Self.displayName(id) }
    var streamsWithMLXAudio: Bool { kind == "qwen3_tts" }

    var voiceLanguages: VoiceLanguageSummary {
        VoiceLanguageSummary(kind: kind, codes: voices.compactMap(\.language))
    }

    func voiceLabel(_ voice: LocalSpeechVoice, in interface: AppLanguage) -> String {
        let name = interface.text(voice.name)
        guard let language = voiceLanguage(for: voice)?.name(in: interface) else { return name }
        let qualifier = VoiceLanguageSummary.recommendsLanguage(for: kind)
            ? interface.text("Recommended for \(language)") : language
        return interface.text("\(name) (\(qualifier))")
    }

    func preparationText(for voice: LocalSpeechVoice) -> String {
        let sample = previewText(for: voice)
        let greeting = sample.prefix { !"，,。.!！".contains($0) }
        return greeting.isEmpty ? sample : String(greeting) + (sample.contains("。") ? "。" : ".")
    }

    func previewText(for voice: LocalSpeechVoice) -> String {
        voiceLanguage(for: voice)?.previewText ?? VoiceLanguage.englishPreview
    }

    private func voiceLanguage(for voice: LocalSpeechVoice) -> VoiceLanguage? {
        voice.language.flatMap { VoiceLanguage($0, modelKind: kind) }
    }

    static func displayName(_ id: String) -> String {
        switch id {
        case qwenID, voiceboxQwen.id: "Qwen3-TTS 0.6B"
        case kokoroID: "Kokoro 82M"
        case largeQwenID: "Qwen3-TTS 1.7B"
        default: id.split(separator: "/").last.map(String.init) ?? id
        }
    }
}

struct LocalSpeechVoice: Decodable, Hashable, Identifiable {
    static let vivian = LocalSpeechVoice(id: "Vivian", language: "chinese")
    static let ryan = LocalSpeechVoice(id: "Ryan", language: "english")
    static let presetVoices = [vivian, ryan]

    let id: String
    let language: String?
    let serviceName: String?

    init(id: String, language: String?, serviceName: String? = nil) {
        self.id = id
        self.language = language
        self.serviceName = serviceName
    }

    var name: LocalizedStringResource {
        let preset = id.split(separator: ":").last.map(String.init) ?? id
        return switch preset.lowercased() {
        case "zf_xiaobei": "Xiaobei"
        case "zm_yunxi": "Yunxi"
        case "af_heart": "Heart"
        case "ono_anna": "Ono Anna"
        case "uncle_fu": "Uncle Fu"
        case "": "Model Default Voice"
        default: "\(serviceName ?? (preset.contains("_") ? preset : preset.capitalized))"
        }
    }
}

struct VoiceLanguage: Hashable {
    static let englishPreview = "Hello, this is a short voice preview."
    private static let languageNames = [
        "chinese": "zh", "english": "en", "japanese": "ja", "korean": "ko",
        "german": "de", "french": "fr", "russian": "ru", "portuguese": "pt",
        "spanish": "es", "italian": "it", "hindi": "hi"
    ]
    private static let kokoroCodes = [
        "a": "en-US", "b": "en-GB", "z": "zh", "j": "ja", "e": "es",
        "f": "fr", "h": "hi", "i": "it", "p": "pt-BR"
    ]
    private static let languageCodes = Set(Locale.LanguageCode.isoLanguageCodes.map(\.identifier))
        .subtracting(["und", "mul", "mis", "zxx"])

    let identifier: String
    private let base: String

    init?(_ metadata: String, modelKind: String) {
        let value = metadata.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let kokoro = modelKind == "kokoro" ? Self.kokoroCodes[value] : nil
        let id = Locale.canonicalLanguageIdentifier(from: kokoro ?? Self.languageNames[value] ?? value)
        guard let base = Locale.Language(identifier: id).languageCode?.identifier,
              Self.languageCodes.contains(base),
              Locale(identifier: "en").localizedString(forIdentifier: id) != nil else { return nil }
        self.identifier = id
        self.base = base
    }

    func name(in interface: AppLanguage) -> String? {
        switch identifier {
        case "en-US": interface.text("American English")
        case "en-GB": interface.text("British English")
        case "pt-BR": interface.text("Brazilian Portuguese")
        default: Locale(identifier: interface.rawValue).localizedString(forIdentifier: identifier)
        }
    }

    var previewText: String? {
        switch base {
        case "en": Self.englishPreview
        case "zh": "你好，这是一段语音试听。"
        case "ja": "こんにちは。これは音声のサンプルです。"
        case "ko": "안녕하세요. 음성 미리 듣기입니다."
        case "es": "Hola, esta es una muestra de voz."
        case "fr": "Bonjour, voici un aperçu de cette voix."
        case "hi": "नमस्ते, यह आवाज़ का एक छोटा नमूना है।"
        case "it": "Ciao, questo è un breve esempio di questa voce."
        case "pt": "Olá, esta é uma amostra de voz."
        case "de": "Hallo, dies ist eine kurze Hörprobe."
        case "ru": "Здравствуйте, это короткий образец голоса."
        default: Locale(identifier: identifier).localizedString(forLanguageCode: base)
        }
    }
}

struct VoiceLanguageSummary: Decodable {
    let kind: String
    let codes: [String]

    static func recommendsLanguage(for kind: String) -> Bool {
        kind == "qwen3_tts" || kind == "qwen_custom_voice"
    }

    var languages: [VoiceLanguage] {
        var seen: Set<VoiceLanguage> = []
        return codes.compactMap { VoiceLanguage($0, modelKind: kind) }.filter { seen.insert($0).inserted }
    }

    func list(in interface: AppLanguage) -> String? {
        let names = languages.compactMap { $0.name(in: interface) }
        guard !names.isEmpty else { return nil }
        let formatter = ListFormatter()
        formatter.locale = Locale(identifier: interface.rawValue)
        return formatter.string(from: names)
    }
}

enum LocalInput {
    // Byte limits apply before decoding or constructing a full line.
    static func read<S: AsyncSequence>(_ bytes: S, limit: Int) async throws -> Data where S.Element == UInt8 {
        var result = Data()
        for try await byte in bytes {
            guard result.count < limit else { throw LocalSpeechError.invalidResponse }
            result.append(byte)
        }
        try Task.checkCancellation()
        return result
    }

    static func reply(_ request: URLRequest, from session: URLSession,
                      limit: Int = 4 * 1024 * 1024) async throws -> (Data, URLResponse) {
        let (bytes, response) = try await session.bytes(for: request, delegate: session.delegate as? LocalTrust)
        do {
            guard response.expectedContentLength <= limit else { throw LocalSpeechError.invalidResponse }
            return (try await read(bytes, limit: limit), response)
        } catch {
            bytes.task.cancel()
            throw error
        }
    }

    struct Line {
        let limit: Int
        private var data = Data()
        init(limit: Int) { self.limit = limit }

        mutating func append(_ byte: UInt8) throws -> String? {
            if byte == 10 {
                defer { data.removeAll(keepingCapacity: true) }
                return String(decoding: data, as: UTF8.self)
            }
            guard data.count < limit else { throw LocalSpeechError.invalidResponse }
            data.append(byte)
            return nil
        }
    }
}

enum LocalSpeechError: AppLocalizedError {
    case unavailable(String, Int)
    case unexpectedService(String, Int)
    case rejected(String, Int)
    case invalidResponse
    case invalidAudio
    case missingModel
    case serviceSetup, startFailed, startupTimeout, voiceboxNotReady

    var message: LocalizedStringResource {
        switch self {
        case let .unavailable(service, port):
            "Could not connect to \(service) on port \(String(port)). Start the local service and try again."
        case let .unexpectedService(service, port):
            "Port \(String(port)) did not respond as \(service). Check Advanced Settings."
        case let .rejected(service, status):
            "\(service) could not generate audio (HTTP \(status)). Check the local model and service."
        case .invalidResponse:
            "The local service response exceeded its size limit."
        case .invalidAudio:
            "The local service returned incomplete or incompatible audio. Try reading this passage again."
        case .missingModel:
            "Download and select a model in Reading Settings."
        case .serviceSetup:
            "Install the local service in Reading Settings."
        case .startFailed:
            "Could not start the local service. Check the port and try again."
        case .voiceboxNotReady:
            "Voicebox is not ready yet. Wait a moment and retry."
        case .startupTimeout:
            "The local service is taking longer than expected. Try again."
        }
    }
}

@MainActor
final class LocalSpeech: SpeechConnection {
    private struct SpeechBody: Encodable {
        let model: String
        let input: String
        let voice: String?
        let response_format = "wav"
        let stream: Bool
        let streaming_interval: Double?
        let lang_code: String?
    }

    static func probe(_ provider: LocalSpeechProvider, port: Int,
                      using session: URLSession? = nil) async -> LocalSpeechProvider.Connection {
        switch await health(provider, port: port, using: session, confirmRefusal: false) {
        case .connected: .connected
        case .unexpectedResponse: .unexpectedResponse
        case .refused, .unreachable: .unreachable
        }
    }

    enum Health { case connected, refused, unreachable, unexpectedResponse }

    static func health(_ provider: LocalSpeechProvider, port: Int, using session: URLSession? = nil,
                       confirmRefusal: Bool = true) async -> Health {
        guard (1...65_535).contains(port),
              let url = URL(string: "https://127.0.0.1:\(port)\(provider.healthPath)") else { return .unreachable }
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 3)
        do {
            let channel = session ?? LocalTrust.session(provider, timeout: 3, total: 3)
            defer { if session == nil { channel.finishTasksAndInvalidate() } }
            let (data, response) = try await LocalInput.reply(request, from: channel, limit: 64 * 1024)
            guard (response as? HTTPURLResponse)?.statusCode == 200, provider.recognizesHealthResponse(data)
            else { return .unexpectedResponse }
            return .connected
        } catch let error as URLError where [.secureConnectionFailed, .cancelled, .serverCertificateUntrusted,
                                              .userCancelledAuthentication, .serverCertificateHasBadDate].contains(error.code) {
            return .unexpectedResponse
        } catch let error as URLError where confirmRefusal && error.code == .cannotConnectToHost && !Task.isCancelled {
            // URLSession's cannotConnectToHost alone does not prove that nothing is listening.
            return await Self.refused(port: port) ? .refused : .unreachable
        } catch {
            return .unreachable
        }
    }

    nonisolated private static func refused(port: Int) async -> Bool {
        #if READTEXT_CHECKS
        return false
        #else
        // Only after a failed local health request. Never send data or block the main thread.
        let fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        guard fcntl(fd, F_SETFL, O_NONBLOCK) != -1 else { return false }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = UInt16(port).bigEndian
        address.sin_addr = in_addr(s_addr: INADDR_LOOPBACK.bigEndian)
        let status = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard status == -1 else { return false }
        guard errno == EINPROGRESS else { return errno == ECONNREFUSED }
        var descriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        guard poll(&descriptor, 1, 100) == 1 else { return false }
        var code: Int32 = 0
        var length = socklen_t(MemoryLayout.size(ofValue: code))
        return getsockopt(fd, SOL_SOCKET, SO_ERROR, &code, &length) == 0 && code == ECONNREFUSED
        #endif
    }

    let provider: LocalSpeechProvider
    let port: Int
    let model: LocalSpeechModel
    private var session: URLSession
    private let configuration: URLSessionConfiguration?
    private let manager: LocalServiceManager?
    private var voice: LocalSpeechVoice?

    init(provider: LocalSpeechProvider, port: Int, model: LocalSpeechModel? = nil,
         configuration: URLSessionConfiguration? = nil, manager: LocalServiceManager? = nil,
         preparing: Bool = false) {
        self.provider = provider
        self.port = port
        self.model = model ?? (provider == .mlxAudio ? .mlxQwen : .voiceboxQwen)
        self.configuration = configuration
        self.manager = manager
        session = LocalTrust.session(provider, configuration: configuration, timeout: 180, total: preparing ? 60 : 600)
    }

    static func prepare(_ client: any SpeechConnection, model: LocalSpeechModel, voice: LocalSpeechVoice) async throws {
        defer { client.close() }
        try Task.checkCancellation()
        try await client.start(voice: voice.id)
        try Task.checkCancellation()
        try await client.speak(model.preparationText(for: voice)) { _ in try Task.checkCancellation() }
    }

    func start(voice: String) async throws {
        self.voice = nil
        guard let selected = model.voices.first(where: { $0.id.caseInsensitiveCompare(voice) == .orderedSame }) else {
            throw ReadError("Select a local voice in Settings.")
        }
        let status = await Self.health(provider, port: port, using: session, confirmRefusal: manager != nil)
        try Task.checkCancellation()
        switch status {
        case .connected: break
        case .refused:
            guard let manager else { throw LocalSpeechError.unavailable(provider.label, port) }
            try await manager.recover(provider, port: port)
            try Task.checkCancellation()
            // A restarted service may have re-paired. Use the verified installation's current credentials.
            session.invalidateAndCancel()
            session = LocalTrust.session(provider, configuration: configuration, timeout: 180, total: 600)
        case .unexpectedResponse, .unreachable:
            let failure = status == .unexpectedResponse ? LocalSpeechError.unexpectedService(provider.label, port)
                                                        : LocalSpeechError.unavailable(provider.label, port)
            manager?.observe(status == .unexpectedResponse ? .unexpectedResponse : .unreachable,
                             provider: provider, port: port)
            throw failure
        }
        self.voice = selected
    }

    func speak(_ text: String, onAudio: (Data) throws -> Void) async throws {
        try Task.checkCancellation()
        guard let voice, (1...65_535).contains(port),
              let url = URL(string: "https://127.0.0.1:\(port)/v1/audio/speech") else {
            throw LocalSpeechError.unavailable(provider.label, port)
        }
        let streaming = provider == .mlxAudio && model.streamsWithMLXAudio
        let voiceID = provider == .voicebox && !voice.id.contains(":") ? "qwen_custom_voice:\(voice.id)" : voice.id
        let body = SpeechBody(model: model.id, input: text,
                              voice: voiceID.isEmpty ? nil : voiceID,
                              stream: streaming, streaming_interval: streaming ? 0.5 : nil,
                              lang_code: provider == .mlxAudio ? voice.language : nil)
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("audio/wav", forHTTPHeaderField: "Accept")
        request.setValue("1", forHTTPHeaderField: "X-Read-Text-Stream")
        request.httpBody = try JSONEncoder().encode(body)
        do {
            let (bytes, response) = try await session.bytes(for: request, delegate: session.delegate as? LocalTrust)
            defer { bytes.task.cancel() }
            guard let http = response as? HTTPURLResponse else {
                throw LocalSpeechError.unavailable(provider.label, port)
            }
            guard http.statusCode == 200 else {
                if http.statusCode == 503, provider == .voicebox, model.id == LocalSpeechModel.voiceboxQwen.id,
                   let data = try? await LocalInput.read(bytes, limit: 8192),
                   let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   ((body["error"] as? [String: Any]) ?? body)["code"] as? String == "readtext_model_not_ready" {
                    // Never resubmit a synthesis POST, even if warm-up raced the preflight.
                    throw LocalSpeechError.voiceboxNotReady
                }
                throw LocalSpeechError.rejected(provider.label, http.statusCode)
            }
            try await Self.consume(bytes, onAudio: onAudio)
        } catch is URLError {
            try Task.checkCancellation()
            throw LocalSpeechError.unavailable(provider.label, port)
        }
    }

    // Iterate bytes off the UI thread and hand back only complete PCM packets.
    nonisolated private static func consume(_ bytes: URLSession.AsyncBytes,
                                            onAudio: @MainActor (Data) throws -> Void) async throws {
        var frame = Data()
        var frameSize = 0
        var receivedAudio = false
        // EOF can also follow a dropped connection exactly between two WAVs.
        // The service emits this 12-byte marker only at a frame boundary.
        let end = Data("RT-SPEECH-OK".utf8)
        var finished = false
        var remaining = LocalWave.segmentLimit
        var transportBudget = 2 * LocalWave.segmentLimit
        for try await byte in bytes {
            guard !finished else { throw LocalSpeechError.invalidAudio }
            frame.append(byte)
            if frame.count == 12 {
                if frame == end {
                    finished = true
                    frame.removeAll()
                    continue
                }
                frameSize = try LocalWave.frameSize(frame)
                guard frameSize <= transportBudget else { throw LocalSpeechError.invalidAudio }
                transportBudget -= frameSize
                frame.reserveCapacity(frameSize)
            }
            if frame.count == frameSize {
                try Task.checkCancellation()
                let pcm = try LocalWave.pcm(frame, remaining: remaining)
                guard pcm.count <= remaining else { throw LocalSpeechError.invalidAudio }
                remaining -= pcm.count
                try await onAudio(pcm)
                receivedAudio = true
                frame.removeAll(keepingCapacity: true)
                frameSize = 0
            }
        }
        guard receivedAudio, finished, frame.isEmpty else { throw LocalSpeechError.invalidAudio }
    }

    func close() { session.invalidateAndCancel() }

    func unloadModel(repository: String) async throws {
        guard var url = URLComponents(string: "https://127.0.0.1:\(port)/v1/models") else {
            throw LocalSpeechError.unavailable(provider.label, port)
        }
        url.queryItems = [URLQueryItem(name: "model_name", value: repository)]
        guard let endpoint = url.url else { throw LocalSpeechError.unavailable(provider.label, port) }
        var request = URLRequest(url: endpoint, timeoutInterval: 8)
        request.httpMethod = "DELETE"
        do {
            let manager = LocalTrust.session(provider, management: true, configuration: configuration, timeout: 8, total: 8)
            defer { manager.invalidateAndCancel() }
            let (_, response) = try await LocalInput.reply(request, from: manager, limit: 64 * 1024)
            guard let http = response as? HTTPURLResponse else {
                throw LocalSpeechError.unavailable(provider.label, port)
            }
            if http.statusCode == 409 {
                throw ReadError("The local service is busy or shared. Wait for reading or downloads to finish, then restart the service if needed.")
            }
            guard http.statusCode == 204 || http.statusCode == 404 else {
                throw ReadError("The local service could not unload this model (HTTP \(http.statusCode)).")
            }
        } catch let error as URLError where error.code == .cannotConnectToHost {
            // There is no running server holding this model.
        }
    }
}

enum LocalWave {
    // 24 kHz mono Int16. 32 MB permits over 11 minutes per segment, reset for each request.
    static let segmentLimit = 32_000_000
    static func frameSize(_ header: Data) throws -> Int {
        guard header.count >= 12, header.prefix(4) == Data("RIFF".utf8),
              header[8..<12] == Data("WAVE".utf8) else { throw LocalSpeechError.invalidAudio }
        let size = number(header, 4, 4) + 8
        guard (44...32_000_000).contains(size) else { throw LocalSpeechError.invalidAudio }
        return size
    }

    static func pcm(_ frame: Data, remaining: Int = segmentLimit) throws -> Data {
        guard try frameSize(frame) == frame.count else { throw LocalSpeechError.invalidAudio }
        var position = 12
        var format: (rate: Int, channels: Int)?
        while position + 8 <= frame.count {
            let tag = frame[position..<position + 4]
            let size = number(frame, position + 4, 4)
            let start = position + 8
            let end = start + size
            guard end <= frame.count else { throw LocalSpeechError.invalidAudio }
            if tag == Data("fmt ".utf8) {
                guard size >= 16, number(frame, start, 2) == 1,
                      number(frame, start + 14, 2) == 16 else { throw LocalSpeechError.invalidAudio }
                let rate = number(frame, start + 4, 4)
                let channels = number(frame, start + 2, 2)
                guard (8_000...192_000).contains(rate), (1...2).contains(channels) else {
                    throw LocalSpeechError.invalidAudio
                }
                format = (rate, channels)
            } else if tag == Data("data".utf8) {
                guard let format, size >= format.channels * 2, size.isMultiple(of: format.channels * 2) else {
                    throw LocalSpeechError.invalidAudio
                }
                let projected = ((size / format.channels) * 24_000 + format.rate - 1) / format.rate
                guard projected <= remaining else { throw LocalSpeechError.invalidAudio }
                let pcm = frame.subdata(in: start..<end)
                if format.rate == Int(SpeechPlayer.sampleRate), format.channels == 1 { return pcm }
                return try resample(pcm, rate: format.rate, channels: format.channels)
            }
            position = end + size % 2
        }
        throw LocalSpeechError.invalidAudio
    }

    private static func resample(_ bytes: Data, rate: Int, channels: Int) throws -> Data {
        let frames = AVAudioFrameCount(bytes.count / (channels * 2))
        let capacity = AVAudioFrameCount(ceil(Double(frames) * SpeechPlayer.sampleRate / Double(rate))) + 64
        guard let source = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(rate),
                                         channels: AVAudioChannelCount(channels), interleaved: true),
              let target = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: SpeechPlayer.sampleRate,
                                         channels: 1, interleaved: false),
              let input = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: frames),
              let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity),
              let converter = AVAudioConverter(from: source, to: target),
              let samples = input.mutableAudioBufferList.pointee.mBuffers.mData else {
            throw LocalSpeechError.invalidAudio
        }
        input.frameLength = frames
        bytes.copyBytes(to: samples.assumingMemoryBound(to: UInt8.self), count: bytes.count)
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, state in
            if supplied {
                state.pointee = .endOfStream
                return nil
            }
            supplied = true
            state.pointee = .haveData
            return input
        }
        guard status != .error, error == nil, output.frameLength > 0,
              let data = output.int16ChannelData?.pointee else { throw LocalSpeechError.invalidAudio }
        return Data(bytes: data, count: Int(output.frameLength) * 2)
    }

    private static func number(_ data: Data, _ offset: Int, _ count: Int) -> Int {
        (0..<count).reduce(0) { $0 | (Int(data[offset + $1]) << ($1 * 8)) }
    }
}
