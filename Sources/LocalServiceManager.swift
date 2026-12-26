import Foundation

/// Only children launched here receive lifetime commands. The service has the final say.
@MainActor
final class LocalServiceManager {
    enum State: Equatable {
        case idle, checking, starting, ready
        case failed(LocalizedStringResource)
    }

    private struct Endpoint: Hashable {
        let provider: LocalSpeechProvider
        let port: Int
        var unavailable: LocalSpeechError { .unavailable(provider.label, port) }
        var conflict: LocalSpeechError { .unexpectedService(provider.label, port) }
    }

    private(set) var state: State = .idle {
        didSet {
            updateChildren()
            onStateChange?(state)
        }
    }
    var onStateChange: ((State) -> Void)?
    var connection: LocalSpeechProvider.Connection {
        switch state {
        case .idle, .checking, .starting: .checking
        case .ready: .connected
        case .failed: if case .unexpectedService = failure { .unexpectedResponse } else { .unreachable }
        }
    }

    typealias Launch = (LocalSpeechProvider, Int, @escaping @MainActor () -> Void) throws -> Process
    enum Command: UInt8 { case keep = 104, idle = 105, manual = 109, quit = 113 } // h, i, m, q
    private let control: (Process, Command) -> Void
    private var retiring: Set<Endpoint> = []
    private var busy: Set<LocalSpeechProvider> = []
    private let probe: (LocalSpeechProvider, Int) async -> LocalSpeech.Health
    private let installed: (LocalSpeechProvider) -> Bool
    private let launch: Launch
    private let paired: (LocalSpeechProvider) -> Bool
    private let now: () -> TimeInterval
    private let sleep: (TimeInterval) async throws -> Void
    private var selected: Endpoint?
    private var automatic = false
    private var pending: Task<Void, Error>?
    private var children: [Endpoint: Process] = [:]
    private var failure: LocalSpeechError?
    private var wasReady = false
    private var recoveryUsed = false

    convenience init() {
        #if READTEXT_CHECKS
        // Only explicitly isolated integration checks contact a service. Never launch from a test.
        self.init(probe: { provider, port in
            guard LocalRuntime.isolatedRoot != nil, port == provider.defaultPort else { return .unreachable }
            return await LocalSpeech.health(provider, port: port)
        }, installed: { _ in false },
                  launch: { _, _, _ in throw LocalSpeechError.startFailed })
        #else
        self.init(probe: { await LocalSpeech.health($0, port: $1) },
                  installed: { LocalRuntime.isInstalled($0) }, launch: Self.start,
                  paired: { FileManager.default.fileExists(atPath: LocalRuntime.directory($0)
                      .appendingPathComponent("identity/pair.json").path) })
        #endif
    }

    init(probe: @escaping (LocalSpeechProvider, Int) async -> LocalSpeech.Health,
         installed: @escaping (LocalSpeechProvider) -> Bool, launch: @escaping Launch,
         paired: @escaping (LocalSpeechProvider) -> Bool = { _ in true },
         control: @escaping (Process, Command) -> Void = LocalServiceManager.send,
         now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         sleep: @escaping (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }) {
        self.probe = probe
        self.installed = installed
        self.launch = launch
        self.paired = paired
        self.control = control
        self.now = now
        self.sleep = sleep
    }

    func activate(_ provider: LocalSpeechProvider, port: Int, automatic: Bool, force: Bool = false) {
        let endpoint = Endpoint(provider: provider, port: port)
        guard !updating else { return }
        if endpoint == selected && self.automatic == automatic {
            guard force && pending == nil else { return }
        } else {
            pending?.cancel()
            selected = endpoint
            if automatic != self.automatic {
                // A manual handoff must survive even an unexpected closure of the control pipe.
                self.automatic = automatic
                retiring.removeAll()
                for process in children.values { control(process, automatic ? .keep : .manual) }
            }
            wasReady = false
            recoveryUsed = false
            failure = nil
        }
        prepare(endpoint)
    }

    func deactivate() {
        selected = nil
        pending?.cancel()
        pending = nil
        failure = nil
        state = .idle
    }

    func setBusy(_ providers: Set<LocalSpeechProvider>) {
        busy = providers
        updateChildren()
    }

