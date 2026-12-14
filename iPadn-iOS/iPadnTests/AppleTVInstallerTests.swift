import XCTest
@testable import iPadn

final class AppleTVInstallerTests: XCTestCase {
    private var savedLocale: Locale!

    override func setUp() {
        super.setUp()
        savedLocale = AppText.locale
        AppText.locale = Locale(identifier: "zh-Hans")
    }

    override func tearDown() {
        AppText.locale = savedLocale
        super.tearDown()
    }

    // MARK: Request building

    func testAppleTVRequestCarriesTargetHostPortAndPairingFile() {
        let pairing = URL(fileURLWithPath: "/tmp/devices/abc/pairing.plist")
        let target = NativeInstaller.Target(kind: .appleTV, host: "192.168.1.50", port: 49152,
                                            pairingFileURL: pairing, label: "apple tv")
        let body = NativeInstaller.requestBody(bundleID: "com.example.tv",
                                               package: URL(fileURLWithPath: "/tmp/app.ipa"),
                                               target: target)
        XCTAssertEqual(body["host"] as? String, "192.168.1.50")
        XCTAssertEqual(body["port"] as? Int, 49152)
        XCTAssertEqual(body["pairing_file"] as? String, pairing.path)
        XCTAssertEqual(body["bundle_id"] as? String, "com.example.tv")
        XCTAssertEqual(body["ipa"] as? String, "/tmp/app.ipa")
        XCTAssertNil(body["metadata"])
    }

    func testThisDeviceTargetKeepsLoopbackAndLegacyPairingFile() {
        let target = NativeInstaller.Target.thisDevice(port: 62078)
        XCTAssertEqual(target.kind, .thisDevice)
        XCTAssertEqual(target.host, NativeInstaller.deviceAddress)
        XCTAssertEqual(target.pairingFileURL, NativeInstaller.pairingFileURL)
    }

    // MARK: Remote pairing reply

    func testRemotePairingResultParsing() throws {
        let file = Data("pairing".utf8).base64EncodedString()
        let json = """
        {"ok":true,"device_name":"Living Room","device_model":"AppleTV14,1",
         "peer_key":"0123456789abcdef","pairing_file":"\(file)"}
        """
        let result = try NativeInstaller.remotePairingResult(fromReply: Data(json.utf8))
        XCTAssertEqual(result.deviceName, "Living Room")
        XCTAssertEqual(result.deviceModel, "AppleTV14,1")
        XCTAssertEqual(result.peerKey, "0123456789abcdef")
        XCTAssertEqual(result.pairingFile, Data("pairing".utf8))
    }

    func testRemotePairingFailureKeepsAppleTVWording() {
        let json = #"{"ok":false,"stage":"connect","message":"timed out"}"#
        XCTAssertThrowsError(try NativeInstaller.remotePairingResult(fromReply: Data(json.utf8))) { error in
            guard let failure = error as? NativeInstaller.Failure else {
                return XCTFail("expected NativeInstaller.Failure, got \(error)")
            }
            XCTAssertEqual(failure.targetKind, .appleTV)
            XCTAssertTrue(failure.errorDescription?.contains("Apple TV") == true)
            XCTAssertFalse(failure.errorDescription?.contains("LocalDevVPN") == true)
        }
    }

    func testRemotePairingPINMustBeSixDigits() {
        XCTAssertTrue(NativeInstaller.isValidRemotePairingPIN("123456"))
        XCTAssertFalse(NativeInstaller.isValidRemotePairingPIN(""))
        XCTAssertFalse(NativeInstaller.isValidRemotePairingPIN("12345"))
        XCTAssertFalse(NativeInstaller.isValidRemotePairingPIN("1234567"))
        XCTAssertFalse(NativeInstaller.isValidRemotePairingPIN("12345a"))
    }

    func testAppleTVConnectMessageDoesNotMentionLocalDevVPN() {
        let message = NativeInstaller.message(stage: "connect", detail: "", targetKind: .appleTV)
        XCTAssertTrue(message.contains("Apple TV"))
        XCTAssertFalse(message.contains("LocalDevVPN"))
        let local = NativeInstaller.message(stage: "connect", detail: "")
        XCTAssertTrue(local.contains("LocalDevVPN"))
    }

    // MARK: Device store

    func testDeviceStoreRoundTripInTempDirectory() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("appletv-store-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let device = AppleTVDevice(id: "abc", name: "Living Room", model: "AppleTV14,1",
                                   pairedAt: Date(timeIntervalSince1970: 1_700_000_000),
                                   lastHost: "192.168.1.50", lastPort: 49152)
        try AppleTVDeviceStore.save([device], to: directory)
        XCTAssertEqual(AppleTVDeviceStore.load(from: directory), [device])
        XCTAssertEqual(AppleTVDeviceStore.pairingFileURL(for: "abc", in: directory).lastPathComponent,
                       "pairing.plist")
    }

    func testDeviceStoreLoadsEmptyWhenNothingSaved() {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("appletv-empty-\(UUID().uuidString)", isDirectory: true)
        XCTAssertEqual(AppleTVDeviceStore.load(from: directory), [])
    }

    // MARK: Discovery candidates

    func testManualDeviceFiltersThisDeviceAndUnresolved() {
        let local: Set<String> = ["127.0.0.1", "192.168.1.20"]
        let tv = BonjourCandidate(serviceName: "tv-1", txt: ["name": "Living Room"],
                                  host: "192.168.1.50", port: 49152, addressKind: "ipv4")
        XCTAssertEqual(AppleTVDiscovery.manualDevice(from: tv, localAddresses: local)?.name, "Living Room")

        let own = BonjourCandidate(serviceName: "phone", txt: [:],
                                   host: "192.168.1.20", port: 49152, addressKind: "ipv4")
        XCTAssertNil(AppleTVDiscovery.manualDevice(from: own, localAddresses: local))

        let unresolved = BonjourCandidate(serviceName: "tv-2", txt: [:], host: nil, port: nil, addressKind: nil)
        XCTAssertNil(AppleTVDiscovery.manualDevice(from: unresolved, localAddresses: local))

        let unnamed = BonjourCandidate(serviceName: "tv-3", txt: [:],
                                       host: "192.168.1.51", port: 62078, addressKind: "ipv4")
        XCTAssertEqual(AppleTVDiscovery.manualDevice(from: unnamed, localAddresses: local)?.name, "tv-3")
    }

    func testParseIPv4Sockaddr() {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(49152).bigEndian
        inet_pton(AF_INET, "192.168.1.50", &address.sin_addr)
        let data = withUnsafeBytes(of: &address) { Data($0) }
        let parsed = BrowseSession.parseAddress(data)
        XCTAssertEqual(parsed?.host, "192.168.1.50")
        XCTAssertEqual(parsed?.kind, "ipv4")
        XCTAssertEqual(parsed?.linkLocal, false)
    }

    func testParseIPv6SockaddrLinkLocal() {
        var address = sockaddr_in6()
        address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        address.sin6_family = sa_family_t(AF_INET6)
        inet_pton(AF_INET6, "fe80::1", &address.sin6_addr)
        let data = withUnsafeBytes(of: &address) { Data($0) }
        let parsed = BrowseSession.parseAddress(data)
        XCTAssertEqual(parsed?.host, "fe80::1")
        XCTAssertEqual(parsed?.kind, "ipv6")
        XCTAssertEqual(parsed?.linkLocal, true)
    }

    func testParseAddressRejectsGarbage() {
        XCTAssertNil(BrowseSession.parseAddress(Data()))
        XCTAssertNil(BrowseSession.parseAddress(Data([0x10, 0xFF, 0x00])))
    }
}
