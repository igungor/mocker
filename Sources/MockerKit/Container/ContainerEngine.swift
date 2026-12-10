import Foundation

/// Manages container lifecycle by delegating to Apple's `container` CLI.
/// Image operations use Containerization.ImageStore directly.
/// Container lifecycle uses `container` CLI subprocess (which has the required
/// com.apple.security.virtualization entitlement via its own signing).
///
/// Note: Direct `LinuxContainer`/`ContainerManager` integration was attempted but requires
/// a vminit image that matches the open-source framework version (0.26.x). Apple's public
/// container CLI uses vminit:0.1.0 which is incompatible with the main branch framework.
/// See PROGRESS.md for details.
public actor ContainerEngine {
    private let config: MockerConfig
    private let store: ContainerStore
    private let portProxy: PortProxy
    private let networkManager: NetworkManager

    private static let containerCLI = CLIResolver.resolve()

    public init(config: MockerConfig = MockerConfig()) throws {
        self.config = config
        self.store = try ContainerStore(path: config.containersPath)
        self.portProxy = PortProxy(proxiesDir: config.proxiesPath)
        self.networkManager = try NetworkManager(config: config)
    }

    static func resolveContainerCLI(
        fileManager: FileManager = .default,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String {
        CLIResolver.resolve(fileManager: fileManager, environment: environment)
    }

    // MARK: - Create (without starting)

    public func create(_ containerConfig: ContainerConfig) async throws -> ContainerInfo {
        // Apple's container CLI does not support create-without-start.
        throw MockerError.operationFailed(
            "container create is not supported by Apple Containerization runtime. Use 'mocker run' instead."
        )
    }

    // MARK: - Run

    /// - Parameter runtimeImage: the name to hand the runtime when it differs from the
    ///   image the container records, e.g. a stored name for an image given by its ID.
    public func run(_ requested: ContainerConfig, runtimeImage: String? = nil) async throws -> ContainerInfo {
        let containerConfig = try Self.assigningHostPorts(requested)
        try Self.createMissingBindSources(containerConfig)
        let name = containerConfig.name ?? generateName()

        // Check for name conflicts in our store
        if let existing = try await store.findByName(name) {
            throw MockerError.containerAlreadyExists(existing.name)
        }

        var runtimeConfig = containerConfig
        if let runtimeImage {
            runtimeConfig.image = runtimeImage
        }
        let hostsFile = try await prepareHostsMount(for: &runtimeConfig, name: name)
        let args = Self.buildRunArguments(name: name, config: runtimeConfig)

        let (output, exitCode): (String, Int32)
        do {
            (output, exitCode) = try await runCLI(args)
        } catch {
            if hostsFile != nil { removeContainerHostsFile(name: name) }
            throw error
        }

        guard exitCode == 0 else {
            if hostsFile != nil { removeContainerHostsFile(name: name) }
            let msg = Self.runtimeError(output)
            throw MockerError.operationFailed(msg.isEmpty ? "container run failed" : msg)
        }

        // output is the container ID/name
        let assignedID = output.trimmingCharacters(in: .whitespacesAndNewlines)

        // Fetch real state from the container CLI
        let info = try await fetchContainerInfo(id: assignedID, name: name, config: containerConfig)
        try await store.save(info)

        // Ports are now published natively by the container runtime (see
        // buildRunArguments). The legacy user-space PortProxy is no longer started;
        // portProxy.stop() is still invoked on stop/remove to clean up any proxies
        // left behind by an older mocker version.

        return info
    }

    public func runRemoved(_ requested: ContainerConfig) async throws -> (error: String, exitCode: Int32) {
        var containerConfig = requested
        containerConfig.rm = true
        let name = containerConfig.name ?? generateName()

        var runtimeConfig = containerConfig
        let hostsFile = try await prepareHostsMount(for: &runtimeConfig, name: name)
        defer {
            if hostsFile != nil { removeContainerHostsFile(name: name) }
        }

        let args = Self.buildRunArguments(name: name, config: runtimeConfig, attached: true)
        let (output, exitCode) = try await runCLI(args)
        return (Self.runtimeError(output), exitCode)
    }

    /// The runtime's error from `container run` or `create` output, without the progress
    /// lines (`[1/6] Fetching image [0s]`) it prints to the same stream, and without its
    /// own `Error: ` prefix, which mocker adds again.
    static func runtimeError(_ output: String) -> String {
        output.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && $0.range(of: #"^\[\d+/\d+\]"#, options: .regularExpression) == nil }
            .map { $0.hasPrefix("Error: ") ? String($0.dropFirst("Error: ".count)) : $0 }
            .joined(separator: "\n")
    }

    /// Create the host folder of each bind mount that doesn't exist yet, as Docker does
    /// for `-v` and compose's short syntax. The runtime refuses a missing source.
    static func createMissingBindSources(_ config: ContainerConfig) throws {
        for volume in config.volumes where volume.source.hasPrefix("/") {
            guard !FileManager.default.fileExists(atPath: volume.source) else { continue }
            try FileManager.default.createDirectory(atPath: volume.source, withIntermediateDirectories: true)
        }
    }

    /// `requested` with a free host port for each mapping that left it to the runtime
    /// (`-p 80`, `127.0.0.1::80`). Apple's runtime needs an explicit one, so the OS picks
    /// it here, and the container keeps it like any other port.
    static func assigningHostPorts(_ requested: ContainerConfig) throws -> ContainerConfig {
        var config = requested
        config.ports = try requested.ports.map { mapping in
            guard mapping.hostPort == 0 else { return mapping }
            var assigned = mapping
            assigned.hostPort = try freeHostPort(mapping.portProtocol)
            return assigned
        }
        return config
    }

    /// A port nothing on the host is bound to: bind to port 0 on every address and
    /// read back the one the OS chose.
    static func freeHostPort(_ portProtocol: PortProtocol) throws -> UInt16 {
        let fd = socket(AF_INET, portProtocol == .udp ? SOCK_DGRAM : SOCK_STREAM, 0)
        guard fd >= 0 else { throw MockerError.operationFailed("no free host port: socket failed") }
        defer { close(fd) }

        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = INADDR_ANY
        address.sin_port = 0
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)

        let bound = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { generic in
                bind(fd, generic, length) == 0 && getsockname(fd, generic, &length) == 0
            }
        }
        guard bound else { throw MockerError.operationFailed("no free host port: bind failed") }
        return UInt16(bigEndian: address.sin_port)
    }

    /// - Parameter subcommand: `run`, or `create` for a container that is started later.
    /// Run a container until it exits and return its exit code, which the runtime
    /// doesn't report otherwise: the container is created first, so it is stored like
    /// any other, then `container start --attach` exits with the container's own code.
    /// - Parameter onStart: called once the container is running, e.g. to write
    ///   hostnames into it. A container that exits before it is seen running skips it.
    public func runToCompletion(
        _ requested: ContainerConfig,
        onStart: @escaping @Sendable (ContainerInfo) async -> Void = { _ in }
    ) async throws -> Int32 {
        let containerConfig = try Self.assigningHostPorts(requested)
        try Self.createMissingBindSources(containerConfig)
        let name = containerConfig.name ?? generateName()
        if let existing = try await store.findByName(name) {
            throw MockerError.containerAlreadyExists(existing.name)
        }

        var runtimeConfig = containerConfig
        let hostsFile = try await prepareHostsMount(for: &runtimeConfig, name: name)

        let (output, createCode): (String, Int32)
        do {
            (output, createCode) = try await runCLI(Self.buildRunArguments(name: name, config: runtimeConfig, subcommand: "create"))
        } catch {
            if hostsFile != nil { removeContainerHostsFile(name: name) }
            throw error
        }
        guard createCode == 0 else {
            if hostsFile != nil { removeContainerHostsFile(name: name) }
            let msg = Self.runtimeError(output)
            throw MockerError.operationFailed(msg.isEmpty ? "container create failed" : msg)
        }
        try await store.save(try await fetchContainerInfo(id: name, name: name, config: containerConfig))

        // `start --attach` blocks until the container exits, so watch for it to come
        // up alongside.
        let exitCode = try await withThrowingTaskGroup(of: Int32?.self) { group in
            group.addTask { try await self.runCLI(["start", "--attach", name]).1 }
            group.addTask {
                while !Task.isCancelled {
                    if let info = try? await self.fetchContainerInfo(id: name, name: name, config: containerConfig),
                       info.state == .running, !info.networkAddress.isEmpty {
                        await onStart(info)
                        return nil
                    }
                    try? await Task.sleep(for: .milliseconds(100))
                }
                return nil
            }

            var exitCode: Int32 = 0
            for try await result in group {
                guard let code = result else { continue }
                exitCode = code
                group.cancelAll()
            }
            return exitCode
        }

        if var finished = try? await fetchContainerInfo(id: name, name: name, config: containerConfig) {
            finished.exitCode = exitCode
            try await store.save(finished)
        }
        if containerConfig.rm, hostsFile != nil {
            removeContainerHostsFile(name: name)
        }
        return exitCode
    }

    /// Run a container in the foreground, as `docker run` without `-d` does: its output
    /// goes straight to mocker's, and mocker waits for it to exit. A detached run plus
    /// one `logs` call cut long output short, lost the exit code, and failed with
    /// `--rm`, since the runtime had removed the container by the time logs were read.
    /// - Parameter forwardSignals: send the SIGINT, SIGTERM and SIGHUP mocker gets to the
    ///   container, as Docker's `--sig-proxy` does. When false, they detach from the
    ///   container and leave it running.
    /// - Parameter runtimeImage: the name to hand the runtime, as in `run`.
    /// - Returns: the container's exit code.
    public func runAttached(
        _ requested: ContainerConfig,
        runtimeImage: String? = nil,
        forwardSignals: Bool = true
    ) async throws -> Int32 {
        let containerConfig = try Self.assigningHostPorts(requested)
        try Self.createMissingBindSources(containerConfig)
        let name = containerConfig.name ?? generateName()
        if let existing = try await store.findByName(name) {
            throw MockerError.containerAlreadyExists(existing.name)
        }

        // Stored before it starts so that `mocker ps` lists it while it runs; listing
        // takes its state from the runtime.
        try await store.save(ContainerInfo(
            id: name,
            name: name,
            image: containerConfig.image,
            state: .created,
            status: ContainerState.created.displayString,
            created: Date(),
            ports: containerConfig.ports,
            labels: containerConfig.labels,
            command: containerConfig.command.joined(separator: " ")
        ))

        // A non-interactive run gets its own process group, so Ctrl-C reaches only
        // mocker: the runtime's own forwarding fails (apple/container#1941) and prints an
        // error instead. An interactive one needs the terminal, so it stays in mocker's.
        let interactive = containerConfig.interactive
        var runtimeConfig = containerConfig
        if let runtimeImage {
            runtimeConfig.image = runtimeImage
        }
        let hostsFile: URL?
        do {
            hostsFile = try await prepareHostsMount(for: &runtimeConfig, name: name)
        } catch {
            try? await store.delete(name)
            throw error
        }
        let pid: pid_t
        do {
            pid = try AttachedProcess.spawn(
                Self.containerCLI,
                Self.buildRunArguments(name: name, config: runtimeConfig, attached: true),
                ownProcessGroup: !interactive,
                inheritStdin: interactive
            )
        } catch {
            if hostsFile != nil { removeContainerHostsFile(name: name) }
            try? await store.delete(name)
            throw error
        }

        let cli = Self.containerCLI
        let relay = SignalRelay { signal in
            if forwardSignals {
                AttachedProcess.runQuietly(cli, ["kill", "--signal", SignalRelay.name(of: signal), name])
            } else {
                kill(pid, SIGKILL)
                exit(128 + signal)
            }
        }
        let exitCode = await AttachedProcess.wait(pid)
        relay.cancel()

        // Not there when the runtime removed it (`--rm`) or never created it.
        if !containerConfig.rm, var finished = await inspectRuntime(name: name, config: containerConfig) {
            finished.exitCode = exitCode
            try await store.save(finished)
        } else {
            if hostsFile != nil { removeContainerHostsFile(name: name) }
            try await store.delete(name)
        }
        return exitCode
    }

    static func containerHostsFile(dataRoot: String, name: String) -> URL {
        URL(fileURLWithPath: dataRoot)
            .appendingPathComponent("hosts", isDirectory: true)
            .appendingPathComponent("_containers", isDirectory: true)
            .appendingPathComponent(name, isDirectory: true)
            .appendingPathComponent("hosts")
    }

    static func attachingHostsFile(
        _ config: ContainerConfig,
        name: String,
        dataRoot: String,
        gateway: String?
    ) throws -> (config: ContainerConfig, hostsFile: URL?) {
        guard !HostsFile.hasCustomHostsMount(config.volumes) else {
            return (config, nil)
        }

        let entries = try HostsFile.resolveEntries(addHost: config.addHost, gateway: gateway)
        guard !entries.isEmpty else {
            return (config, nil)
        }

        let file = containerHostsFile(dataRoot: dataRoot, name: name)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try HostsFile.render(entries: entries).write(to: file, atomically: true, encoding: .utf8)

        var updated = config
        updated.volumes.append(VolumeMount(source: file.path, destination: "/etc/hosts"))
        return (updated, file)
    }

    private func prepareHostsMount(for runtimeConfig: inout ContainerConfig, name: String) async throws -> URL? {
        guard !HostsFile.hasCustomHostsMount(runtimeConfig.volumes) else {
            return nil
        }

        let gateway = await networkManager.gateway(for: runtimeConfig.network)
        let (updated, file) = try Self.attachingHostsFile(
            runtimeConfig,
            name: name,
            dataRoot: config.dataRoot,
            gateway: gateway
        )
        runtimeConfig = updated
        return file
    }

    private func removeContainerHostsFile(name: String) {
        let dir = Self.containerHostsFile(dataRoot: config.dataRoot, name: name).deletingLastPathComponent()
        try? FileManager.default.removeItem(at: dir)
    }

    /// - Parameter attached: for `run`, stay attached until the container exits, without
    ///   the runtime's progress output, instead of detaching.
    static func buildRunArguments(
        name: String,
        config containerConfig: ContainerConfig,
        subcommand: String = "run",
        attached: Bool = false
    ) -> [String] {
        var args = [subcommand]

        args += ["--name", name]

        for env in containerConfig.environment {
            args += ["-e", "\(env.key)=\(env.value)"]
        }

        for vol in containerConfig.volumes {
            if !vol.source.isEmpty {
                args += ["-v", "\(vol.source):\(vol.destination)\(vol.readOnly ? ":ro" : "")"]
            }
        }

        // Publish ports natively via the container runtime. Apple's `container run`
        // supports `-p [host-ip:]host-port:container-port[/protocol]` and wires
        // host-reachable forwarding through vmnet — this is what actually makes
        // published ports reachable, for both `mocker run -p` and `compose up`.
        for port in containerConfig.ports {
            let hostPrefix = port.hostIp.map { "\($0):" } ?? ""
            args += ["-p", "\(hostPrefix)\(port.hostPort):\(port.containerPort)/\(port.portProtocol.rawValue)"]
        }

        if let workingDir = containerConfig.workingDir, !workingDir.isEmpty {
            args += ["-w", workingDir]
        }

        if let user = containerConfig.user, !user.isEmpty {
            args += ["--user", user]
        }

        if let entrypoint = containerConfig.entrypoint, !entrypoint.isEmpty {
            args += ["--entrypoint", entrypoint]
        }

        for d in containerConfig.dns {
            args += ["--dns", d]
        }

        // Apple CLI supported flags
        if let hostname = containerConfig.hostname, !hostname.isEmpty {
            // Note: Apple CLI uses --name for hostname — we pass a separate --name above
            // hostname is stored in metadata only; Apple CLI doesn't have a --hostname flag
        }

        for label in containerConfig.labels {
            args += ["-l", "\(label.key)=\(label.value)"]
        }

        if let cidfile = containerConfig.cidfile, !cidfile.isEmpty {
            args += ["--cidfile", cidfile]
        }

        if containerConfig.interactive { args.append("-i") }
        if containerConfig.tty { args.append("-t") }

        if let cpus = containerConfig.cpus, let cpuCount = Self.sanitizeCpuCount(cpus) {
            args += ["-c", cpuCount]
        }

        if let memory = containerConfig.memory, let normalized = Self.sanitizeMemory(memory) {
            args += ["-m", normalized]
        }

        for t in containerConfig.tmpfs {
            args += ["--tmpfs", t]
        }

        if containerConfig.rm { args.append("--rm") }

        for dnsSearch in containerConfig.dnsSearch {
            args += ["--dns-search", dnsSearch]
        }

        for dnsOpt in containerConfig.dnsOption {
            args += ["--dns-option", dnsOpt]
        }

        if let platform = containerConfig.platform, !platform.isEmpty {
            let parts = platform.split(separator: "/")
            if parts.count >= 1 { args += ["--os", String(parts[0])] }
            if parts.count >= 2 { args += ["--arch", String(parts[1])] }
        }

        if containerConfig.virtualization {
            args.append("--virtualization")
        }

        // `network` was carried on the config but never emitted, so a compose service's
        // `networks:` had no effect on the container at all.
        if let network = containerConfig.network, !network.isEmpty {
            args += ["--network", network]
        }

        if let kernel = containerConfig.kernel, !kernel.isEmpty {
            args += ["--kernel", kernel]
        }

        // A detached `run`'s output is read as the new container's ID, so `run` only
        // stays attached when asked to (see `runAttached`).
        if subcommand == "run" {
            args += attached ? ["--progress", "none"] : ["-d"]
        }

        args.append(containerConfig.image)
        args += containerConfig.command
        return args
    }

    /// Convert a Docker Compose `cpus` value (fractional or integer string) to an
    /// integer CPU count suitable for Apple's `container` CLI `-c` flag.
    /// Returns `nil` when the value rounds to < 1 (container CLI requires ≥ 1).
    static func sanitizeCpuCount(_ cpus: String) -> String? {
        guard let value = Double(cpus) else { return nil }
        let count = Int(ceil(value))
        return count >= 1 ? String(count) : nil
    }

    /// Normalize a Docker-style memory value (e.g. `512m`, `3g`, `1.5G`, plain bytes)
    /// into the form Apple's `container` CLI accepts for `-m/--memory`: an integer
    /// amount with an optional uppercase `K`/`M`/`G`/`T`/`P` suffix (1 MiByte
    /// granularity). Apple's parser only documents the uppercase suffixes, so a
    /// lowercase Docker-style value (which mocker's own `--help` text advertises,
    /// e.g. "512m, 1g") risked being silently rejected/ignored by the underlying
    /// runtime, defaulting the VM back to its built-in 1 GiB size. See #62.
    /// Returns `nil` (dropping the flag) only for genuinely unparsable input.
    static func sanitizeMemory(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }

        let suffixes: Set<Character> = ["b", "B", "k", "K", "m", "M", "g", "G", "t", "T", "p", "P"]
        guard let last = trimmed.last else { return nil }

        if suffixes.contains(last) {
            let numberPart = trimmed.dropLast()
            guard !numberPart.isEmpty, Double(numberPart) != nil else { return nil }
            // Docker allows a trailing "b" (bytes) which Apple's CLI doesn't document;
            // drop it since bytes are the implicit unit when no suffix is given.
            let upper = last.uppercased()
            if upper == "B" {
                return String(numberPart)
            }
            return "\(numberPart)\(upper)"
        }

        // No suffix: must be a plain byte count.
        guard Double(trimmed) != nil else { return nil }
        return trimmed
    }

    // MARK: - List

    public func list(all: Bool = false) async throws -> [ContainerInfo] {
        let running = try await syncWithRuntime()

        var containers = try await store.listAll()
        if let running {
            for i in containers.indices {
                containers[i] = try await reconcile(containers[i], liveIDs: running)
            }
        }

        if all {
            return containers
        }
        return containers.filter { $0.state.isActive }
    }

    // MARK: - Stop

    /// The runtime's own default stop timeout, in seconds.
    static let defaultStopTimeout = 5

    /// - Parameter timeout: seconds to wait for the container to exit before it is
    ///   killed. `compose stop`/`down` pass their `--timeout` here; it used to be parsed
    ///   and dropped, leaving every teardown on the runtime's own default.
    public func stop(_ identifier: String, timeout: Int? = nil) async throws -> ContainerInfo {
        let container = try await resolve(identifier)
        guard container.state == .running else {
            throw MockerError.containerNotRunning(identifier)
        }

        let name = container.name
        let timeout = timeout ?? Self.defaultStopTimeout
        let signal = timeout > 0 ? await inspectEntry(name).flatMap(Self.stopSignal(inspect:)) : nil

        let stopped = try await Self.stopWithKill(
            signal: signal ?? "SIGTERM",
            timeout: .seconds(timeout),
            kill: { signal in try await self.runCLI(["kill", "--signal", signal, name]).1 == 0 },
            isRunning: { await self.isRunningInRuntime(name) }
        )
        guard stopped else {
            throw MockerError.operationFailed("failed to stop container \(name)")
        }

        await portProxy.stop(containerID: container.id)

        var updated = container
        updated.state = .exited
        updated.status = ContainerState.exited.displayString
        try await store.save(updated)
        return updated
    }

    /// Uses `container kill` because `container stop` can stall 3s past the container's exit:
    /// the runtime waits on the process twice, and each wait needs both output streams
    /// closed, so when each sees only one, both wait out the runtime's 3s limit.
    static func stopWithKill(
        signal: String,
        timeout: Duration,
        pollInterval: Duration = .milliseconds(50),
        kill: @Sendable (String) async throws -> Bool,
        isRunning: @Sendable () async -> Bool
    ) async throws -> Bool {
        if timeout > .zero, try await kill(signal) {
            let deadline = ContinuousClock.now + timeout
            while ContinuousClock.now < deadline {
                guard await isRunning() else { return true }
                try await Task.sleep(for: pollInterval)
            }
        }

        // SIGKILL also fails on a container that has exited since.
        if try await kill("SIGKILL") { return true }
        return !(await isRunning())
    }

    private func isRunningInRuntime(_ name: String) async -> Bool {
        guard let entry = await inspectEntry(name) else { return true }
        return Self.isRunning(inspect: entry)
    }

    static func isRunning(inspect entry: [String: Any]) -> Bool {
        (entry["status"] as? [String: Any])?["state"] as? String != "stopped"
    }

    static func stopSignal(inspect entry: [String: Any]) -> String? {
        (entry["configuration"] as? [String: Any])?["stopSignal"] as? String
    }

    // MARK: - Remove

    public func remove(_ identifier: String, force: Bool = false) async throws -> ContainerInfo {
        let container = try await resolve(identifier)

        let isLiveRunning = container.state == .running

        if isLiveRunning && !force {
            throw MockerError.operationFailed(
                "You cannot remove a running container \(container.id). Stop the container before attempting removal or use -f"
            )
        }

        // SIGKILL, as Docker's `rm -f` sends, and without `container stop`'s stall.
        if isLiveRunning {
            _ = try? await runCLI(["kill", container.name])
        }

        await portProxy.stop(containerID: container.id)

        try await Self.deleteInRuntime(container.name, force: force, run: { try await self.runCLI($0) })
        try await store.delete(container.id)
        removeContainerHostsFile(name: container.name)
        return container
    }

    /// The runtime refuses a plain `delete` of a running container. `--force` kills it first.
    static func deleteInRuntime(
        _ name: String,
        force: Bool,
        run: @Sendable ([String]) async throws -> (String, Int32)
    ) async throws {
        let (output, exitCode) = try await run(force ? ["delete", "--force", name] : ["delete", name])
        guard exitCode != 0, !output.contains("notFound:") else { return }

        let message = runtimeError(output)
        throw MockerError.operationFailed(
            message.isEmpty ? "failed to remove container \(name)" : "failed to remove container \(name): \(message)")
    }

    // MARK: - Logs

    public func logs(_ identifier: String, follow: Bool = false, tail: Int? = nil) async throws -> [String] {
        let container = try await resolve(identifier)
        let (output, _) = try await runCLI(Self.logsArguments(name: container.name, follow: follow, tail: tail))
        return output.components(separatedBy: "\n").filter { !$0.isEmpty }
    }

    /// Pass each log line to `onLine` as the runtime prints it, until the log ends:
    /// at once without `follow`, and with it when the container stops or the task
    /// is cancelled.
    public func streamLogs(
        _ identifier: String,
        follow: Bool = false,
        tail: Int? = nil,
        onLine: @escaping @Sendable (String) -> Void
    ) async throws {
        let container = try await resolve(identifier)
        try await Self.streamLines(
            executable: Self.containerCLI,
            arguments: Self.logsArguments(name: container.name, follow: follow, tail: tail),
            onLine: onLine
        )
    }

    /// Run `executable` and pass each line of its output to `onLine` as it comes,
    /// instead of once the process exits.
    static func streamLines(
        executable: String,
        arguments: [String],
        onLine: @escaping @Sendable (String) -> Void
    ) async throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe

        try process.run()
        let pid = process.processIdentifier
        StreamedProcesses.add(pid)
        defer { StreamedProcesses.remove(pid) }

        try await withTaskCancellationHandler {
            for try await line in pipe.fileHandleForReading.bytes.lines {
                onLine(line)
            }
        } onCancel: {
            kill(pid, SIGTERM)
        }
        process.waitUntilExit()
    }

    /// `container logs` arguments. `tail` is the number of lines from the end, as
    /// Docker's `--tail`, and nil for all of them.
    static func logsArguments(name: String, follow: Bool, tail: Int?) -> [String] {
        var args = ["logs", name]
        if follow { args.append("-f") }
        if let tail { args += ["-n", String(tail)] }
        return args
    }

    /// Docker's `--tail` value: a number of lines, or `all`.
    public static func tailLines(_ value: String?) throws -> Int? {
        guard let value, value != "all" else { return nil }
        guard let lines = Int(value), lines >= 0 else {
            throw MockerError.operationFailed("invalid --tail value \"\(value)\": a number of lines or \"all\"")
        }
        return lines
    }

    // MARK: - Exec

    public func exec(_ identifier: String, command: [String], interactive: Bool = false, tty: Bool = false) async throws {
        let container = try await resolve(identifier)
        guard container.state == .running else {
            throw MockerError.containerNotRunning(identifier)
        }

        var args = ["exec"]
        if interactive { args.append("-i") }
        if tty { args.append("-t") }
        args.append(container.name)
        args += command

        let (output, exitCode) = try await runCLI(args)
        if !output.isEmpty { print(output) }
        if exitCode != 0 {
            throw MockerError.operationFailed("exec failed with exit code \(exitCode)")
        }
    }

    // MARK: - Inspect

    public func inspect(_ identifier: String) async throws -> ContainerInfo {
        try await resolve(identifier)
    }

    // MARK: - Stats

    public func stats(containerIDs: [String]) async throws -> [(ContainerInfo, ContainerStats)] {
        let containers: [ContainerInfo]
        if containerIDs.isEmpty {
            containers = try await list(all: false)
        } else {
            var resolved: [ContainerInfo] = []
            for id in containerIDs { try await resolved.append(resolve(id)) }
            containers = resolved
        }
        var results: [(ContainerInfo, ContainerStats)] = []
        for c in containers {
            let s = await fetchContainerStats(c)
            results.append((c, s))
        }
        return results
    }

    private func fetchContainerStats(_ container: ContainerInfo) async -> ContainerStats {
        // Single ps call with full command line
        guard let (psOut, _) = try? await runProcess("/bin/ps", ["ax", "-o", "pid,pcpu,rss,command"]) else {
            return ContainerStats()
        }

        struct VMProc { var pid: Int32; var cpu: Double; var rss: UInt64 }
        var thisRuntimePID: Int32? = nil
        var allRuntimePIDs: [Int32] = []
        var allVMProcs: [VMProc] = []

        for line in psOut.components(separatedBy: "\n") {
            let parts = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
            guard parts.count >= 4, let pid = Int32(parts[0]) else { continue }
            let cpu = Double(parts[1]) ?? 0
            let rss = (UInt64(parts[2]) ?? 0) * 1024
            let cmd = parts[3...].joined(separator: " ")

            if cmd.contains("container-runtime-linux") {
                allRuntimePIDs.append(pid)
                if cmd.contains("--uuid \(container.name)") { thisRuntimePID = pid }
            } else if cmd.contains("Virtualization.VirtualMachine") {
                allVMProcs.append(VMProc(pid: pid, cpu: cpu, rss: rss))
            }
        }

        guard let runtimePID = thisRuntimePID else { return ContainerStats() }

        // Match runtimes → VMs by sorted PID position.
        // VMs are XPC services (PPID=1) so we can't use parent PID.
        // Instead: sort both by PID, filter VMs with PID > min(runtime PID),
        // then pair by index (1st runtime ↔ 1st VM, etc.)
        let sortedRuntimes = allRuntimePIDs.sorted()
        let minRuntime = sortedRuntimes.min() ?? 0
        let sortedVMs = allVMProcs.filter { $0.pid > minRuntime }.sorted { $0.pid < $1.pid }

        guard let runtimeIndex = sortedRuntimes.firstIndex(of: runtimePID),
              runtimeIndex < sortedVMs.count else { return ContainerStats() }

        let vm = sortedVMs[runtimeIndex]

        // Memory limit from container inspect
        var memLimit: UInt64 = 1_073_741_824 // 1 GB default
        if let (inspectOut, _) = try? await runCLI(["inspect", container.name]),
           let data = inspectOut.data(using: .utf8),
           let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]],
           let first = arr.first,
           let cfg = first["configuration"] as? [String: Any],
           let resources = cfg["resources"] as? [String: Any],
           let mem = resources["memoryInBytes"] as? Int {
            memLimit = UInt64(mem)
        }

        return ContainerStats(cpuPercent: vm.cpu, memUsage: vm.rss, memLimit: memLimit)
    }

    @discardableResult
    private func runProcess(_ path: String, _ arguments: [String]) async throws -> (String, Int32) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()
        try process.run()
        // Read on a background thread to drain the pipe continuously,
        // preventing pipe-buffer deadlock with large output.
        return await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                let out = String(data: data, encoding: .utf8) ?? ""
                continuation.resume(returning: (out, process.terminationStatus))
            }
        }
    }

    // MARK: - Rename

    public func rename(_ identifier: String, to newName: String) async throws {
        // Apple Containerization does not support container rename
        throw MockerError.operationFailed(
            "container rename is not supported by Apple Containerization runtime"
        )
    }

    // MARK: - Copy

    public func copyFromContainer(_ identifier: String, path: String) async throws -> Data {
        let container = try await resolve(identifier)
        let (output, exitCode) = try await runCLI(["exec", container.name, "cat", path])
        guard exitCode == 0 else {
            throw MockerError.operationFailed("failed to read \(path) from container \(identifier)")
        }
        return Data(output.utf8)
    }

    public func copyToContainer(_ identifier: String, path: String, data: Data) async throws {
        let container = try await resolve(identifier)
        // Write data via stdin pipe to tee — avoids shell interpolation (injection-safe)
        let content = String(data: data, encoding: .utf8) ?? ""
        let process = Process()
        process.executableURL = URL(fileURLWithPath: Self.containerCLI)
        process.arguments = ["exec", "-i", container.name, "tee", "--", path]
        let inputPipe = Pipe()
        process.standardInput = inputPipe
        // Discard tee stdout (it echoes input) — use /dev/null to avoid pipe-buffer hang
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        inputPipe.fileHandleForWriting.write(Data(content.utf8))
        inputPipe.fileHandleForWriting.closeFile()
        // Use async-safe termination handler instead of blocking waitUntilExit
        let exitCode = await withCheckedContinuation { (continuation: CheckedContinuation<Int32, Never>) in
            process.terminationHandler = { p in
                continuation.resume(returning: p.terminationStatus)
            }
        }
        guard exitCode == 0 else {
            throw MockerError.operationFailed("failed to write to \(path) in container \(identifier)")
        }
    }

    // MARK: - Top

    public func top(_ identifier: String, psArgs: [String] = ["-ef"]) async throws -> String {
        let container = try await resolve(identifier)
        guard container.state == .running else {
            throw MockerError.containerNotRunning(identifier)
        }
        var args = ["exec", container.name, "ps"]
        args += psArgs
        let (output, _) = try await runCLI(args)
        return output
    }

    // MARK: - Diff

    public func diff(_ identifier: String) async throws -> [String] {
        let container = try await resolve(identifier)
        // Use exec to find modified files - simplified implementation
        let (output, _) = try await runCLI(["exec", container.name, "find", "/", "-newer", "/proc", "-not", "-path", "/proc/*", "-not", "-path", "/sys/*"])
        return output.components(separatedBy: "\n")
            .filter { !$0.isEmpty }
            .map { "C \($0)" }
    }

    // MARK: - Pause / Unpause

    public func pause(_ identifier: String) async throws {
        _ = try await resolve(identifier)
        // Apple Containerization does not support pause/unpause
        throw MockerError.operationFailed(
            "container pause is not supported by Apple Containerization runtime"
        )
    }

    public func unpause(_ identifier: String) async throws {
        _ = try await resolve(identifier)
        // Apple Containerization does not support pause/unpause
        throw MockerError.operationFailed(
            "container unpause is not supported by Apple Containerization runtime"
        )
    }

    // MARK: - Start (stopped container)

    public func start(_ identifier: String) async throws -> ContainerInfo {
        let container = try await resolve(identifier)

        // No shortcut on an already running container: the runtime's start is idempotent,
        // and asking it is what surfaces an unreachable runtime instead of a silent success.
        let (_, exitCode) = try await runCLI(["start", container.name])
        guard exitCode == 0 else {
            throw MockerError.operationFailed("failed to start container \(container.name)")
        }

        var updated = container
        updated.state = .running
        updated.status = "Up"
        try await store.save(updated)
        return updated
    }

    // MARK: - Private Helpers

    /// The stored state only records what mocker last did, so it goes stale when the
    /// runtime restarts or a container exits on its own. Every command resolves through
    /// here, so each one acts on the runtime's view instead of that record.
    private func resolve(_ identifier: String) async throws -> ContainerInfo {
        var found = try await store.findByName(identifier)
        if found == nil { found = try await store.findByIDPrefix(identifier) }
        guard let container = found else { throw MockerError.containerNotFound(identifier) }
        guard let liveIDs = await liveIDs() else { return container }
        return try await reconcile(container, liveIDs: liveIDs)
    }

    /// Bring the store in line with the runtime, from one `container ls`:
    /// - Record the compose containers the runtime has but the store doesn't. A compose
    ///   `up` stopped with Ctrl-C leaves them: the runtime still starts every container
    ///   it was asked for, but mocker exits before it saves them. Docker Compose finds a
    ///   project's containers by their labels, so its `down` removes them and its `up`
    ///   reuses them. With a record, mocker's do too.
    /// - Take each container's address from the runtime. The one saved right after
    ///   `container run` is empty when the runtime hadn't attached the network yet, as
    ///   happens under load, and a container without one is left out of the others'
    ///   hosts files.
    ///
    /// Returns the running containers from the same listing, so callers don't ask the
    /// runtime a second time, or `nil` when it couldn't be asked.
    private func syncWithRuntime() async throws -> Set<String>? {
        guard let (output, status) = try? await runCLI(["ls", "-a", "--format", "json"]), status == 0 else { return nil }

        let stored = try await store.listAll()
        for container in Self.untrackedComposeContainers(lsJSON: output, known: Set(stored.map(\.name))) {
            try await store.save(container)
        }
        for container in Self.withRuntimeAddresses(stored, addresses: Self.networkAddresses(lsJSON: output)) {
            try await store.save(container)
        }
        return Self.runningNames(lsJSON: output)
    }

    /// The names of the containers `container ls --format json` output reports running,
    /// or `nil` when the output isn't a JSON list.
    static func runningNames(lsJSON: String) -> Set<String>? {
        guard let data = lsJSON.data(using: .utf8),
              let entries = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
        else { return nil }

        return Set(entries.compactMap { entry in
            guard (entry["status"] as? [String: Any])?["state"] as? String == "running" else { return nil }
            return (entry["configuration"] as? [String: Any])?["id"] as? String
        })
    }

    /// Each container's IPv4 address in `container ls --format json` output, without
    /// the prefix length. Containers without a network, such as stopped ones, are left out.
    static func networkAddresses(lsJSON: String) -> [String: String] {
        guard let data = lsJSON.data(using: .utf8),
              let entries = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
        else { return [:] }

        var addresses: [String: String] = [:]
        for entry in entries {
            guard let id = (entry["configuration"] as? [String: Any])?["id"] as? String,
                  let networks = (entry["status"] as? [String: Any])?["networks"] as? [[String: Any]],
                  let raw = networks.first?["ipv4Address"] as? String,
                  let address = raw.split(separator: "/").first, !address.isEmpty
            else { continue }
            addresses[id] = String(address)
        }
        return addresses
    }

    /// The stored containers whose address differs from the runtime's, updated to it.
    static func withRuntimeAddresses(_ stored: [ContainerInfo], addresses: [String: String]) -> [ContainerInfo] {
        stored.compactMap { container in
            guard let address = addresses[container.name], address != container.networkAddress else { return nil }
            var updated = container
            updated.networkAddress = address
            return updated
        }
    }

    /// The containers in `container ls --format json` output that compose created, by
    /// their project label, and whose names aren't in `known`.
    static func untrackedComposeContainers(lsJSON: String, known: Set<String>) -> [ContainerInfo] {
        guard let data = lsJSON.data(using: .utf8),
              let entries = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
        else { return [] }

        return entries.compactMap { entry in
            guard let cfg = entry["configuration"] as? [String: Any],
                  let id = cfg["id"] as? String, !known.contains(id),
                  let labels = cfg["labels"] as? [String: String],
                  labels["com.mocker.compose.project"] != nil
            else { return nil }

            let image = (cfg["image"] as? [String: Any])?["reference"] as? String ?? ""
            let ports = ((cfg["publishedPorts"] as? [[String: Any]]) ?? []).flatMap(Self.portMappings)
            let config = ContainerConfig(name: id, image: image, ports: ports, labels: labels)
            return decodeInspect(entry, id: id, name: id, config: config)
        }
    }

    /// One `publishedPorts` entry of `container ls --format json`, which covers `count`
    /// consecutive ports.
    static func portMappings(_ published: [String: Any]) -> [PortMapping] {
        guard let hostPort = (published["hostPort"] as? NSNumber)?.intValue,
              let containerPort = (published["containerPort"] as? NSNumber)?.intValue
        else { return [] }

        let count = max((published["count"] as? NSNumber)?.intValue ?? 1, 1)
        let portProtocol = PortProtocol(rawValue: published["proto"] as? String ?? "tcp") ?? .tcp
        let address = published["hostAddress"] as? String
        let hostIp = address == nil || address == "0.0.0.0" ? nil : address

        return (0..<count).map { offset in
            PortMapping(
                hostPort: UInt16(hostPort + offset),
                containerPort: UInt16(containerPort + offset),
                portProtocol: portProtocol,
                hostIp: hostIp
            )
        }
    }

    /// Names and IDs of running containers, or `nil` when the runtime could not be
    /// asked: a failed listing must not read as "nothing is running".
    private func liveIDs() async -> Set<String>? {
        guard let (output, status) = try? await runCLI(["ls"]), status == 0 else { return nil }
        return Self.parseLSOutput(output)
    }

    /// Apply the runtime's running set to a stored container and persist any change.
    private func reconcile(_ container: ContainerInfo, liveIDs: Set<String>) async throws -> ContainerInfo {
        let updated = Self.reconciled(container, liveIDs: liveIDs)
        if updated.state != container.state { try await store.save(updated) }
        return updated
    }

    static func reconciled(_ container: ContainerInfo, liveIDs: Set<String>) -> ContainerInfo {
        var updated = container
        if liveIDs.contains(container.name) || liveIDs.contains(container.id) {
            updated.state = .running
            updated.status = "Up"
        } else if container.state == .running {
            updated.state = .exited
            updated.status = ContainerState.exited.displayString
        }
        return updated
    }

    private func fetchContainerInfo(id: String, name: String, config: ContainerConfig) async throws -> ContainerInfo {
        if let info = await inspectRuntime(name: name, id: id, config: config) {
            return info
        }

        // Fallback if inspect fails
        return ContainerInfo(
            id: id,
            name: name,
            image: config.image,
            state: .running,
            status: "Up Less than a second",
            created: Date(),
            ports: config.ports,
            labels: config.labels,
            command: config.command.joined(separator: " "),
            networkAddress: ""
        )
    }

    /// The container as the runtime reports it, or nil when the runtime doesn't have it.
    private func inspectRuntime(name: String, id: String? = nil, config: ContainerConfig) async -> ContainerInfo? {
        guard let entry = await inspectEntry(name) else { return nil }
        return ContainerEngine.decodeInspect(entry, id: id ?? name, name: name, config: config)
    }

    private func inspectEntry(_ name: String) async -> [String: Any]? {
        guard let (output, _) = try? await runCLI(["inspect", name]),
              let data = output.data(using: .utf8),
              let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
        else { return nil }

        return arr.first
    }

    static func parseLSOutput(_ output: String) -> Set<String> {
        var ids = Set<String>()
        let lines = output.components(separatedBy: "\n").dropFirst() // skip header
        for line in lines {
            let cols = line.split(separator: " ", omittingEmptySubsequences: true)
            if let id = cols.first.map(String.init) {
                ids.insert(id)
            }
        }
        return ids
    }

    @discardableResult
    private func runCLI(_ arguments: [String]) async throws -> (String, Int32) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: Self.containerCLI)
        process.arguments = arguments

        let pipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = pipe
        process.standardError = errPipe

        try process.run()

        // Drain stdout/stderr concurrently while the process runs. Reading only inside
        // terminationHandler deadlocks when output exceeds the ~64KB pipe buffer: the child
        // blocks on write before it can exit, so the handler never fires (e.g. a large
        // `container ls`/`inspect` from the API server). readDataToEndOfFile returns at EOF,
        // which the OS delivers when the process exits and closes the pipe.
        let outHandle = pipe.fileHandleForReading
        let errHandle = errPipe.fileHandleForReading
        let outTask = Task.detached { outHandle.readDataToEndOfFile() }
        let errTask = Task.detached { errHandle.readDataToEndOfFile() }

        let status: Int32 = await withCheckedContinuation { continuation in
            process.terminationHandler = { p in continuation.resume(returning: p.terminationStatus) }
        }
        let out = String(data: await outTask.value, encoding: .utf8) ?? ""
        let err = String(data: await errTask.value, encoding: .utf8) ?? ""
        let combined = out.isEmpty ? err : out
        return (combined, status)
    }

    private func generateID() -> String {
        let bytes = (0..<32).map { _ in UInt8.random(in: 0...255) }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    private func generateName() -> String {
        let adjectives = ["brave", "calm", "eager", "fancy", "happy", "jolly", "kind", "lively", "nice", "proud"]
        let nouns = ["alpine", "bay", "cedar", "dawn", "elm", "frost", "grove", "hill", "iris", "jade"]
        return "\(adjectives.randomElement()!)_\(nouns.randomElement()!)"
    }
}

