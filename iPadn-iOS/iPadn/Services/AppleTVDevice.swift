import Combine
import Foundation

/// An Apple TV iPadn has paired with. The pairing file itself lives beside
/// the device record; this struct is only display and routing metadata.
/// No device UDID is stored: `id` is the non-reversible peer key from
/// pairing, and addresses are the last ones discovery resolved.
struct AppleTVDevice: Codable, Identifiable, Equatable {
    var id: String
    var name: String
    var model: String
    var pairedAt: Date
    /// Last `_remotepairing._tcp` endpoint discovery matched to this device.
    var lastHost: String?
    var lastPort: UInt16?
}

/// Paired Apple TVs and their pairing files, under
/// Application Support/NativeInstall/Devices/<id>/.
enum AppleTVDeviceStore {
    static var directory: URL {
        NativeInstaller.directory.appendingPathComponent("Devices", isDirectory: true)
    }
    private static var indexURL: URL { directory.appendingPathComponent("devices.json") }
    private static let selectedKey = "appletv.selectedDeviceID"

    static var selectedID: String? {
        get { UserDefaults.standard.string(forKey: selectedKey) }
        set { UserDefaults.standard.set(newValue, forKey: selectedKey) }
    }

    static func load(from directory: URL = directory) -> [AppleTVDevice] {
        let url = directory.appendingPathComponent("devices.json")
        guard let data = try? Data(contentsOf: url),
              let devices = try? JSONDecoder().decode([AppleTVDevice].self, from: data) else { return [] }
        return devices.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    static func save(_ devices: [AppleTVDevice], to directory: URL = directory) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(devices)
        let url = directory.appendingPathComponent("devices.json")
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        var values = URLResourceValues(); values.isExcludedFromBackup = true
        var stored = url
        try? stored.setResourceValues(values)
    }

    static func pairingFileURL(for deviceID: String, in directory: URL = directory) -> URL {
        directory.appendingPathComponent(deviceID, isDirectory: true)
            .appendingPathComponent("pairing.plist")
    }

    static func hasPairingFile(for deviceID: String) -> Bool {
        FileManager.default.fileExists(atPath: pairingFileURL(for: deviceID).path)
    }

    /// Records a freshly paired device and its pairing file. Re-pairing the
    /// same Apple TV replaces its record and file.
    @discardableResult
    static func record(_ result: NativeInstaller.RemotePairingResult) throws -> AppleTVDevice {
        try NativeInstaller.savePairingFile(result.pairingFile, to: pairingFileURL(for: result.peerKey))
        var devices = load()
        let device = AppleTVDevice(id: result.peerKey, name: result.deviceName,
                                   model: result.deviceModel, pairedAt: Date(),
                                   lastHost: devices.first { $0.id == result.peerKey }?.lastHost,
                                   lastPort: devices.first { $0.id == result.peerKey }?.lastPort)
        devices.removeAll { $0.id == device.id }
        devices.append(device)
        try save(devices)
        if selectedID == nil { selectedID = device.id }
        return device
    }

    static func updateEndpoint(_ device: AppleTVDevice, host: String, port: UInt16) {
        var devices = load()
        guard let index = devices.firstIndex(where: { $0.id == device.id }) else { return }
        devices[index].lastHost = host
        devices[index].lastPort = port
        try? save(devices)
    }

    /// Removes the device record and its pairing file.
    static func remove(_ device: AppleTVDevice) throws {
        var devices = load()
        devices.removeAll { $0.id == device.id }
        try save(devices)
        let folder = directory.appendingPathComponent(device.id, isDirectory: true)
        if FileManager.default.fileExists(atPath: folder.path) {
            try FileManager.default.removeItem(at: folder)
        }
        if selectedID == device.id { selectedID = devices.first?.id }
    }

    static func selectedDevice() -> AppleTVDevice? {
        let devices = load()
        return devices.first { $0.id == selectedID } ?? devices.first
    }
}

/// An Apple TV seen on the network while its manual-pairing screen is open.
struct DiscoveredAppleTV: Identifiable, Equatable {
    /// Bonjour service instance name; stable for one advertisement.
    var id: String
    var name: String
    var host: String
    var port: UInt16
    /// Address family of `host`, for diagnostics: "ipv4" or "ipv6".
    var addressKind: String
}

/// Bonjour discovery for Apple TV pairing and reconnection.
///
/// Pairing browses `_remotepairing-manual-pairing._tcp`, which tvOS only
/// advertises while Settings › Remotes and Devices › Remote App and Devices
/// is open. Reconnection browses `_remotepairing._tcp` and picks the
/// advertisement whose `identifier`/`authTag` TXT values match the paired
/// device's pairing file, because addresses and ports change between boots.
@MainActor
final class AppleTVDiscovery: ObservableObject {
    static let manualPairingServiceType = "_remotepairing-manual-pairing._tcp."
    static let remotePairingServiceType = "_remotepairing._tcp."