    private func updateChildren() {
        guard automatic else { return }
        for (endpoint, process) in children {
            if selected == endpoint || busy.contains(endpoint.provider) {
                if retiring.remove(endpoint) != nil { control(process, .keep) }
            } else if selected == nil || state == .ready {
                if retiring.insert(endpoint).inserted { control(process, .idle) }
            }
        }
    }

    func shutdown() {
        if automatic {
            for process in children.values { control(process, .quit) }
        }
        children.removeAll()
        retiring.removeAll()
        deactivate()
    }

    private var updating = false

    var canUpdate: Bool {
        guard automatic, !updating, pending == nil, state == .ready,
              let selected, children[selected] != nil, !busy.contains(selected.provider) else { return false }
        return !children.keys.contains { $0.provider == selected.provider && $0 != selected }
    }

    func stopForUpdate() async throws {
        guard canUpdate, let selected, let child = children[selected] else { throw LocalSpeechError.startFailed }
        updating = true
        state = .checking
        control(child, .quit)
        // Shared services ignore quit. Only a confirmed exit allows replacing their files.
        for _ in 0..<50 {
            try await sleep(0.1)
            try Task.checkCancellation()
            if children[selected] == nil { return }
        }
        throw LocalSpeechError.startFailed
    }

    func finishUpdate() {
        guard updating else { return }
        updating = false
        if let selected, let process = children[selected] { control(process, .keep) }
        retry(afterInstallation: true)
    }

    var canRepair: Bool {
        guard automatic, pending == nil, let selected,
              !children.keys.contains(where: { $0.provider == selected.provider }) else { return false }
        if case .startFailed = failure { return true }
        return needsInstallation
    }

    var needsInstallation: Bool {
        if case .serviceSetup = failure { return true }
        return false
    }

    func retry(afterInstallation: Bool = false) {
        guard !updating, let selected, pending == nil else { return }
        wasReady = false
        recoveryUsed = false
        failure = nil
        prepare(selected, afterInstallation: afterInstallation)
    }

    /// Reuse the current preparation. Only an explicit retry can re-arm a failed startup.
    func ensure(_ provider: LocalSpeechProvider, port: Int, retry: Bool = false) async throws {
        try Task.checkCancellation()
        let endpoint = Endpoint(provider: provider, port: port)
        guard endpoint == selected else { throw CancellationError() }
        if pending == nil {
            if retry {
                self.retry()
            } else if state == .ready {
                return
            } else {
                // A manual repair can make a failed endpoint healthy. Re-probe without
                // rearming a failed launch or bypassing the recovery limit.
                prepare(endpoint)
            }
        }
        try await pending?.value
        try Task.checkCancellation()
        guard endpoint == selected, state == .ready else { throw CancellationError() }
    }

    /// A hot preflight failed before any text was sent. Never repeat a synthesis POST.
    func recover(_ provider: LocalSpeechProvider, port: Int) async throws {
        try Task.checkCancellation()
        let endpoint = Endpoint(provider: provider, port: port)
        guard endpoint == selected else { throw CancellationError() }
        if pending == nil && state == .ready { prepare(endpoint) }
        try await ensure(provider, port: port)
    }

    // Passive settings probes can discover a manually started service but must never start one.
    func observe(_ status: LocalSpeechProvider.Connection, provider: LocalSpeechProvider, port: Int) {
        let endpoint = Endpoint(provider: provider, port: port)
        guard !updating, endpoint == selected, pending == nil else { return }
        switch status {
        case .checking: break
        case .connected: ready()
        case .unexpectedResponse: fail(endpoint.conflict)
        case .unreachable: if failure == nil { fail(endpoint.unavailable) }
        }
    }

    private var canRecheck: Bool {
        if case .unavailable = failure { return true }
        return failure == nil
    }

    private func ready() {
        wasReady = true
        failure = nil
        if state != .ready { state = .ready }
    }

    private func fail(_ error: LocalSpeechError) {
        failure = error
        state = .failed(error.message)
    }

    private func prepare(_ endpoint: Endpoint, afterInstallation: Bool = false) {
        guard !updating else { return }
        let allowStart = automatic && canRecheck
        pending = Task {
            do {
                try Task.checkCancellation()
                try await connect(endpoint, allowStart: allowStart, afterInstallation: afterInstallation)
                try Task.checkCancellation()
                pending = nil
                ready()
            } catch {
                // A newer selection owns the UI and its own pending task.
                try Task.checkCancellation()
                pending = nil
                let reason = error as? LocalSpeechError ?? .startFailed
                fail(reason)
                throw reason
            }
        }
        state = .checking
    }