// MARK: - Supporting types

public struct ContainerStats: Sendable {
    public var cpuPercent: Double
    public var memUsage: UInt64
    public var memLimit: UInt64
    public var netIn: UInt64
    public var netOut: UInt64
    public var blockIn: UInt64
    public var blockOut: UInt64
    public var pids: Int

    public init(
        cpuPercent: Double = 0,
        memUsage: UInt64 = 0,
        memLimit: UInt64 = 0,
        netIn: UInt64 = 0,
        netOut: UInt64 = 0,
        blockIn: UInt64 = 0,
        blockOut: UInt64 = 0,
        pids: Int = 0
    ) {
        self.cpuPercent = cpuPercent
        self.memUsage = memUsage
        self.memLimit = memLimit
        self.netIn = netIn
        self.netOut = netOut
        self.blockIn = blockIn
        self.blockOut = blockOut
        self.pids = pids
    }
}

// MARK: - Inspect Decode

extension ContainerEngine {
    static func decodeInspect(
        _ first: [String: Any],
        id: String,
        name: String,
        config: ContainerConfig
    ) -> ContainerInfo? {
        guard let cfg = first["configuration"] as? [String: Any] else { return nil }
        let statusObj = first["status"] as? [String: Any]
        let stateStr = (statusObj?["state"] as? String) ?? "running"
        let state: ContainerState = stateStr == "stopped" ? .stopped : .running
        let statusDisplay = state == .running
            ? "Up Less than a second"
            : ContainerState.exited.displayString
        let networks = (statusObj?["networks"] as? [[String: Any]]) ?? []
        let rawAddr = (networks.first?["ipv4Address"] as? String) ?? ""
        let addr = rawAddr.split(separator: "/").first.map(String.init) ?? rawAddr
        // Memory limit: Apple's inspect reports it under `configuration.resources.memoryInBytes`
        // (only when the container was created with an explicit limit).
        let memoryBytes = ((cfg["resources"] as? [String: Any])?["memoryInBytes"] as? NSNumber)?.uint64Value
        return ContainerInfo(
            id: (cfg["id"] as? String) ?? id,
            name: name,
            image: config.image,
            state: state,
            status: statusDisplay,
            created: Date(),
            ports: config.ports,
            labels: config.labels,
            command: config.command.joined(separator: " "),
            networkAddress: addr,
            memoryBytes: memoryBytes
        )
    }
}

// MARK: - Async helpers

extension Array {
    func asyncMap<T>(_ transform: (Element) async throws -> T) async rethrows -> [T] {
        var results: [T] = []
        for element in self {
            try await results.append(transform(element))
        }
        return results
    }
}