    @Published private(set) var manualDevices: [DiscoveredAppleTV] = []
    @Published private(set) var searching = false

    private var session: BrowseSession?

    func startManualPairingSearch() {
        stop()
        manualDevices = []
        searching = true
        let session = BrowseSession(serviceType: Self.manualPairingServiceType) { [weak self] candidates in
            Task { @MainActor in
                guard let self, self.searching else { return }
                self.manualDevices = candidates.compactMap { Self.manualDevice(from: $0) }
                    .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            }
        }
        self.session = session
        session.start()
    }

    func stop() {
        session?.stop()
        session = nil
        searching = false
    }

    /// A candidate worth offering for pairing: resolved, and not this device
    /// itself advertising the same service.
    nonisolated static func manualDevice(from candidate: BonjourCandidate,
                                         localAddresses: Set<String> = RemotePairingPort.localInterfaceAddresses()) -> DiscoveredAppleTV? {
        guard let host = candidate.host, let port = candidate.port, port != 0,
              !RemotePairingPort.isLocalAddress(host, localAddresses: localAddresses) else { return nil }
        let name = candidate.txt["name"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        return DiscoveredAppleTV(id: candidate.serviceName,
                                 name: (name?.isEmpty == false ? name! : candidate.serviceName),
                                 host: host, port: port, addressKind: candidate.addressKind ?? "ipv4")
    }

    /// Finds the current `_remotepairing._tcp` endpoint of a paired device.
    /// Falls back to the last matched endpoint when discovery sees nothing,
    /// so a transient Bonjour miss does not block an install outright.
    static func resolveEndpoint(for device: AppleTVDevice, timeout: TimeInterval = 8) async -> (host: String, port: UInt16)? {
        let pairingFileURL = AppleTVDeviceStore.pairingFileURL(for: device.id)
        let candidates = await BrowseSession.collect(serviceType: remotePairingServiceType, timeout: timeout)
        for candidate in candidates {
            guard let host = candidate.host, let port = candidate.port, port != 0,
                  let identifier = candidate.txt["identifier"],
                  let authTag = candidate.txt["authTag"] else { continue }
            if await NativeInstaller.authTagMatches(pairingFileURL: pairingFileURL,
                                                    identifier: identifier, authTag: authTag) {
                InstallLog.shared.add("apple tv endpoint matched (\(candidate.addressKind ?? "ipv4"), port \(port))")
                AppleTVDeviceStore.updateEndpoint(device, host: host, port: port)
                return (host, port)
            }
        }
        InstallLog.shared.add("apple tv endpoint not discovered (\(candidates.count) candidates); using last known")
        if let host = device.lastHost, let port = device.lastPort {
            return (host, port)
        }
        return nil
    }

    /// A ready-to-use install target for a paired device, resolving its
    /// current endpoint first.
    static func target(for device: AppleTVDevice) async throws -> NativeInstaller.Target {
        guard AppleTVDeviceStore.hasPairingFile(for: device.id) else {
            throw ToolError.message(AppText.text("请先与 Apple TV 配对。"))
        }
        guard let endpoint = await resolveEndpoint(for: device) else {
            throw ToolError.message(AppText.text("在网络上找不到这台 Apple TV。请确认它已开机、与 iPhone 在同一 Wi-Fi 网络下，然后重试。"))
        }
        return NativeInstaller.Target(kind: .appleTV, host: endpoint.host, port: endpoint.port,
                                      pairingFileURL: AppleTVDeviceStore.pairingFileURL(for: device.id),
                                      label: "apple tv")
    }
}

/// One resolved Bonjour service: instance name, TXT values, best address.
struct BonjourCandidate: Equatable {
    var serviceName: String
    var txt: [String: String] = [:]
    var host: String?
    var port: UInt16?
    var addressKind: String?
}

/// NetService browsing with address resolution. Collects every service of
/// one type and reports the full set whenever it changes.
final class BrowseSession: NSObject, NetServiceBrowserDelegate, NetServiceDelegate, @unchecked Sendable {
    private let serviceType: String
    private let onUpdate: @Sendable ([BonjourCandidate]) -> Void
    private let lock = NSLock()
    private var browser: NetServiceBrowser?
    private var services: [String: NetService] = [:]
    private var candidates: [String: BonjourCandidate] = [:]
    private var stopped = false

    init(serviceType: String, onUpdate: @escaping @Sendable ([BonjourCandidate]) -> Void) {
        self.serviceType = serviceType
        self.onUpdate = onUpdate
    }

    func start() {
        let browser = NetServiceBrowser()
        browser.delegate = self
        browser.includesPeerToPeer = true
        lock.lock(); self.browser = browser; lock.unlock()
        // NetServiceBrowser needs a run loop; the main one is always there.
        DispatchQueue.main.async { browser.searchForServices(ofType: self.serviceType, inDomain: "local.") }
    }

