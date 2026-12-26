import Combine
import Foundation

struct ModelSource {
    static let revisions = [
        LocalSpeechModel.qwenID: "6415d95f88be018ff9e46813119dc3bc12261328",
        LocalSpeechModel.largeQwenID: "52f4770fd9726457eae3d3b6aa92047a25a10776",
        LocalSpeechModel.kokoroID: "a71e4d38b236d968966a2002c4c895dbd12b1c3c",
        "hexgrad/Kokoro-82M": "f3ff3571791e39611d31c381e3a41a3af07b4987"
    ]
    let url: URL
    let reviewed: Bool

    init?(_ repository: String?, revision: String?) {
        guard let repository, (try? LocalModelQuery(repository)) == .repository(repository),
              var page = URL(string: "https://huggingface.co/" + repository) else { return nil }
        if let revision, revision.range(of: "^[0-9a-f]{40}$", options: .regularExpression) != nil {
            page.append(path: "tree/" + revision)
        }
        reviewed = revision != nil && revision == Self.revisions[repository]
        url = page
    }
}

enum LocalModelQuery: Equatable {
    case search(String)
    case repository(String)

    init(_ entry: String) throws {
        let text = entry.trimmingCharacters(in: .whitespacesAndNewlines)
        let bareLink = text.lowercased().hasPrefix("huggingface.co/")
        let id: String
        if bareLink || text.contains("://") {
            let address = bareLink ? "https://\(text)" : text
            guard let link = URLComponents(string: address),
                  link.scheme?.lowercased() == "https", link.host?.lowercased() == "huggingface.co",
                  link.user == nil, link.password == nil, link.port == nil else {
                throw ReadError("Paste a Hugging Face model link.")
            }
            let path = link.path.split(separator: "/")
            guard path.count >= 2, !["datasets", "spaces", "collections"].contains(path[0]) else {
                throw ReadError("Paste a Hugging Face model link.")
            }
            guard (path.count == 2 || path.dropFirst(2).elementsEqual(["tree", "main"])),
                  !(link.queryItems ?? []).contains(where: { ["revision", "ref"].contains($0.name.lowercased()) }) else {
                throw ReadError("Use the model page or tree/main link. Specific versions and file links are not supported.")
            }
            id = path.prefix(2).joined(separator: "/")
        } else if text.contains("/") {
            id = text
        } else {
            self = .search(text)
            return
        }
        guard id.range(of: #"^[A-Za-z0-9_][A-Za-z0-9_.-]*/[A-Za-z0-9_][A-Za-z0-9_.-]*$"#,
                       options: .regularExpression) != nil else {
            throw ReadError("Enter a model ID in the form owner/model.")
        }
        self = .repository(id)
    }
}

// Only a single, self-contained Hub snapshot can be moved as a unit. Check
// metadata on demand, never hash weights or inspect model files during reading.
struct ModelRemoval: Equatable {
    let model: LocalSpeechModel
    let repository: String
    let directory: URL
    private(set) var bytes: Int64 = 0
    private struct Entry: Equatable {
        let device: dev_t
        let inode: ino_t
        let isDirectory: Bool
        let size: Int64
        let seconds: Int
        let nanos: Int

        init(_ info: stat) {
            device = info.st_dev
            inode = info.st_ino
            isDirectory = info.st_mode & S_IFMT == S_IFDIR
            size = info.st_size
            seconds = info.st_ctimespec.tv_sec
            nanos = info.st_ctimespec.tv_nsec
        }
    }
    private struct Tree: Decodable {
        struct File: Decodable {
            let size: Int64
            let blob_id: String
            let lfs_sha256: String?
        }
        let format_version: Int
        let files: [String: File]
    }
    private struct Verification: Decodable {
        let commit: String
        let files: [String]
    }
    private var entries = [String: Entry]()

    static func review(_ model: LocalSpeechModel, repository: String, root: URL, previous: Self? = nil) async throws -> Self {
        try await Task.detached(priority: .utility) {
            do { return try Self(model, repository: repository, root: root, previous: previous) }
            catch {
                throw ReadError("Could not verify the model folder. Check for multiple versions, unexpected files or links, or unfinished downloads.")
            }
        }.value
    }

    // A writer can take a Hub lock before creating its partial file. Keep
    // existing locks until the move finishes, even if a download just started.
    func checkForWriters(then move: ((URL) throws -> Void)? = nil) throws {
        let locks = directory.deletingLastPathComponent()
            .appendingPathComponent(".locks/" + directory.lastPathComponent, isDirectory: true)
        var handles = [Int32]()
        defer { for fd in handles { close(fd) } }
        var info = stat()
        if lstat(locks.path, &info) == 0 {
            guard info.st_mode & S_IFMT == S_IFDIR,
                  locks.resolvingSymlinksInPath().path == locks.standardizedFileURL.path
            else { throw LocalSpeechError.invalidResponse }
            for name in try FileManager.default.contentsOfDirectory(atPath: locks.path) where name.hasSuffix(".lock") {
                let fd = open(locks.appendingPathComponent(name).path, O_RDONLY | O_NONBLOCK | O_SHLOCK | O_NOFOLLOW | O_CLOEXEC)
                guard fd >= 0 else { throw ReadError("Wait for the current download or deletion to finish.") }
                handles.append(fd)
            }
        } else if errno != ENOENT {
            throw LocalSpeechError.invalidResponse
        }
        // Catch folder swaps and new files in nested directories since the background scan.
        let changed = ReadError("Model files changed. Review the model again.")
        guard directory.resolvingSymlinksInPath().path == directory.standardizedFileURL.path else { throw changed }
        for (path, entry) in entries where entry.isDirectory {
            guard lstat(directory.appendingPathComponent(path).path, &info) == 0, Entry(info) == entry else { throw changed }
        }
        try move?(directory)
    }

