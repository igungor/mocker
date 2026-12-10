import Testing
import Foundation
@testable import MockerKit

@Suite("HostsFile and host.docker.internal")
struct HostsFileTests {

    @Test("Adds host.docker.internal by default when network gateway is available")
    func defaultHostDockerInternal() throws {
        let entries = try HostsFile.resolveEntries(addHost: [], gateway: "192.168.82.1")

        #expect(entries == [HostEntry(name: "host.docker.internal", address: "192.168.82.1")])
    }

    @Test("Resolves host.docker.internal:host-gateway without duplicating the entry")
    func explicitHostDockerInternalGateway() throws {
        let entries = try HostsFile.resolveEntries(
            addHost: ["host.docker.internal:host-gateway"],
            gateway: "192.168.82.1"
        )

        #expect(entries == [HostEntry(name: "host.docker.internal", address: "192.168.82.1")])
    }

    @Test("Resolves custom host-gateway mappings alongside default host.docker.internal")
    func customHostGatewayKeepsDefault() throws {
        let entries = try HostsFile.resolveEntries(
            addHost: ["myhost:host-gateway", "api.local=10.1.2.3"],
            gateway: "192.168.82.1"
        )

        #expect(entries == [
            HostEntry(name: "host.docker.internal", address: "192.168.82.1"),
            HostEntry(name: "myhost", address: "192.168.82.1"),
            HostEntry(name: "api.local", address: "10.1.2.3"),
        ])
    }

    @Test("Explicit host.docker.internal mapping overrides the default gateway")
    func explicitOverrideWins() throws {
        let entries = try HostsFile.resolveEntries(
            addHost: ["host.docker.internal:10.0.0.99"],
            gateway: "192.168.82.1"
        )

        #expect(entries == [HostEntry(name: "host.docker.internal", address: "10.0.0.99")])
    }

    @Test("Case-insensitive host.docker.internal override suppresses default entry")
    func caseInsensitiveOverrideWins() throws {
        let entries = try HostsFile.resolveEntries(
            addHost: ["HOST.DOCKER.INTERNAL:10.0.0.99"],
            gateway: "192.168.82.1"
        )

        #expect(entries == [HostEntry(name: "HOST.DOCKER.INTERNAL", address: "10.0.0.99")])
    }

    @Test("Parses IPv6 addresses with or without brackets and equals separator")
    func parsesIPv6AndEquals() throws {
        let entries = try HostsFile.resolveEntries(
            addHost: ["v6a:2001:db8::1", "v6b:[2001:db8::2]", "gw=host-gateway"],
            gateway: "192.168.82.1"
        )

        #expect(entries == [
            HostEntry(name: "host.docker.internal", address: "192.168.82.1"),
            HostEntry(name: "v6a", address: "2001:db8::1"),
            HostEntry(name: "v6b", address: "2001:db8::2"),
            HostEntry(name: "gw", address: "192.168.82.1"),
        ])
    }

    @Test("Explicit host-gateway throws when no gateway is available")
    func hostGatewayWithoutGatewayThrows() {
        #expect(throws: MockerError.self) {
            _ = try HostsFile.resolveEntries(addHost: ["host.docker.internal:host-gateway"], gateway: nil)
        }
    }

    @Test("Empty addHost with nil gateway returns no entries")
    func noGatewayNoEntries() throws {
        let entries = try HostsFile.resolveEntries(addHost: [], gateway: nil)

        #expect(entries.isEmpty)
    }

    @Test("Invalid add-host mappings throw", arguments: ["no-separator", ":10.0.0.1", "host:", "bad host:10.0.0.1"])
    func invalidMappingsThrow(spec: String) {
        #expect(throws: MockerError.self) {
            _ = try HostsFile.parseMapping(spec)
        }
    }

    @Test("Renders standard localhost entries followed by resolved host entries")
    func renderHostsFile() {
        let rendered = HostsFile.render(entries: [
            HostEntry(name: "host.docker.internal", address: "192.168.82.1"),
            HostEntry(name: "api.local", address: "10.0.0.5"),
        ])

        #expect(rendered == """
        127.0.0.1 localhost
        ::1 localhost ip6-localhost ip6-loopback
        192.168.82.1 host.docker.internal
        10.0.0.5 api.local

        """)
    }

    @Test("ContainerEngine mounts generated /etc/hosts and never emits unsupported --add-host")
    func containerEngineAttachesHostsFileAndOmitsAddHostFlag() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mocker-hosts-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let config = ContainerConfig(
            image: "alpine:3.23",
            addHost: ["host.docker.internal:host-gateway", "api.local:10.0.0.5"]
        )
        let (attached, file) = try ContainerEngine.attachingHostsFile(
            config,
            name: "test-box",
            dataRoot: tempDir.path,
            gateway: "192.168.82.1"
        )

        let hostsURL = try #require(file)
        let content = try String(contentsOf: hostsURL, encoding: .utf8)
        #expect(content.contains("192.168.82.1 host.docker.internal\n"))
        #expect(content.contains("10.0.0.5 api.local\n"))

        let args = ContainerEngine.buildRunArguments(name: "test-box", config: attached)
        #expect(!args.contains("--add-host"))
        #expect(args.contains("\(hostsURL.path):/etc/hosts"))
    }

    @Test("ContainerEngine leaves existing /etc/hosts bind mount untouched")
    func containerEnginePreservesCustomHostsMount() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mocker-hosts-custom-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let config = ContainerConfig(
            image: "alpine:3.23",
            volumes: [VolumeMount(source: "/tmp/custom-hosts", destination: "/etc/hosts")]
        )
        let (attached, file) = try ContainerEngine.attachingHostsFile(
            config,
            name: "test-box",
            dataRoot: tempDir.path,
            gateway: "192.168.82.1"
        )

        #expect(file == nil)
        #expect(attached.volumes.count == 1)
        #expect(attached.volumes[0].source == "/tmp/custom-hosts")
    }

    @Test("ComposeService parses extra_hosts in list and map forms, merges, and hashes them")
    func composeExtraHostsParseMergeHash() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mocker-compose-hosts-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let baseYAML = """
        services:
          app:
            image: alpine:3.23
            extra_hosts:
              - "host.docker.internal:host-gateway"
              - "api.local=10.0.0.5"
        """
        let overrideYAML = """
        services:
          app:
            extra_hosts:
              db.local:
                - 10.0.0.10
                - 2001:db8::10
              cache.local: 10.0.0.11
        """

        let base = try ComposeFile.load(content: baseYAML, projectDir: tempDir)
        let overlay = try ComposeFile.load(content: overrideYAML, projectDir: tempDir)
        let merged = ComposeFile.merge([base, overlay])

        let baseApp = try #require(base.services["app"])
        let mergedApp = try #require(merged.services["app"])

        #expect(baseApp.extraHosts == ["host.docker.internal:host-gateway", "api.local=10.0.0.5"])
        #expect(mergedApp.extraHosts == [
            "host.docker.internal:host-gateway",
            "api.local=10.0.0.5",
            "cache.local:10.0.0.11",
            "db.local:10.0.0.10",
            "db.local:2001:db8::10",
        ])
        #expect(ComposeService.hash(of: baseApp) != ComposeService.hash(of: mergedApp))
    }
}