    func stop() {
        lock.lock()
        stopped = true
        let browser = self.browser
        let services = Array(self.services.values)
        self.browser = nil
        self.services = [:]
        lock.unlock()
        DispatchQueue.main.async {
            browser?.stop()
            services.forEach { $0.stop() }
        }
    }

    /// Browses for a fixed window and returns what was seen.
    static func collect(serviceType: String, timeout: TimeInterval) async -> [BonjourCandidate] {
        let box = CandidateBox()
        let session = BrowseSession(serviceType: serviceType) { box.store($0) }
        session.start()
        try? await Task.sleep(for: .seconds(timeout))
        session.stop()
        return box.load()
    }

    private final class CandidateBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: [BonjourCandidate] = []
        func store(_ candidates: [BonjourCandidate]) { lock.lock(); value = candidates; lock.unlock() }
        func load() -> [BonjourCandidate] { lock.lock(); defer { lock.unlock() }; return value }
    }

    private func publish() {
        lock.lock()
        let snapshot = Array(candidates.values)
        let stopped = self.stopped
        lock.unlock()
        if !stopped { onUpdate(snapshot) }
    }

    // MARK: NetServiceBrowserDelegate

    func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        lock.lock()
        guard !stopped else { lock.unlock(); return }
        services[service.name] = service
        candidates[service.name] = BonjourCandidate(serviceName: service.name)
        lock.unlock()
        service.delegate = self
        DispatchQueue.main.async {
            service.resolve(withTimeout: 10)
            // TXT values (name, identifier, authTag) can arrive after the
            // address resolves; monitoring keeps them current.
            service.startMonitoring()
        }
        publish()
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didRemove service: NetService, moreComing: Bool) {
        lock.lock()
        services[service.name] = nil
        candidates[service.name] = nil
        lock.unlock()
        publish()
    }

    // MARK: NetServiceDelegate

    func netServiceDidResolveAddress(_ sender: NetService) {
        var candidate = BonjourCandidate(serviceName: sender.name)
        if let data = sender.txtRecordData() {
            candidate.txt = NetService.dictionary(fromTXTRecord: data)
                .compactMapValues { String(data: $0, encoding: .utf8) }
        }
        if sender.port > 0 { candidate.port = UInt16(sender.port) }
        // Prefer IPv4, then global IPv6; link-local IPv6 needs a scope the
        // Rust side cannot express, so it is only a last resort.
        let addresses = (sender.addresses ?? []).compactMap(Self.parseAddress)
        let best = addresses.first { $0.kind == "ipv4" }
            ?? addresses.first { $0.kind == "ipv6" && !$0.linkLocal }
            ?? addresses.first
        candidate.host = best?.host
        candidate.addressKind = best?.kind
        lock.lock()
        if !stopped { candidates[sender.name] = candidate }
        lock.unlock()
        publish()
    }

    func netService(_ sender: NetService, didUpdateTXTRecord data: Data) {
        let txt = NetService.dictionary(fromTXTRecord: data)
            .compactMapValues { String(data: $0, encoding: .utf8) }
        lock.lock()
        if !stopped, var candidate = candidates[sender.name] {
            candidate.txt = txt
            candidates[sender.name] = candidate
        }
        lock.unlock()
        publish()
    }

    func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
        InstallLog.shared.add("bonjour resolve failed for a \(serviceType) service")
    }

    struct ParsedAddress: Equatable {
        var host: String
        var kind: String
        var linkLocal: Bool
    }

    /// Parses one `sockaddr` blob from `NetService.addresses`.
    static func parseAddress(_ data: Data) -> ParsedAddress? {
        guard data.count >= 2 else { return nil }
        // Darwin sockaddr: sin_len first, then sin_family.
        let family = Int32(data[data.startIndex + 1])
        if family == AF_INET {
            guard data.count >= MemoryLayout<sockaddr_in>.size else { return nil }
            var address = sockaddr_in()
            _ = withUnsafeMutableBytes(of: &address) { data.copyBytes(to: $0) }
            var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &address.sin_addr, &buffer, socklen_t(buffer.count)) != nil else { return nil }
            return ParsedAddress(host: String(cString: buffer), kind: "ipv4", linkLocal: false)
        }
        if family == AF_INET6 {
            guard data.count >= MemoryLayout<sockaddr_in6>.size else { return nil }
            var address = sockaddr_in6()
            _ = withUnsafeMutableBytes(of: &address) { data.copyBytes(to: $0) }
            var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            guard inet_ntop(AF_INET6, &address.sin6_addr, &buffer, socklen_t(buffer.count)) != nil else { return nil }
            let host = String(cString: buffer).lowercased()
            return ParsedAddress(host: host, kind: "ipv6", linkLocal: host.hasPrefix("fe8") || host.hasPrefix("fe9")
                || host.hasPrefix("fea") || host.hasPrefix("feb"))
        }
        return nil
    }
}