    private func connect(_ endpoint: Endpoint, allowStart: Bool, afterInstallation: Bool) async throws {
        let provider = endpoint.provider, port = endpoint.port
        guard (1...65_535).contains(port) else { throw endpoint.unavailable }
        var status = await probe(provider, port)
        if afterInstallation && allowStart {
            for delay in [0.25, 0.5] {
                guard status == .unreachable else { break }
                try Task.checkCancellation()
                try await sleep(delay)
                try Task.checkCancellation()
                status = await probe(provider, port)
            }
        }
        try Task.checkCancellation()
        switch status {
        case .connected: return
        case .unexpectedResponse: throw endpoint.conflict
        case .unreachable: throw failure ?? endpoint.unavailable
        case .refused: break
        }
        guard allowStart else { throw failure ?? endpoint.unavailable }
        if children[endpoint] == nil {
            guard !wasReady || !recoveryUsed else { throw LocalSpeechError.startFailed }
            guard installed(provider) else { throw LocalSpeechError.serviceSetup }
            if wasReady { recoveryUsed = true }
            children[endpoint] = try launch(provider, port) { [weak self] in
                guard let self else { return }
                self.children[endpoint] = nil
                self.retiring.remove(endpoint)
                if !self.updating && self.selected == endpoint && self.automatic && self.wasReady &&
                    self.pending == nil && self.canRecheck {
                    self.prepare(endpoint)
                }
            }
        }
        state = .starting
        let deadline = now() + 90
        var delay = 0.1
        while now() + delay < deadline {
            try await sleep(delay)
            try Task.checkCancellation()
            // Leave room for the health request's 3-second timeout and the brief refusal check.
            guard now() + 3.1 <= deadline else { break }
            // The first server publishes its pair before binding. A session created
            // earlier would have no pin even if TLS starts after publication.
            if children[endpoint] != nil && !paired(provider) {
                delay = min(delay * 2, 1)
                continue
            }
            let health = await probe(provider, port)
            try Task.checkCancellation()
            guard now() <= deadline else { break }
            // A competing launch can win the port just as our process exits.
            switch health {
            case .connected: return
            case .unexpectedResponse: throw endpoint.conflict
            case .unreachable, .refused:
                guard children[endpoint] != nil else { throw LocalSpeechError.startFailed }
            }
            delay = min(delay * 2, 1)
        }
        throw LocalSpeechError.startupTimeout
    }

    nonisolated private static func send(_ process: Process, _ command: Command) {
        guard let pipe = process.standardInput as? Pipe else { return }
        // The child may already be gone. Never signal a PID or wait on the app's main thread.
        var byte = command.rawValue
        _ = Darwin.write(pipe.fileHandleForWriting.fileDescriptor, &byte, 1)
    }

    private static func start(_ provider: LocalSpeechProvider, port: Int,
                              exited: @escaping @MainActor () -> Void) throws -> Process {
        guard let launcher = Bundle.main.url(forResource: "read-text-local", withExtension: "sh",
                                              subdirectory: "LocalSpeech") else { throw LocalSpeechError.startFailed }
        let process = Process()
        process.executableURL = URL(filePath: "/bin/zsh")
        process.arguments = ["-f", launcher.path, "start", provider.launcherArgument, String(port)]
        var environment = LocalRuntime.childEnvironment
        environment["READTEXT_CONTROL_OWNER"] = LocalTrust.clientID
        environment["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin"
        if let root = LocalRuntime.isolatedRoot { environment["READTEXT_LOCAL_ROOT"] = root.path }
        process.environment = environment
        let pipe = Pipe()
        let fd = pipe.fileHandleForWriting.fileDescriptor
        guard fcntl(fd, F_SETNOSIGPIPE, 1) != -1,
              fcntl(fd, F_SETFL, O_NONBLOCK) != -1 else { throw LocalSpeechError.startFailed }
        process.standardInput = pipe
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { _ in Task { @MainActor in exited() } }
        try process.run()
        return process
    }
}