    private init(_ model: LocalSpeechModel, repository: String, root: URL, previous: Self?) throws {
        let files = FileManager.default
        let invalid = LocalSpeechError.invalidResponse
        guard try LocalModelQuery(repository) == .repository(repository), !repository.contains("--") else { throw invalid }
        self.model = model
        self.repository = repository
        let name = "models--" + repository.replacingOccurrences(of: "/", with: "--")
        let cache = root.appendingPathComponent("models", isDirectory: true)
        directory = cache.appendingPathComponent(name, isDirectory: true)
        guard directory.resolvingSymlinksInPath().path == directory.standardizedFileURL.path,
              try files.contentsOfDirectory(atPath: cache.path).contains(name) else { throw invalid }

        let snapshots = directory.appendingPathComponent("snapshots", isDirectory: true)
        guard snapshots.resolvingSymlinksInPath().path == snapshots.standardizedFileURL.path else { throw invalid }
        let revisions = try files.contentsOfDirectory(atPath: snapshots.path)
        guard revisions.count == 1, let rev = revisions.first,
              rev.wholeMatch(of: #/[a-f0-9]{40}/#) != nil else { throw invalid }
        let prefix = "snapshots/" + rev + "/"
        var blobs = Set<String>(), linked = [String: String](), fragments = [String: String]()
        let tree = "trees/\(rev).json"
        let records = [".voicebox/verified-main.json", ".voicebox/verified-\(rev).json"]
        func inspect(_ path: String, depth: Int) throws {
            let url = directory.appendingPathComponent(path)
            var info = stat()
            guard depth <= 16, entries.count < 16384, lstat(url.path, &info) == 0,
                  info.st_uid == getuid(), path.isEmpty || entries[""]?.device == info.st_dev else { throw invalid }
            entries[path] = Entry(info)
            switch info.st_mode & S_IFMT {
            case S_IFDIR:
                guard ["", "refs", "trees", "blobs", ".voicebox", "snapshots", ".no_exist", ".no_exist/" + rev,
                       "snapshots/" + rev].contains(path) || path.hasPrefix(prefix) || path.hasPrefix(".no_exist/" + rev + "/")
                else { throw invalid }
                let names = try files.contentsOfDirectory(atPath: url.path)
                guard !names.isEmpty || path == ".voicebox" || path == ".no_exist" else { throw invalid }
                for child in names {
                    try inspect(path.isEmpty ? child : path + "/" + child, depth: depth + 1)
                }
            case S_IFLNK:
                // Hub links are relative to the snapshot and point directly at a local blob.
                let target = try files.destinationOfSymbolicLink(atPath: url.path)
                guard path.hasPrefix(prefix), url.pathExtension.lowercased() != "mp3",
                      let digest = target.split(separator: "/").last,
                      target == String(repeating: "../", count: depth - 1) + "blobs/" + digest else { throw invalid }
                linked[String(path.dropFirst(prefix.count))] = String(digest)
            case S_IFREG:
                guard info.st_nlink == 1 else { throw invalid }
                if path.wholeMatch(of: #/blobs/[0-9a-f]{40}([0-9a-f]{24})?/#) != nil {
                    blobs.insert(url.lastPathComponent)
                } else if let match = path.wholeMatch(of: #/blobs/([0-9a-f]{64})\.[0-9a-f]{8}\.incomplete/#) {
                    fragments[path] = "blobs/" + match.1
                } else if path == "refs/main" {
                    guard info.st_size == 40 || info.st_size == 41 else { throw invalid }
                } else if path == tree || records.contains(path) {
                    guard (1...8_388_608).contains(info.st_size) else { throw invalid }
                } else {
                    guard info.st_size == 0, path == prefix + ".readtext-mlx" ||
                        (path.hasPrefix(".no_exist/" + rev + "/") && url.pathExtension.lowercased() != "mp3") else { throw invalid }
                }
                guard info.st_size <= Int64.max - bytes else { throw invalid }
                bytes += info.st_size
            default: throw invalid
            }
        }
        try inspect("", depth: 0)
        try checkForWriters()
        let kokoro = repository == "hexgrad/Kokoro-82M"
        let weights = linked.filter { name, _ in
            kokoro ? name == "kokoro-v1_0.pth" : !name.contains("/") && name.hasSuffix(".safetensors")
        }
        guard blobs == Set(linked.values), let config = linked["config.json"], (entries["blobs/" + config]?.size ?? 0) > 0,
              !weights.isEmpty, weights.values.allSatisfy({ (entries["blobs/" + $0]?.size ?? 0) > 0 }),
              let ref = String(data: try read("refs/main"), encoding: .utf8),
              ref == rev || ref == rev + "\n" else { throw invalid }

        // Hub trees describe the entire repository. Only a subset may be downloaded.
        if entries[tree] != nil {
            let index = try JSONDecoder().decode(Tree.self, from: read(tree))
            guard index.format_version == 1 else { throw invalid }
            for (path, digest) in linked {
                guard let file = index.files[path], (file.lfs_sha256 ?? file.blob_id) == digest,
                      file.size == entries["blobs/" + digest]?.size else { throw invalid }
            }
        } else {
            // Older Hub versions and individual Kokoro downloads have no tree.
            for path in linked.keys {
                if kokoro {
                    guard path == "config.json" || path == "kokoro-v1_0.pth" ||
                        path.wholeMatch(of: #/voices/[\w.-]+\.pt/#) != nil else { throw invalid }
                } else {
                    guard path.wholeMatch(of: #/.+\.(json|safetensors|model|tiktoken|txt|jinja|yaml|npz)/#) != nil else { throw invalid }
                }
            }
        }
        for path in records where entries[path] != nil {
            let record = try JSONDecoder().decode(Verification.self, from: read(path))
            guard record.commit == rev, !record.files.isEmpty, record.files.allSatisfy({
                linked[$0] != nil || ($0 == ".readtext-mlx" && entries[prefix + $0] != nil)
            }) else { throw invalid }
        }
        // A resumed Hub transfer can leave an older prefix. Compare it only
        // once, then use the same file identities as the rest of the review.
        for (path, complete) in fragments {
            guard let part = entries[path], let full = entries[complete],
                  part.size > 0, part.size < full.size else { throw invalid }
            if previous?.entries[path] == part && previous?.entries[complete] == full { continue }
            let source = try openFile(path), finished = try openFile(complete)
            var remaining = part.size
            while remaining > 0 {
                let count = Int(min(remaining, 1_048_576))
                guard let bytes = try source.read(upToCount: count), bytes.count == count,
                      try finished.read(upToCount: count) == bytes else { throw invalid }
                remaining -= Int64(count)
            }
        }
    }

    private func openFile(_ path: String) throws -> FileHandle {
        let fd = open(directory.appendingPathComponent(path).path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw LocalSpeechError.invalidResponse }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              entries[path] == Entry(info) else { throw LocalSpeechError.invalidResponse }
        return file
    }

    private func read(_ path: String) throws -> Data {
        guard let size = entries[path]?.size, let data = try openFile(path).read(upToCount: Int(size)),
              data.count == size else { throw LocalSpeechError.invalidResponse }
        return data
    }
}

@MainActor
final class LocalModelLibrary: ObservableObject {
    struct Inspection: Decodable {
        enum Issue: String, Decodable {
            case notFound, notPublic, notMLX, unsupportedSpeech, needsCustomVoice, missingFiles, unknownSize
            case notInVoiceboxCatalog, busy, unverifiedFiles

            var message: LocalizedStringResource {
                switch self {
                case .notFound: "This model could not be found or accessed on Hugging Face."
                case .notPublic: "This model requires Hugging Face access."
                case .notMLX: "This model is not published in MLX format."
                case .unsupportedSpeech: "MLX Audio does not support this model for reading aloud."
                case .needsCustomVoice: "Choose a CustomVoice version of Qwen3-TTS."
                case .missingFiles: "This repository is missing files needed for local speech."
                case .unknownSize: "The download size could not be verified."
                case .busy: "Model files are in use. Check again when the transfer finishes."
                case .unverifiedFiles: "Could not verify the shared Qwen files. Check the files again before downloading."
                case .notInVoiceboxCatalog: "This model is outside Voicebox’s available reading catalog."
                }
            }
        }

        let id: String
        let revision: String?
        let bytes: Int64?
        let issue: Issue?
        let voiceLanguages: VoiceLanguageSummary?

        init(id: String, revision: String?, bytes: Int64?, issue: Issue?, voiceLanguages: VoiceLanguageSummary? = nil) {
            self.id = id
            self.revision = revision
            self.bytes = bytes
            self.issue = issue
            self.voiceLanguages = voiceLanguages
        }

        var passedCompatibility: Bool { issue == nil && bytes != nil }
    }

    struct DownloadProgress: Decodable {
        enum Stage: String, Decodable { case transferring, verifying }

        let stage: Stage
        let receivedBytes: Int64
        let totalBytes: Int64
        let cancellable: Bool?

        var fraction: Double {
            guard totalBytes > 0 else { return 0 }
            return min(1, max(0, Double(receivedBytes) / Double(totalBytes)))
        }
    }

    enum Operation: Equatable {
        case refresh, search(String), inspect(String), download(String, String?), delete(String)

        var isSearching: Bool {
            if case .search = self { return true }
            return false
        }
    }

    static let suggestedIDs = [LocalSpeechModel.qwenID, LocalSpeechModel.kokoroID, LocalSpeechModel.largeQwenID]

    @Published private(set) var connection: LocalSpeechProvider.Connection = .checking
    @Published private(set) var voiceboxAcceleration: VoiceboxModelService.Acceleration?
    enum CatalogState { case unknown, loading, ready, failed }
    @Published private(set) var catalogState = CatalogState.unknown
    @Published private(set) var incompleteModels: [String] = []
    @Published private(set) var installed: [LocalSpeechModel] = []
    @Published private(set) var searchResults: [Inspection]?
    @Published private(set) var inspection: Inspection?
    @Published private(set) var operation: Operation?
    @Published private(set) var downloadProgress: DownloadProgress?
    @Published private(set) var isCancellingDownload = false
    @Published private(set) var notice: LocalizedStringResource?
    @Published private(set) var failure: LocalizedStringResource?

    let provider: LocalSpeechProvider
    var canCancelDownload: Bool { provider == .mlxAudio || downloadProgress?.cancellable == true }
    var suggestions: [String] {
        let ids = provider == .voicebox ? voiceboxCatalog.compactMap { entry -> String? in
            guard let repo = entry.repoID, ModelSource.revisions[repo] != nil else { return nil }
            return entry.model.id
        } : Self.suggestedIDs
        return ids.filter { model($0) == nil }
    }

    private let root: URL
    private let helper: URL?
    private let trash: (URL) throws -> Void
    private let configuration: URLSessionConfiguration?
    private(set) var port: Int
    private var voicebox: VoiceboxModelService?
    private var voiceboxCatalog: [VoiceboxModelService.Entry] = []
    private var process: Process?
    private var job: Task<Void, Never>?
    private var cancellationTask: Task<Void, Never>?
    private var cancelled = false
    private var transferDirectory: URL?
    var cancellationNotice: LocalizedStringResource? { cancelled ? notice : nil }
    private var refreshAfterOperation = false
    private var reconnectAfterOperation = false
    private var checkingSharedQwen = false

    nonisolated static var supportRoot: URL {
        LocalRuntime.isolatedRoot ?? URL.applicationSupportDirectory.appendingPathComponent("Read Text/Local Speech", isDirectory: true)
    }

    init(root: URL = LocalModelLibrary.supportRoot,
         helper: URL? = Bundle.main.url(forResource: "mlx-model-cache", withExtension: "py"),
         provider: LocalSpeechProvider = .mlxAudio, port: Int? = nil,
         configuration: URLSessionConfiguration? = nil,
         trash: @escaping (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }) {
        self.trash = trash
        self.root = root
        self.helper = helper
        self.configuration = configuration
        self.provider = provider
        self.port = port ?? provider.defaultPort
        if provider == .voicebox { voicebox = VoiceboxModelService(port: self.port, configuration: configuration) }
    }

    func model(_ id: String) -> LocalSpeechModel? { installed.first { $0.id == id } }
    func name(for id: String) -> String { voiceboxEntry(id)?.model.name ?? LocalSpeechModel.displayName(id) }

    func repository(for id: String) -> String? {
        if provider == .mlxAudio { return id }
        return voiceboxEntry(id)?.repoID ?? (id == LocalSpeechModel.voiceboxQwen.id ? LocalSpeechModel.qwenID : nil)
    }

    func repositoryMatch(_ repository: String) -> Bool {
        if repository == LocalSpeechModel.kokoroID && provider == .voicebox { return false }
        if repository == "hexgrad/Kokoro-82M" && provider == .mlxAudio { return false }
        if catalogState != .ready { return true }
        if provider == .mlxAudio { return model(repository) != nil }
        return voiceboxCatalog.contains { $0.repoID == repository }
    }

    func changingFiles(for repository: String) -> Bool {
        switch operation {
        case .delete(let id), .download(let id, _): self.repository(for: id) == repository
        default: false
        }
    }

    func refresh(afterTransfer: Bool = false) {
        if job != nil {
            if afterTransfer || operation != .refresh { refreshAfterOperation = true }
            return
        }
        perform(.refresh)
    }

    // Readers only wait on a cold catalog. A Voicebox refresh can turn into a
    // long-running download after the list of usable models is already known.
    func ensureCatalog(for modelID: String? = nil, while current: () -> Bool = { true }) async throws {
        if catalogState != .ready && catalogState != .loading { refresh() }
        let deadline = ContinuousClock.now + .seconds(12)
        while catalogState != .ready || (checkingSharedQwen && modelID == LocalSpeechModel.voiceboxQwen.id) {
            guard current() else { throw CancellationError() }
            guard job != nil, ContinuousClock.now < deadline else {
                throw ReadError("Could not check the downloaded models. Check the local service and try again.")
            }
            try await Task.sleep(for: .milliseconds(25))
        }
    }

    func setPort(_ port: Int) {
        guard self.port != port, operation == nil else { return }
        self.port = port
        connection = .checking
        catalogState = .unknown
        voiceboxAcceleration = nil
        if provider == .voicebox {
            voicebox = VoiceboxModelService(port: port, configuration: configuration)
            installed = []
            voiceboxCatalog = []
        }
        clearLookup()
    }

    var needsLocalSetup: Bool { !LocalRuntime.isInstalled(provider, root: root) }

    var startCommand: String? {
        guard let launcher = Bundle.main.url(forResource: "read-text-local", withExtension: "sh", subdirectory: "LocalSpeech") else { return nil }
        let path = launcher.path.replacingOccurrences(of: "'", with: "'\\''")
        let prefix = LocalRuntime.isolatedRoot.map { "READTEXT_LOCAL_ROOT='\($0.path.replacingOccurrences(of: "'", with: "'\\''"))' " } ?? ""
        return "\(prefix)/bin/zsh -f '\(path)' \(needsLocalSetup ? "setup" : "start") \(provider.launcherArgument) \(port)"
    }

    func checkConnection(refreshModels: Bool = false) async {
        let checkedPort = port
        let status = await LocalSpeech.probe(provider, port: checkedPort)
        guard checkedPort == port, !Task.isCancelled else { return }
        applyConnection(status, refreshModels: refreshModels)
        await refreshAcceleration()
    }

    func applyConnection(_ status: LocalSpeechProvider.Connection, refreshModels: Bool = false) {
        let reconnected = status == .connected && connection != .connected
        if reconnected && provider == .voicebox {
            if job == nil { voicebox = VoiceboxModelService(port: port, configuration: configuration) }
            else { reconnectAfterOperation = true }
        }
        if status != connection { connection = status }
        if reconnected || (refreshModels && status == .connected) { refresh() }
        if status != .connected, voiceboxAcceleration != nil { voiceboxAcceleration = nil }
    }

    func invalidateReadiness() {
        voiceboxAcceleration = nil
    }

    func refreshAcceleration() async {
        guard connection == .connected, let voicebox else { return }
        let checkedPort = port
        let acceleration = await voicebox.acceleration()
        guard checkedPort == port, voicebox === self.voicebox, connection == .connected, !Task.isCancelled else { return }
        if acceleration != voiceboxAcceleration { voiceboxAcceleration = acceleration }
    }

    // Only the streaming Qwen route depends on this warm-up. A ready
    // service needs no extra round trip. The speech preflight still runs.
    func waitForVoicebox(modelID: String, timeout: Duration = .seconds(90)) async throws {
        guard provider == .voicebox, modelID == LocalSpeechModel.voiceboxQwen.id else { return }
        let deadline = ContinuousClock.now + timeout
        while true {
            try Task.checkCancellation()
            guard connection == .connected else { throw LocalSpeechError.unavailable(provider.label, port) }
            if voiceboxAcceleration == .ready { return }
            guard ContinuousClock.now < deadline else { throw LocalSpeechError.voiceboxNotReady }
            await refreshAcceleration()
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw LocalSpeechError.voiceboxNotReady }
            switch voiceboxAcceleration {
            case .ready: return
            case .warming:
                try await Task.sleep(until: min(deadline, ContinuousClock.now + .milliseconds(250)), clock: .continuous)
            case .modelMissing: throw LocalSpeechError.missingModel
            case .unavailable, nil: throw LocalSpeechError.voiceboxNotReady
            }
        }
    }

    func lookup(_ input: String) {
        guard operation == nil else { return }
        clearLookup()
        do {
            switch try LocalModelQuery(input) {
            case .search(let name):
                guard !name.isEmpty else { return }
                perform(.search(name))
            case .repository(let id):
                inspect(id)
            }
        } catch {
            failure = .init(describing: error)
        }
    }

    func inspect(_ id: String) {
        guard operation == nil else { return }
        clearInspection()
        if let installed = model(id) {
            inspection = Inspection(id: installed.id, revision: nil, bytes: nil, issue: nil,
                                    voiceLanguages: installed.voiceLanguages)
        } else if let checked = searchResults?.first(where: { $0.id == id && $0.passedCompatibility }) {
            inspection = checked
        } else {
            perform(.inspect(id))
        }
    }

    func clearLookup() {
        searchResults = nil
        clearInspection()
    }

    func clearInspection() {
        inspection = nil
        notice = nil
        failure = nil
    }

    var downloadID: String? {
        if case .download(let id, _) = operation { return id }
        return nil
    }

    func downloadInspectedModel(peer: LocalModelLibrary) {
        guard let inspection, inspection.passedCompatibility, let bytes = inspection.bytes,
              provider == .voicebox || inspection.revision != nil,
              model(inspection.id) == nil else { return }
        let repo = repository(for: inspection.id)
        if let repo, peer.changingFiles(for: repo) { return }
        let download = Operation.download(inspection.id, inspection.revision)
        perform(download) { [self] in
            let target: URL
            if let voicebox {
                target = try await voicebox.cacheDirectory()
            } else {
                target = root.appendingPathComponent("models", isDirectory: true)
            }
            guard !cancelled else { throw CancellationError() }
            try Self.checkDownloadSpace(bytes, at: target)
            transferDirectory = target
            try await execute(download)
            if let repo, peer.connection == .connected, repo == LocalSpeechModel.qwenID || peer.repositoryMatch(repo) {
                peer.refresh(afterTransfer: true)
            }
        }
    }

    // Called once after cancellation. Never create lock files or change the cache.
    nonisolated static func idlePartialBytes(in cache: URL, repository: String) -> Int64 {
        guard (try? LocalModelQuery(repository)) == .repository(repository) else { return 0 }
        let folder = "models--" + repository.replacingOccurrences(of: "/", with: "--")
        let root = cache.resolvingSymlinksInPath()
        let blobs = root.appendingPathComponent(folder + "/blobs")
        let locks = root.appendingPathComponent(".locks/" + folder)
        guard blobs.resolvingSymlinksInPath().path == blobs.path,
              locks.resolvingSymlinksInPath().path == locks.path,
              let files = try? FileManager.default.contentsOfDirectory(atPath: blobs.path) else { return 0 }
        var total: Int64 = 0
        for file in files where file.hasSuffix(".incomplete") {
            guard file.range(of: #"^([0-9a-f]{40}|[0-9a-f]{64})(\.[0-9a-f]{8})?\.incomplete$"#,
                             options: .regularExpression) != nil,
                  let hash = file.split(separator: ".").first else { continue }
            let lock = locks.appendingPathComponent(String(hash) + ".lock")
            let fd = open(lock.path, O_RDONLY | O_NONBLOCK | O_SHLOCK | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { continue }
            defer { close(fd) }
            var owner = stat(), part = stat()
            guard fstat(fd, &owner) == 0, owner.st_mode & S_IFMT == S_IFREG, owner.st_uid == geteuid(),
                  lstat(blobs.appendingPathComponent(file).path, &part) == 0,
                  part.st_mode & S_IFMT == S_IFREG, part.st_uid == geteuid(), part.st_nlink == 1,
                  part.st_size > 0, part.st_size <= Int64.max - total else { continue }
            total += part.st_size
        }
        return total
    }

    static func availableBytes(at target: URL) -> Int64? {
        var directory = target.standardizedFileURL
        var isDirectory: ObjCBool = false
        while !FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory) {
            let parent = directory.deletingLastPathComponent()
            guard parent.path != directory.path else { return nil }
            directory = parent
        }
        guard isDirectory.boolValue,
              let free = try? directory.resolvingSymlinksInPath().resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity
        else { return nil }
        return Int64(free)
    }

    static func checkDownloadSpace(_ bytes: Int64, at target: URL) throws {
        guard bytes >= 0, let free = availableBytes(at: target) else {
            throw ReadError("Could not check disk space for the model. Check the model folder and retry.")
        }
        guard free >= bytes else {
            let needed = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
            let available = ByteCountFormatter.string(fromByteCount: free, countStyle: .file)
            throw ReadError("Not enough disk space. This download needs \(needed). Available space is \(available). Free space and retry.")
        }
    }

    static func transferError(_ detail: String?, fallback: LocalizedStringResource) -> ReadError {
        if let detail, detail.contains("[Errno 28]") || detail.localizedCaseInsensitiveContains("no space left on device") {
            return ReadError("Not enough disk space to finish downloading. Free space and retry.")
        }
        return ReadError(fallback)
    }

    func reviewRemoval(_ model: LocalSpeechModel, ready: @escaping (ModelRemoval) -> Void) {
        perform(.inspect(model.id)) { [self] in
            guard let repo = repository(for: model.id) else { throw LocalSpeechError.invalidResponse }
            ready(try await ModelRemoval.review(model, repository: repo, root: root))
        }
    }

    func delete(_ review: ModelRemoval, sharingWith peer: LocalModelLibrary?,
                confirmIdle: @escaping (LocalModelLibrary?) throws -> Void) {
        let model = review.model, repository = review.repository
        guard self.model(model.id) == model, self.repository(for: model.id) == repository else { return }
        perform(.delete(model.id)) { [self] in
            let voiceboxLibrary = provider == .voicebox ? self : peer
            let mlxLibrary = provider == .mlxAudio ? self : peer
            let shared: SharedCache
            if let peer, let voiceboxLibrary, let mlxLibrary {
                guard !peer.changingFiles(for: repository) else {
                    throw ReadError("Wait for the current download or deletion to finish.")
                }
                shared = try await voiceboxLibrary.sharedCache(for: repository, with: mlxLibrary)
                if shared.isShared && peer.provider == .mlxAudio {
                    peer.refresh()
                    try await peer.ensureCatalog()
                }
            } else {
                shared = .independent
            }
            let affected = shared.isShared ? peer : nil
            if let voicebox, !shared.isShared {
                let cache = review.directory.deletingLastPathComponent().resolvingSymlinksInPath()
                guard try await voicebox.cacheDirectory().path == cache.path else {
                    throw ReadError("Voicebox could not identify its model folder.")
                }
            }
            @MainActor func recheck() async throws {
                guard try await ModelRemoval.review(model, repository: repository, root: root, previous: review) == review,
                      self.model(model.id) == model, self.repository(for: model.id) == repository else {
                    throw ReadError("Model files changed. Review the model again.")
                }
                try confirmIdle(affected)
            }
            try await recheck()
            if provider == .mlxAudio || shared.isShared, let mlxLibrary {
                let client = LocalSpeech(provider: .mlxAudio, port: mlxLibrary.port,
                                         configuration: mlxLibrary.configuration)
                defer { client.close() }
                try await client.unloadModel(repository: repository)
                try confirmIdle(affected)
            }
            let unloading: VoiceboxModelService?
            let unloadID: String
            if case let .online(id, service) = shared {
                unloading = service
                unloadID = id
            } else {
                unloading = voicebox
                unloadID = model.id
            }
            var acknowledged = false
            do {
                try await unloading?.unload(unloadID, repository: repository)
                acknowledged = true
                try await recheck()
                try review.checkForWriters(then: trash)
            } catch {
                if repository == LocalSpeechModel.qwenID, let unloading {
                    // A lost response can follow a successful discard. Never
                    // resume a rejected request or disturb a still-loaded model.
                    if !acknowledged {
                        guard !(error is ReadError), await unloading.acceleration() == .modelMissing else { throw error }
                    }
                    voiceboxLibrary?.invalidateReadiness()
                    guard (try? await unloading.checkSharedQwen(resume: true))?.repaired == true else {
                        throw ReadError("Could not remove the model. Check its files and restart Voicebox before using it again.")
                    }
                }
                throw error
            }
            invalidateDeletedRepository(repository)
            affected?.invalidateDeletedRepository(repository)
            notice = "Moved \(model.name) to the Trash."
        }
    }

    private enum SharedCache {
        case independent, online(String, VoiceboxModelService)

        var isShared: Bool {
            if case .independent = self { return false }
            return true
        }
    }

    private func sharedCache(for repository: String, with mlx: LocalModelLibrary) async throws -> SharedCache {
        guard let voicebox else { throw ReadError("Voicebox could not identify its model folder.") }
        do {
            let directory = try await voicebox.cacheDirectory()
            let mlxDirectory = mlx.root.appendingPathComponent("models", isDirectory: true)
                .resolvingSymlinksInPath().standardizedFileURL
            guard directory.path == mlxDirectory.path else { return .independent }
            let catalog = try await voicebox.catalog()
            guard let entry = catalog.first(where: { $0.repoID == repository }) else {
                if repository == LocalSpeechModel.qwenID || catalog.contains(where: { $0.repoID == nil }) {
                    throw ReadError("Could not confirm whether Voicebox is using the shared model. Check the service and try again.")
                }
                return .independent
            }
            guard !catalog.contains(where: { $0.repoID == repository && $0.downloading }) else {
                throw ReadError("Voicebox is downloading this model. Try again when the download has ended.")
            }
            voiceboxCatalog = catalog
            installed = catalog.filter(\.downloaded).map(\.model)
            catalogState = .ready
            return .online(entry.model.id, voicebox)
        } catch let error as ReadError {
            throw error
        } catch {
            throw ReadError("Could not confirm whether Voicebox is using the shared model. Check the service and try again.")
        }
    }

    private func invalidateDeletedRepository(_ repository: String) {
        installed.removeAll { self.repository(for: $0.id) == repository }
        if repository == LocalSpeechModel.qwenID { voiceboxAcceleration = nil }
        if job == nil { refresh() }
        else { refreshAfterOperation = true }
    }

    func cancelDownload() {
        guard canCancelDownload, !isCancellingDownload, downloadProgress?.stage != .verifying,
              let job, case .download(let id, _) = operation else { return }
        isCancellingDownload = true
        failure = nil

        guard let voicebox else {
            cancelled = true
            if process?.isRunning == true { process?.terminate() }
            return
        }

        cancellationTask = Task { [self] in
            do {
                let stopped = try await voicebox.cancelDownload(id)
                try Task.checkCancellation()
                guard stopped else { throw ReadError("Voicebox could not confirm that the download stopped.") }
                cancelled = true
                job.cancel()
            } catch {
                guard !Task.isCancelled else { return }
                isCancellingDownload = false
                failure = .init(describing: error)
            }
        }
    }

    private func perform(_ operation: Operation, preservingNotice: Bool = false, action: (() async throws -> Void)? = nil) {
        guard job == nil else { return }
        self.operation = operation
        if operation == .refresh { catalogState = .loading }
        downloadProgress = nil
        if !preservingNotice { notice = nil }
        failure = nil
        cancelled = false
        job = Task { [self] in
            defer {
                cancellationTask?.cancel()
                cancellationTask = nil
                isCancellingDownload = false
                self.operation = nil
                transferDirectory = nil
                downloadProgress = nil
                process = nil
                job = nil
                if reconnectAfterOperation {
                    reconnectAfterOperation = false
                    voicebox = VoiceboxModelService(port: port, configuration: configuration)
                    refreshAfterOperation = true
                }
                if refreshAfterOperation {
                    refreshAfterOperation = false
                    perform(.refresh, preservingNotice: true)
                }
            }
            do {
                guard !cancelled else { throw CancellationError() }
                if let action { try await action() }
                else { try await execute(operation) }
            } catch {
                if catalogState == .loading { catalogState = .failed }
                if cancelled {
                    var bytes: Int64 = 0
                    if let cache = transferDirectory, let id = downloadID, let repo = repository(for: id) {
                        bytes = await Task.detached(priority: .utility) {
                            Self.idlePartialBytes(in: cache, repository: repo)
                        }.value
                    }
                    if bytes > 0 {
                        let size = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
                        notice = "Download cancelled. \(size) in partial files. Retrying may start over."
                    } else {
                        notice = "Download cancelled. Retrying may start over."
                    }
                } else {
                    failure = .init(describing: error)
                }
            }
        }
    }

    private func execute(_ operation: Operation) async throws {
        if let voicebox { try await performVoicebox(operation, service: voicebox) }
        else { try await performMLX(operation) }
    }

    private func performMLX(_ operation: Operation) async throws {
        switch operation {
        case .refresh:
            try await updateInstalled(["list"])
        case .search(let query):
            guard let search = try await run(["search", query]).search else {
                throw ReadError("The model search results could not be read.")
            }
            searchResults = search.results.filter { $0.passedCompatibility && $0.revision != nil }
            if search.incomplete {
                notice = "Some matches could not be checked. Search again to retry."
            }
        case .inspect(let id):
            guard let checked = try await run(["inspect", id]).inspection else {
                throw ReadError("The model details could not be read.")
            }
            inspection = checked
        case let .download(id, revision):
            guard let revision else { throw ReadError("A checked model revision is required to download.") }
            try await updateInstalled(["download", id, revision])
            guard model(id) != nil else { throw ReadError("The downloaded model could not be verified.") }
            notice = inspection?.id == id && inspection?.bytes == 0 ? "\(name(for: id)) is ready." : "\(name(for: id)) downloaded."
        case .delete:
            // Removal always requires the user-reviewed folder and idle checks.
            throw LocalSpeechError.invalidResponse
        }
    }

    private func performVoicebox(_ operation: Operation, service: VoiceboxModelService) async throws {
        switch operation {
        case .refresh:
            try await updateVoiceboxCatalog(service)
            if let entry = voiceboxCatalog.first(where: { $0.downloading && !$0.downloaded }) {
                self.operation = .download(entry.model.id, nil)
                try await finishVoiceboxDownload(entry.model.id, service: service)
            }
        case .search(let query):
            try await updateVoiceboxCatalog(service)
            searchResults = voiceboxCatalog.filter { item in
                [item.model.id, item.model.name, item.repoID ?? ""].contains { $0.localizedCaseInsensitiveContains(query) }
            }.map { Inspection(id: $0.model.id, revision: nil, bytes: nil, issue: nil) }
        case .inspect(let id):
            let previous = voiceboxEntry(id)
            var shared: VoiceboxModelService.SharedQwen?
            if previous == nil || previous?.repoID == LocalSpeechModel.qwenID {
                shared = try await updateVoiceboxCatalog(service)
                // Retry once only on explicit inspection, never on every catalog refresh.
                if shared?.busy == true {
                    try await Task.sleep(for: .milliseconds(400))
                    shared = try await updateVoiceboxCatalog(service)
                }
            }
            guard let entry = voiceboxEntry(id) else {
                inspection = Inspection(id: id, revision: nil, bytes: nil, issue: .notInVoiceboxCatalog)
                return
            }
            let size: Int64?
            let issue: Inspection.Issue?
            if entry.downloaded {
                size = entry.model.bytes
                issue = nil
            } else if entry.downloading || shared?.busy == true {
                size = nil
                issue = .busy
            } else if entry.model.id == LocalSpeechModel.voiceboxQwen.id, let shared {
                size = shared.missingBytes.flatMap { $0 > 0 || shared.cacheReady == true ? $0 : nil }
                issue = size == nil ? .unverifiedFiles : nil
            } else {
                size = try await service.estimatedBytes(for: entry.model.id)
                issue = size == nil ? .unknownSize : nil
            }
            inspection = Inspection(id: entry.model.id, revision: nil, bytes: size,
                                    issue: issue, voiceLanguages: entry.model.voiceLanguages)
        case .download(let id, _):
            try await finishVoiceboxDownload(id, service: service)
        case .delete:
            // Removal always requires the user-reviewed folder and idle checks.
            throw LocalSpeechError.invalidResponse
        }
    }

    private func voiceboxEntry(_ id: String) -> VoiceboxModelService.Entry? {
        voiceboxCatalog.first {
            $0.model.id.caseInsensitiveCompare(id) == .orderedSame || $0.repoID?.caseInsensitiveCompare(id) == .orderedSame
        }
    }

    @discardableResult
    private func updateVoiceboxCatalog(_ service: VoiceboxModelService) async throws -> VoiceboxModelService.SharedQwen? {
        func publish(_ entries: [VoiceboxModelService.Entry]) throws {
            guard service === voicebox, !reconnectAfterOperation, !Task.isCancelled,
                  connection != .unreachable, connection != .unexpectedResponse else { throw CancellationError() }
            voiceboxCatalog = entries
            installed = entries.filter(\.downloaded).map(\.model)
            catalogState = .ready
        }

        let entries = try await service.catalog()
        let needsCheck = entries.contains { $0.model.id == LocalSpeechModel.voiceboxQwen.id &&
            $0.repoID == LocalSpeechModel.qwenID && !$0.downloaded && !$0.downloading }
        // A slow optional repair must not hold up another installed voice.
        checkingSharedQwen = needsCheck
        defer { checkingSharedQwen = false }
        try publish(entries)
        guard needsCheck else { return nil }
        do {
            let shared = try await service.checkSharedQwen()
            if shared?.repaired == true {
                try publish(try await service.catalog())
                await refreshAcceleration()
            }
            return shared
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code != .timedOut {
            // Transport or identity loss invalidates this service, unlike a
            // slow file verification on an otherwise authenticated channel.
            catalogState = .failed
            voiceboxCatalog = []
            installed = []
            voiceboxAcceleration = nil
            throw error
        } catch {
            // Preserve only what the base catalog confirmed. Never fall back
            // to a full download estimate when verification was inconclusive.
            return .init(repaired: false, missingBytes: nil)
        }
    }

    private func finishVoiceboxDownload(_ id: String, service: VoiceboxModelService) async throws {
        let result = try await service.download(id) { downloadProgress = $0 }
        if result == .cancelled {
            cancelled = true
            throw CancellationError()
        }
        // A ready response can arrive without the final progress event.
        downloadProgress = .init(stage: .verifying, receivedBytes: 0, totalBytes: 0, cancellable: false)
        try await updateVoiceboxCatalog(service)
        guard model(id) != nil else { throw ReadError("Voicebox has not confirmed that the model is ready. Reopen Manage Models to check again.") }
        failure = nil
        notice = inspection?.id == id && inspection?.bytes == 0 ? "\(name(for: id)) is ready." : "\(name(for: id)) downloaded."
    }

    private struct Event: Decodable {
        struct Search: Decodable {
            let results: [Inspection]
            let incomplete: Bool
        }

        let models: [LocalSpeechModel]?
        let incompleteModels: [String]?
        let search: Search?
        let downloadProgress: DownloadProgress?
        let inspection: Inspection?
        let issue: Inspection.Issue?
        let error: String?
    }

    private func updateInstalled(_ arguments: [String]) async throws {
        let event = try await run(arguments)
        guard let models = event.models else {
            throw ReadError("The downloaded models could not be read.")
        }
        incompleteModels = event.incompleteModels ?? []
        installed = models
        catalogState = .ready
    }

    static func helperEnvironment(root: URL) -> [String: String] {
        var environment = LocalRuntime.childEnvironment
        environment["HF_HOME"] = root.appendingPathComponent("hugging-face").path
        environment["HF_ENDPOINT"] = "https://huggingface.co"
        environment["HF_HUB_OFFLINE"] = "0"
        environment["HF_HUB_DISABLE_IMPLICIT_TOKEN"] = "1"
        environment["HF_HUB_DISABLE_TELEMETRY"] = "1"
        environment["HF_HUB_DISABLE_PROGRESS_BARS"] = "1"
        environment["HF_HUB_DISABLE_XET"] = "1"
        environment["HF_HUB_DOWNLOAD_TIMEOUT"] = "45"
        return environment
    }

    private func run(_ arguments: [String]) async throws -> Event {
        let python = LocalRuntime.directory(.mlxAudio, root: root).appendingPathComponent("venv/bin/python")
        guard let helper, FileManager.default.isExecutableFile(atPath: python.path) else {
            throw ReadError("The MLX Audio model tools are missing.")
        }
        let child = Process()
        let pipe = Pipe()
        child.executableURL = python
        child.currentDirectoryURL = root
        child.arguments = ["-I", helper.path, root.appendingPathComponent("models").path] + arguments
        child.environment = Self.helperEnvironment(root: root)
        child.standardInput = FileHandle.nullDevice
        child.standardOutput = pipe
        child.standardError = pipe
        try child.run()
        process = child
        var response: Event?
        let timeout = Task {
            try await Task.sleep(for: .seconds(arguments.first == "download" ? 3600 : 60))
            if child.isRunning { child.terminate() }
        }
        defer {
            timeout.cancel()
            if child.isRunning { child.terminate() }
        }
        var lines = LocalInput.Line(limit: 4 * 1024 * 1024)
        for try await byte in pipe.fileHandleForReading.bytes {
            guard let line = try lines.append(byte) else { continue }
            guard let event = try? JSONDecoder().decode(Event.self, from: Data(line.utf8)) else { continue }
            if let progress = event.downloadProgress {
                downloadProgress = progress
            } else {
                response = event
            }
        }
        child.waitUntilExit()
        if cancelled { throw CancellationError() }
        guard child.terminationStatus == 0, let response else {
            if let issue = response?.issue { throw ReadError(issue.message) }
            throw Self.transferError(response?.error, fallback: "Could not manage the local model. \(response?.error ?? "")")
        }
        return response
    }
}
