import Foundation

public struct HostEntry: Equatable, Sendable {
    public let name: String
    public let address: String

    public init(name: String, address: String) {
        self.name = name
        self.address = address
    }
}

public enum HostsFile {
    public static let hostDockerInternal = "host.docker.internal"
    public static let hostGateway = "host-gateway"

    public static func parseMapping(_ spec: String) throws -> HostEntry {
        let trimmed = spec.trimmingCharacters(in: .whitespacesAndNewlines)

        let separatorIndex: String.Index?
        if let eqIndex = trimmed.firstIndex(of: "="),
           trimmed.firstIndex(of: ":").map({ eqIndex < $0 }) ?? true {
            separatorIndex = eqIndex
        } else {
            separatorIndex = trimmed.firstIndex(of: ":")
        }

        guard let separatorIndex else {
            throw MockerError.operationFailed("invalid add-host mapping '\(spec)': expected host:ip")
        }

        let host = trimmed[..<separatorIndex].trimmingCharacters(in: .whitespaces)
        var address = trimmed[trimmed.index(after: separatorIndex)...].trimmingCharacters(in: .whitespaces)

        if address.hasPrefix("["), address.hasSuffix("]"), address.count >= 2 {
            address = String(address.dropFirst().dropLast())
        }

        guard !host.isEmpty,
              !address.isEmpty,
              host.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              address.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else {
            throw MockerError.operationFailed("invalid add-host mapping '\(spec)': expected host:ip")
        }

        return HostEntry(name: host, address: address)
    }

    public static func resolveEntries(
        addHost: [String],
        gateway: String?
    ) throws -> [HostEntry] {
        let validGateway = gateway.flatMap { value in
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }

        var resolved: [HostEntry] = []
        var definesHostDockerInternal = false

        for spec in addHost {
            let parsed = try parseMapping(spec)
            let address: String
            if parsed.address == hostGateway {
                guard let validGateway else {
                    throw MockerError.operationFailed(
                        "unable to resolve \(hostGateway) for '\(parsed.name)': no IPv4 gateway found for network"
                    )
                }
                address = validGateway
            } else {
                address = parsed.address
            }

            if parsed.name.lowercased() == hostDockerInternal {
                definesHostDockerInternal = true
            }
            resolved.append(HostEntry(name: parsed.name, address: address))
        }

        if !definesHostDockerInternal, let validGateway {
            resolved.insert(HostEntry(name: hostDockerInternal, address: validGateway), at: 0)
        }

        return resolved
    }

    public static func render(entries: [HostEntry]) -> String {
        var lines = [
            "127.0.0.1 localhost",
            "::1 localhost ip6-localhost ip6-loopback",
        ]
        for entry in entries {
            lines.append("\(entry.address) \(entry.name)")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    public static func hasCustomHostsMount(_ volumes: [VolumeMount]) -> Bool {
        volumes.contains { mount in
            URL(fileURLWithPath: mount.destination).standardized.path == "/etc/hosts"
        }
    }
}
