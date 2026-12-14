import Foundation
import Network
import UIKit
import ZIPFoundation

// Swift side of NativeInstall (Rust + idevice). It reaches this device's own
// installation service, the one desktop tools use over USB, through a loopback
// VPN and a remote pairing file. Unlike an install link, the system keeps the
// package's App Store purchase record and replaces an App Store copy in place.
// Symbols are resolved at runtime: simulator builds and builds made without
// scripts/build_native_install.sh report the feature unavailable.
enum NativeInstaller {
    /// What the system has installed for one bundle ID.
    struct InstalledApp: Decodable, Equatable {
        var installed = false
        var bundleID: String?
        var name: String?
        var version: String?
        var build: String?
        var signer: String?
        var placeholder: Bool?
        var storeItemID: String?
        var storeVersionID: String?
        var hasPurchaseRecord: Bool?
        /// Installed from an install link, which the App Store does not recognise.
        var manifestInstall: Bool?
        private enum CodingKeys: String, CodingKey {
            case installed, version, build, signer, placeholder, name
            case bundleID = "bundle_id"
            case storeItemID = "store_item_id", storeVersionID = "store_version_id"
            case hasPurchaseRecord = "has_purchase_record", manifestInstall = "manifest_install"
        }
        /// The App Store can show "Open" and offer updates for this copy.
        var recognisedByAppStore: Bool { installed && storeItemID != nil && hasPurchaseRecord == true && manifestInstall != true }
        /// Installed with "Block App Store Updates".
        var updatesBlocked: Bool { storeVersionID == String(NativeInstaller.blockedVersionID) }
    }
    struct Outcome: Equatable {
        let upgraded: Bool
        let after: InstalledApp?
    }
    enum Phase: Equatable {
        case connecting
        case uploading(Double)
        case installing(Double)

        var isCancellable: Bool {
            switch self {
            case .connecting, .uploading: return true
            case .installing: return false
            }
        }
    }
    /// A failure with the step it happened in, so the message can say what to fix.
    struct Failure: LocalizedError, Equatable {
        let stage: String
        let detail: String
        var targetKind: Target.Kind = .thisDevice
        var errorDescription: String? { NativeInstaller.message(stage: stage, detail: detail, targetKind: targetKind) }
    }

    /// Where a native operation goes: this device through the loopback VPN,
    /// or another paired device (Apple TV) at its network address. The Rust
    /// request already carries host, port and pairing file, so both targets
    /// share the same install path.
    struct Target: Equatable {
        enum Kind: Equatable { case thisDevice, appleTV }
        var kind: Kind
        var host: String
        var port: UInt16
        var pairingFileURL: URL
        /// Shown in logs and messages; never an identifier or address.
        var label: String

        static func thisDevice(port: UInt16) -> Target {
            Target(kind: .thisDevice, host: NativeInstaller.deviceAddress, port: port,
                   pairingFileURL: NativeInstaller.pairingFileURL, label: "this device")
        }
    }

    /// This device, as seen through the loopback VPN.
    static let deviceAddress = "10.7.0.1"
    /// Where the system listens when discovery finds nothing.
    static let fallbackPort: UInt16 = 49152
    /// Native installation uses Apple's CoreDevice / RPPairing tunnel,
    /// introduced in iOS / iPadOS 17.4. Earlier systems (such as iOS 16)
    /// only expose legacy lockdownd and cannot establish an RPPairing tunnel.
    static let minimumSystemVersion = OperatingSystemVersion(majorVersion: 17, minorVersion: 4, patchVersion: 0)

    static func isSystemVersionSupported(_ version: OperatingSystemVersion) -> Bool {
        if version.majorVersion != minimumSystemVersion.majorVersion {
            return version.majorVersion > minimumSystemVersion.majorVersion
        }
        if version.minorVersion != minimumSystemVersion.minorVersion {
            return version.minorVersion > minimumSystemVersion.minorVersion
        }
        return version.patchVersion >= minimumSystemVersion.patchVersion
    }

    static var isSystemVersionSupported: Bool {
        isSystemVersionSupported(ProcessInfo.processInfo.operatingSystemVersion)
    }

    private typealias ProgressFunction = @convention(c) (UnsafeMutableRawPointer?, Int32, UInt64, UInt64) -> Void
    private typealias InstallFunction = @convention(c) (UnsafePointer<CChar>, ProgressFunction?, UnsafeMutableRawPointer?) -> UnsafeMutablePointer<CChar>?
    private typealias LookupFunction = @convention(c) (UnsafePointer<CChar>) -> UnsafeMutablePointer<CChar>?
    private typealias CancelFunction = @convention(c) () -> Void
    private typealias FreeFunction = @convention(c) (UnsafeMutablePointer<CChar>?) -> Void
    private typealias EventFunction = @convention(c) (UnsafeMutableRawPointer?, Int32, UnsafePointer<CChar>?) -> Void
    private typealias PairFunction = @convention(c) (UnsafePointer<CChar>, EventFunction?, UnsafeMutableRawPointer?) -> UnsafeMutablePointer<CChar>?

    private static func symbol<T>(_ name: String, as type: T.Type) -> T? {
        guard let handle = dlopen(nil, RTLD_NOW), let pointer = dlsym(handle, name) else { return nil }
        return unsafeBitCast(pointer, to: type)
    }
    private static let installFunction = symbol("iPadnNativeInstall", as: InstallFunction.self)
    private static let lookupFunction = symbol("iPadnNativeLookup", as: LookupFunction.self)
    private static let cancelFunction = symbol("iPadnNativeCancel", as: CancelFunction.self)
    private static let freeFunction = symbol("iPadnNativeFree", as: FreeFunction.self)
    private static let pairFunction = symbol("iPadnNativePair", as: PairFunction.self)
    private static let listFunction = symbol("iPadnNativeList", as: LookupFunction.self)
    private static let pairCancelFunction = symbol("iPadnNativePairCancel", as: CancelFunction.self)
    private typealias SubmitPinFunction = @convention(c) (UnsafePointer<CChar>) -> Int32
    private static let pairRemoteFunction = symbol("iPadnNativePairRemote", as: PairFunction.self)
    private static let pairRemoteSubmitPinFunction = symbol("iPadnNativePairRemoteSubmitPin", as: SubmitPinFunction.self)
    private static let pairRemoteCancelFunction = symbol("iPadnNativePairRemoteCancel", as: CancelFunction.self)
    private static let authTagMatchesFunction = symbol("iPadnNativeAuthTagMatches", as: LookupFunction.self)

    /// This build can list the apps installed on the device.
    static var listingIsAvailable: Bool { isAvailable && listFunction != nil }

    /// This build can create a pairing file on the device.
    static var pairingIsAvailable: Bool { isAvailable && pairFunction != nil && pairCancelFunction != nil }

    /// This build can pair with an Apple TV on the network.
    static var remotePairingIsAvailable: Bool {
        isAvailable && pairRemoteFunction != nil && pairRemoteSubmitPinFunction != nil
            && pairRemoteCancelFunction != nil && authTagMatchesFunction != nil
    }

    static var isAvailable: Bool {
        installFunction != nil && lookupFunction != nil && cancelFunction != nil && freeFunction != nil
    }

    // MARK: Pairing file

    static var directory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(LocalResources.isPreview ? "NativeInstallPreview" : "NativeInstall", isDirectory: true)
    }
    static var pairingFileURL: URL { directory.appendingPathComponent("pairing.plist") }
    static var hasPairingFile: Bool { FileManager.default.fileExists(atPath: pairingFileURL.path) }

    /// A remote pairing file holds two 32-byte keys and the host identifier.
    /// A lockdown pairing file (older systems) has certificates instead.
    static func validatePairingFile(_ data: Data) throws {
        guard data.count <= 64 * 1024,
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] else {
            throw ToolError.message(AppText.text("这不是有效的配对文件。"))
        }
        if plist["HostCertificate"] != nil || plist["DeviceCertificate"] != nil {
            throw ToolError.message(AppText.text("这是旧格式的配对文件。请在电脑上用 idevice_pair 生成「远程配对（RPPairing）」文件。"))
        }
        guard (plist["public_key"] as? Data)?.count == 32, (plist["private_key"] as? Data)?.count == 32,
              let identifier = plist["identifier"] as? String, !identifier.isEmpty else {
            throw ToolError.message(AppText.text("这不是有效的远程配对文件。请在电脑上用 idevice_pair 生成「远程配对（RPPairing）」文件。"))
        }
    }

    static func importPairingFile(_ data: Data) throws {
        try savePairingFile(data, to: pairingFileURL)
    }

    /// Stores a pairing file with credential-grade protection: excluded from
    /// backups and unreadable while the device is locked.
    static func savePairingFile(_ data: Data, to url: URL) throws {
        try validatePairingFile(data)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        var values = URLResourceValues(); values.isExcludedFromBackup = true
        var stored = url
        try? stored.setResourceValues(values)
    }

    /// Imports a pairing file placed in iPadn's folder in the Files app
    /// (copied there from a computer or another app). The first valid one
    /// wins and is removed from that folder once imported.
    /// Returns whether one was found.
    @discardableResult
    static func importPairingFileFromDocuments() throws -> Bool {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let names = (try? FileManager.default.contentsOfDirectory(atPath: documents.path)) ?? []
        let candidates = names.filter {
            let ext = ($0 as NSString).pathExtension.lowercased()
            return ["plist", "rppairing", "mobiledevicepairing", "pairing"].contains(ext)
        }.sorted()
        var rejected: Error?
        for name in candidates {
            let url = documents.appendingPathComponent(name)
            guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 64 * 1024,
                  let data = try? Data(contentsOf: url) else { continue }
            do {
                try importPairingFile(data)
                try? FileManager.default.removeItem(at: url)
                return true
            } catch { rejected = rejected ?? error }
        }
        if let rejected { throw rejected }
        return false
    }

    static func removePairingFile() throws {
        guard hasPairingFile else { return }
        try FileManager.default.removeItem(at: pairingFileURL)
    }

    // MARK: Requests

    /// One operation at a time: the library keeps one cancellation flag.
    private static let gate = NSLock()
    private static var running = false
    private static var activeToken: UUID?
    private static var cancellingToken: UUID?
    private static var waiters: [(id: UUID, continuation: CheckedContinuation<Void, Never>)] = []

    private static func tryAcquireGate() -> UUID? {
        gate.lock(); defer { gate.unlock() }
        guard !running else { return nil }
        let token = UUID()
        running = true
        activeToken = token
        cancellingToken = nil
        return token
    }

    private static func isCancellingActiveRun() -> Bool {
        gate.lock(); defer { gate.unlock() }
        return running && cancellingToken != nil && cancellingToken == activeToken
    }

    private static func acquireGate(waitForCancelled: Bool = false) async throws -> UUID {
        try Task.checkCancellation()
        if let token = tryAcquireGate() { return token }
        if waitForCancelled && isCancellingActiveRun() {
            let deadline = Date().addingTimeInterval(3)
            while Date() < deadline {
                try Task.checkCancellation()
                if let token = tryAcquireGate() { return token }
                guard isCancellingActiveRun() else { break }
                let waiterID = UUID()
                await withTaskCancellationHandler {
                    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                        gate.lock()
                        if !running {
                            gate.unlock()
                            continuation.resume()
                        } else {
                            waiters.append((waiterID, continuation))
                            gate.unlock()
                            DispatchQueue.global().asyncAfter(deadline: .now() + 0.25) {
                                wakeWaiter(id: waiterID)
                            }
                        }
                    }
                } onCancel: {
                    wakeWaiter(id: waiterID)
                }
            }
            try Task.checkCancellation()
            if let token = tryAcquireGate() { return token }
        }
        throw ToolError.message(AppText.text("另一个安装正在进行，请稍候。"))
    }

    private static func wakeWaiter(id: UUID) {
        gate.lock()
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { gate.unlock(); return }
        let entry = waiters.remove(at: index)
        gate.unlock()
        entry.continuation.resume()
    }

    private static func end(token: UUID) {
        gate.lock()
        guard activeToken == token else { gate.unlock(); return }
        running = false
        activeToken = nil
        cancellingToken = nil
        let pending = waiters
        waiters.removeAll()
        gate.unlock()
        for entry in pending { entry.continuation.resume() }
    }

    private static func cancelIfActive(_ token: UUID) {
        gate.lock()
        let matches = running && activeToken == token
        if matches { cancellingToken = token }
        gate.unlock()
        if matches { cancelFunction?() }
    }

    /// The App Store compares this version ID in the installed purchase record
    /// with the newest release; one above every real ID reads as up to date.
    static let blockedVersionID = 2_000_000_000

    /// The package's purchase record with the version ID raised, for the
    /// system to keep instead of the package's own (issue #46). nil when the
    /// package has none.
    static func blockedMetadata(of package: URL) throws -> Data? {
        let archive = try Archive(url: package, accessMode: .read)
        guard let entry = archive["iTunesMetadata.plist"], entry.uncompressedSize < 4 * 1024 * 1024 else { return nil }
        var data = Data()
        _ = try archive.extract(entry) { data.append($0) }
        guard var record = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return nil }
        record["softwareVersionExternalIdentifier"] = blockedVersionID
        return try PropertyListSerialization.data(fromPropertyList: record, format: .binary, options: 0)
    }

    /// The Rust request for one target. Internal so tests can cover it.
    static func requestBody(bundleID: String, package: URL?, target: Target, metadata: Data? = nil) -> [String: Any] {
        var body: [String: Any] = ["pairing_file": target.pairingFileURL.path, "host": target.host,
                                   "port": Int(target.port), "bundle_id": bundleID, "hostname": "iPadn"]
        if let package { body["ipa"] = package.path }
        if let metadata { body["metadata"] = metadata.base64EncodedString() }
        return body
    }

    private static func request(bundleID: String, package: URL?, target: Target, metadata: Data? = nil) throws -> String {
        guard isAvailable else { throw ToolError.message(AppText.text("当前版本不包含原生安装组件。")) }
        guard isSystemVersionSupported else { throw ToolError.message(AppText.text("原生安装需要 iOS 17.4 及以上系统。当前系统请改用「一键安装」或「本机证书」。")) }
        guard FileManager.default.fileExists(atPath: target.pairingFileURL.path) else {
            throw ToolError.message(target.kind == .appleTV
                ? AppText.text("请先与 Apple TV 配对。")
                : AppText.text("请先在安装方式中导入配对文件。"))
        }
        guard !bundleID.isEmpty else { throw ToolError.message(AppText.text("安装包信息不完整，无法安装。")) }
        let body = requestBody(bundleID: bundleID, package: package, target: target, metadata: metadata)
        return String(decoding: try JSONSerialization.data(withJSONObject: body), as: UTF8.self)
    }

    private struct Reply: Decodable {
        let ok: Bool
        let stage: String?
        let message: String?
        let upgraded: Bool?
        let app: InstalledApp?
        let apps: [InstalledApp]?
        let after: InstalledApp?
    }
    private static func decode(_ pointer: UnsafeMutablePointer<CChar>?,
                               targetKind: Target.Kind = .thisDevice) throws -> Reply {
        guard let pointer else { throw Failure(stage: "reply", detail: "no reply", targetKind: targetKind) }
        defer { freeFunction?(pointer) }
        return try parse(Data(String(cString: pointer).utf8), targetKind: targetKind)
    }
    private static func parse(_ data: Data, targetKind: Target.Kind = .thisDevice) throws -> Reply {
        guard let reply = try? JSONDecoder().decode(Reply.self, from: data) else {
            throw Failure(stage: "reply", detail: "unreadable reply", targetKind: targetKind)
        }
        if !reply.ok {
            if reply.stage == "cancelled" { throw CancellationError() }
            throw Failure(stage: reply.stage ?? "unknown", detail: reply.message ?? "", targetKind: targetKind)
        }
        return reply
    }
    /// The parsed result of a lookup reply. Internal so tests can cover it.
    static func lookupResult(from data: Data) throws -> InstalledApp {
        guard let app = try parse(data).app else { throw Failure(stage: "reply", detail: "missing app") }
        return app
    }
    static func installResult(from data: Data) throws -> Outcome {
        let reply = try parse(data)
        return Outcome(upgraded: reply.upgraded ?? false, after: reply.after)
    }

    private static let blockingStackSize = 4 * 1024 * 1024

    /// Runs blocking Rust/C tunnel FFI off the Swift cooperative thread pool
    /// (whose ~512 KB stack overflows inside userspace TCP tunnel setup).
    private static func runBlocking<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            let thread = Thread {
                do {
                    continuation.resume(returning: try work())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
            thread.name = "iPadn.NativeInstaller"
            thread.qualityOfService = .userInitiated
            thread.stackSize = blockingStackSize
            thread.start()
        }
    }

    /// Reports what the system has installed for `bundleID`. Also the
    /// connection check: it goes through the VPN, the pairing and the tunnel.
    static func lookup(bundleID: String, target: Target? = nil) async throws -> InstalledApp {
        guard isAvailable else { throw ToolError.message(AppText.text("当前版本不包含原生安装组件。")) }
        guard isSystemVersionSupported else { throw ToolError.message(AppText.text("原生安装需要 iOS 17.4 及以上系统。当前系统请改用「一键安装」或「本机证书」。")) }
        let token = try await acquireGate(waitForCancelled: true)
        defer { end(token: token) }
        do {
            return try await runTarget(target) { target in
                try Task.checkCancellation()
                let body = try request(bundleID: bundleID, package: nil, target: target)
                InstallLog.shared.add("native lookup (\(target.label), port \(target.port))")
                return try await withTaskCancellationHandler {
                    try await runBlocking {
                        guard let lookupFunction else { throw ToolError.message(AppText.text("当前版本不包含原生安装组件。")) }
                        let reply = try decode(body.withCString { lookupFunction($0) }, targetKind: target.kind)
                        guard let app = reply.app else { throw Failure(stage: "reply", detail: "missing app", targetKind: target.kind) }
                        return app
                    }
                } onCancel: {
                    cancelIfActive(token)
                }
            }
        } catch {
            if let failure = error as? Failure {
                InstallLog.shared.add("native lookup failed at \(failure.stage): \(failure.detail.prefix(200))")
            }
            throw error
        }
    }

    /// Every app the user installed on this device. Reads only; nothing changes.
    static func installedApps(target: Target? = nil) async throws -> [InstalledApp] {
        guard isAvailable else { throw ToolError.message(AppText.text("当前版本不包含原生安装组件。")) }
        guard isSystemVersionSupported else { throw ToolError.message(AppText.text("原生安装需要 iOS 17.4 及以上系统。当前系统请改用「一键安装」或「本机证书」。")) }
        let token = try await acquireGate(waitForCancelled: true)
        defer { end(token: token) }
        do {
            return try await runTarget(target) { target in
                try Task.checkCancellation()
                let body = try request(bundleID: "*", package: nil, target: target)
                InstallLog.shared.add("native list (\(target.label), port \(target.port))")
                return try await withTaskCancellationHandler {
                    try await runBlocking {
                        guard let listFunction else { throw ToolError.message(AppText.text("当前版本不包含原生安装组件。")) }
                        let reply = try decode(body.withCString { listFunction($0) }, targetKind: target.kind)
                        guard let apps = reply.apps else { throw Failure(stage: "reply", detail: "missing apps", targetKind: target.kind) }
                        return apps
                    }
                } onCancel: {
                    cancelIfActive(token)
                }
            }
        } catch {
            if let failure = error as? Failure {
                InstallLog.shared.add("native list failed at \(failure.stage): \(failure.detail.prefix(200))")
            }
            throw error
        }
    }
    /// The parsed result of a list reply. Internal so tests can cover it.
    static func listResult(from data: Data) throws -> [InstalledApp] {
        guard let apps = try parse(data).apps else { throw Failure(stage: "reply", detail: "missing apps") }
        return apps
    }

    private final class ProgressBox: @unchecked Sendable {
        let handler: @Sendable (Phase) -> Void
        init(_ handler: @escaping @Sendable (Phase) -> Void) { self.handler = handler }
    }

    private static func runWithPortRetry<T>(_ work: (UInt16) async throws -> T) async throws -> T {
        let resolved = await RemotePairingPort.resolveWithStatus()
        do {
            return try await work(resolved.port)
        } catch let failure as Failure where ["connect", "pairing", "tunnel"].contains(failure.stage) {
            RemotePairingPort.invalidateCache()
            guard resolved.fromCache, !Task.isCancelled else { throw failure }
            let fresh = await RemotePairingPort.resolve(forceRefresh: true)
            do {
                return try await work(fresh)
            } catch let retryFailure as Failure where ["connect", "pairing", "tunnel"].contains(retryFailure.stage) {
                RemotePairingPort.invalidateCache()
                throw retryFailure
            }
        }
    }

    /// Runs one operation against a target. A nil target is this device,
    /// whose port is discovered (and re-discovered once on failure); an
    /// explicit target is used as resolved by the caller.
    private static func runTarget<T>(_ target: Target?, _ work: (Target) async throws -> T) async throws -> T {
        if let target { return try await work(target) }
        return try await runWithPortRetry { port in try await work(.thisDevice(port: port)) }
    }

    /// Installs `package`, replacing an installed copy in place. The package
    /// stays on this device; it is handed to the system installer directly.
    static func install(package: URL, bundleID: String, blockUpdates: Bool = false, target: Target? = nil,
                        progress: @escaping @Sendable (Phase) -> Void) async throws -> Outcome {
        guard isAvailable else { throw ToolError.message(AppText.text("当前版本不包含原生安装组件。")) }
        guard isSystemVersionSupported else { throw ToolError.message(AppText.text("原生安装需要 iOS 17.4 及以上系统。当前系统请改用「一键安装」或「本机证书」。")) }
        let token = try await acquireGate(waitForCancelled: true)
        defer { end(token: token) }
        var metadata: Data?
        if blockUpdates {
            guard let record = try blockedMetadata(of: package) else {
                throw ToolError.message(AppText.text("这个安装包没有购买记录，无法阻止 App Store 更新。"))
            }
            metadata = record
        }
        // Sending the package takes a while; keep running if the user leaves.
        final class BackgroundTokenBox: @unchecked Sendable {
            private let lock = NSLock()
            private var id: UIBackgroundTaskIdentifier = .invalid
            private var alreadyEnded = false
            func assign(_ value: UIBackgroundTaskIdentifier) {
                lock.lock()
                if alreadyEnded {
                    lock.unlock()
                    if value != .invalid {
                        if Thread.isMainThread {
                            MainActor.assumeIsolated { UIApplication.shared.endBackgroundTask(value) }
                        } else {
                            DispatchQueue.main.async { MainActor.assumeIsolated { UIApplication.shared.endBackgroundTask(value) } }
                        }
                    }
                    return
                }
                id = value
                lock.unlock()
            }
            func endIfNeeded() {
                lock.lock()
                alreadyEnded = true
                let current = id
                id = .invalid
                lock.unlock()
                guard current != .invalid else { return }
                if Thread.isMainThread {
                    MainActor.assumeIsolated { UIApplication.shared.endBackgroundTask(current) }
                } else {
                    DispatchQueue.main.sync { MainActor.assumeIsolated { UIApplication.shared.endBackgroundTask(current) } }
                }
            }
        }
        let bgBox = BackgroundTokenBox()
        let startedID = await UIApplication.shared.beginBackgroundTask(withName: "iPadn native installation") {
            cancelIfActive(token)
            bgBox.endIfNeeded()
        }
        bgBox.assign(startedID)
        defer { bgBox.endIfNeeded() }
        do {
            let outcome = try await runTarget(target) { target in
                try Task.checkCancellation()
                let body = try request(bundleID: bundleID, package: package, target: target, metadata: metadata)
                InstallLog.shared.add("native install started (\(target.label), port \(target.port))")
                return try await withTaskCancellationHandler {
                    try await runBlocking {
                        guard let installFunction else { throw ToolError.message(AppText.text("当前版本不包含原生安装组件。")) }
                        let box = Unmanaged.passRetained(ProgressBox(progress))
                        defer { box.release() }
                        let callback: ProgressFunction = { context, phase, done, total in
                            guard let context else { return }
                            let fraction = total > 0 ? min(1, Double(done) / Double(total)) : 0
                            let handler = Unmanaged<ProgressBox>.fromOpaque(context).takeUnretainedValue().handler
                            switch phase {
                            case 1: handler(.uploading(fraction))
                            case 2: handler(.installing(fraction))
                            default: handler(.connecting)
                            }
                        }
                        let reply = try decode(body.withCString { installFunction($0, callback, box.toOpaque()) }, targetKind: target.kind)
                        return Outcome(upgraded: reply.upgraded ?? false, after: reply.after)
                    }
                } onCancel: {
                    cancelIfActive(token)
                }
            }
            InstallLog.shared.add("native install finished (\(outcome.upgraded ? "upgrade" : "install"))")
            return outcome
        } catch {
            if let failure = error as? Failure { InstallLog.shared.add("native install failed at \(failure.stage): \(failure.detail.prefix(200))") }
            throw error
        }
    }

    /// Stops sending the package. An install the system already started continues.
    static func cancel() {
        gate.lock()
        let hasActive = running && activeToken != nil
        if hasActive { cancellingToken = activeToken }
        gate.unlock()
        cancelFunction?()
    }

    // MARK: On-device pairing

    enum PairingEvent: Equatable {
        /// Listening; advertise this port, service name and TXT record.
        case ready(port: Int, identifier: String, txt: [String: String])
        case connected
        case code(String)
    }
    private final class EventBox: @unchecked Sendable {
        let handler: @Sendable (PairingEvent) -> Void
        init(_ handler: @escaping @Sendable (PairingEvent) -> Void) { self.handler = handler }
    }
    /// Parses the ready event. Internal so tests can cover it.
    static func readyEvent(from data: Data) -> PairingEvent? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let port = object["port"] as? Int, (1...65535).contains(port),
              let identifier = object["identifier"] as? String, !identifier.isEmpty,
              let txt = object["txt"] as? [String: String] else { return nil }
        return .ready(port: port, identifier: identifier, txt: txt)
    }
    /// The pairing file in a successful pair reply. Internal so tests can cover it.
    static func pairingFile(fromReply data: Data) throws -> Data {
        _ = try parse(data)
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let encoded = object["pairing_file"] as? String, let file = Data(base64Encoded: encoded) else {
            throw Failure(stage: "reply", detail: "missing pairing file")
        }
        return file
    }

    /// Waits for the device to pair with iPadn and returns the new pairing
    /// file. Blocks until the user finishes in Settings, gives up or cancels.
    static func pair(name: String, events: @escaping @Sendable (PairingEvent) -> Void) async throws -> Data {
        guard pairingIsAvailable else { throw ToolError.message(AppText.text("当前版本不包含本机配对组件。")) }
        let token = try await acquireGate(waitForCancelled: true)
        defer { end(token: token) }
        let body = String(decoding: try JSONSerialization.data(withJSONObject: ["name": name]), as: UTF8.self)
        return try await withTaskCancellationHandler {
            try await runBlocking {
                guard let pairFunction, let freeFunction else { throw ToolError.message(AppText.text("当前版本不包含本机配对组件。")) }
                let box = Unmanaged.passRetained(EventBox(events))
                defer { box.release() }
                let callback: EventFunction = { context, kind, payload in
                    guard let context else { return }
                    let text = payload.map { String(cString: $0) } ?? ""
                    let handler = Unmanaged<EventBox>.fromOpaque(context).takeUnretainedValue().handler
                    switch kind {
                    case 0: if let event = NativeInstaller.readyEvent(from: Data(text.utf8)) { handler(event) }
                    case 1: handler(.connected)
                    case 2: handler(.code(text))
                    default: break
                    }
                }
                guard let reply = body.withCString({ pairFunction($0, callback, box.toOpaque()) }) else {
                    throw Failure(stage: "reply", detail: "no reply")
                }
                defer { freeFunction(reply) }
                return try pairingFile(fromReply: Data(String(cString: reply).utf8))
            }
        } onCancel: {
            cancelPairing()
        }
    }

    static func cancelPairing() { pairCancelFunction?() }

    // MARK: Apple TV pairing

    enum RemotePairingEvent: Equatable {
        /// Connected to the device's manual-pairing service.
        case connected
        /// The device is showing a PIN; ask the user for it and call
        /// `submitRemotePairingPIN`.
        case pinNeeded
    }

    struct RemotePairingResult: Equatable {
        let deviceName: String
        let deviceModel: String
        /// Non-reversible key telling paired devices apart; not a UDID.
        let peerKey: String
        let pairingFile: Data
    }

    private final class RemoteEventBox: @unchecked Sendable {
        let handler: @Sendable (RemotePairingEvent) -> Void
        init(_ handler: @escaping @Sendable (RemotePairingEvent) -> Void) { self.handler = handler }
    }

    /// Parses a successful remote-pairing reply. Internal so tests can cover it.
    static func remotePairingResult(fromReply data: Data) throws -> RemotePairingResult {
        _ = try parse(data, targetKind: .appleTV)
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let name = object["device_name"] as? String, !name.isEmpty,
              let peerKey = object["peer_key"] as? String, !peerKey.isEmpty,
              let encoded = object["pairing_file"] as? String,
              let file = Data(base64Encoded: encoded) else {
            throw Failure(stage: "reply", detail: "missing pairing result", targetKind: .appleTV)
        }
        return RemotePairingResult(deviceName: name,
                                   deviceModel: object["device_model"] as? String ?? "",
                                   peerKey: peerKey, pairingFile: file)
    }

    /// Pairs with an Apple TV at `host`:`port` (its manual-pairing service,
    /// found by discovery). The TV shows a PIN; the `pinNeeded` event asks
    /// the caller to collect it and hand it to `submitRemotePairingPIN`.
    /// Blocks until pairing completes, fails, times out or is cancelled.
    static func pairRemote(host: String, port: UInt16,
                           events: @escaping @Sendable (RemotePairingEvent) -> Void) async throws -> RemotePairingResult {
        guard remotePairingIsAvailable else { throw ToolError.message(AppText.text("当前版本不包含 Apple TV 配对组件。")) }
        guard isSystemVersionSupported else { throw ToolError.message(AppText.text("原生安装需要 iOS 17.4 及以上系统。当前系统请改用「一键安装」或「本机证书」。")) }
        let token = try await acquireGate(waitForCancelled: true)
        defer { end(token: token) }
        let body = String(decoding: try JSONSerialization.data(withJSONObject:
            ["host": host, "port": Int(port), "hostname": remotePairingHostLabel]), as: UTF8.self)
        InstallLog.shared.add("apple tv pairing started (port \(port))")
        do {
            let result = try await withTaskCancellationHandler {
                try await runBlocking {
                    guard let pairRemoteFunction, let freeFunction else {
                        throw ToolError.message(AppText.text("当前版本不包含 Apple TV 配对组件。"))
                    }
                    let box = Unmanaged.passRetained(RemoteEventBox(events))
                    defer { box.release() }
                    let callback: EventFunction = { context, kind, _ in
                        guard let context else { return }
                        let handler = Unmanaged<RemoteEventBox>.fromOpaque(context).takeUnretainedValue().handler
                        switch kind {
                        case 0: handler(.connected)
                        case 1: handler(.pinNeeded)
                        default: break
                        }
                    }
                    guard let reply = body.withCString({ pairRemoteFunction($0, callback, box.toOpaque()) }) else {
                        throw Failure(stage: "reply", detail: "no reply", targetKind: .appleTV)
                    }
                    defer { freeFunction(reply) }
                    return try remotePairingResult(fromReply: Data(String(cString: reply).utf8))
                }
            } onCancel: {
                cancelRemotePairing()
            }
            InstallLog.shared.add("apple tv pairing finished")
            return result
        } catch {
            if let failure = error as? Failure {
                InstallLog.shared.add("apple tv pairing failed at \(failure.stage): \(failure.detail.prefix(200))")
            }
            throw error
        }
    }

    /// The PIN the TV shows is exactly six digits; anything else must never
    /// reach the pairing library.
    static func isValidRemotePairingPIN(_ pin: String) -> Bool {
        pin.count == 6 && pin.allSatisfy { $0.isASCII && $0.isNumber }
    }

    /// Stable per-install host label for remote pairing. The pairing file
    /// identifier derives from it, so it must not be the same for every
    /// install of the app.
    static var remotePairingHostLabel: String {
        let key = "appletv.hostLabel"
        if let label = UserDefaults.standard.string(forKey: key) { return label }
        let label = "iPadn-" + UUID().uuidString.prefix(8)
        UserDefaults.standard.set(label, forKey: key)
        return label
    }

    /// Hands the PIN shown on the TV to the pairing waiting for it.
    @discardableResult
    static func submitRemotePairingPIN(_ pin: String) -> Bool {
        guard isValidRemotePairingPIN(pin) else { return false }
        guard let pairRemoteSubmitPinFunction else { return false }
        return pin.withCString { pairRemoteSubmitPinFunction($0) } == 1
    }

    static func cancelRemotePairing() { pairRemoteCancelFunction?() }

    /// Whether a `_remotepairing._tcp` advertisement belongs to the device
    /// this pairing file was made with. A hint for picking the endpoint;
    /// pair-verify still decides trust.
    static func authTagMatches(pairingFileURL: URL, identifier: String, authTag: String) async -> Bool {
        guard let authTagMatchesFunction, let freeFunction else { return false }
        let body = String(decoding: (try? JSONSerialization.data(withJSONObject:
            ["pairing_file": pairingFileURL.path, "identifier": identifier, "auth_tag": authTag])) ?? Data(),
            as: UTF8.self)
        return await withCheckedContinuation { continuation in
            let thread = Thread {
                let matches = body.withCString { authTagMatchesFunction($0) }.map { reply -> Bool in
                    defer { freeFunction(reply) }
                    guard let object = try? JSONSerialization.jsonObject(
                        with: Data(String(cString: reply).utf8)) as? [String: Any] else { return false }
                    return object["matches"] as? Bool ?? false
                } ?? false
                continuation.resume(returning: matches)
            }
            thread.name = "iPadn.NativeInstaller.authTag"
            thread.stackSize = blockingStackSize
            thread.start()
        }
    }

    // MARK: Messages

    static func message(stage: String, detail: String, targetKind: Target.Kind = .thisDevice) -> String {
        let lowered = detail.lowercased()
        let appleTV = targetKind == .appleTV
        switch stage {
        case "connect":
            return appleTV
                ? AppText.text("无法连接 Apple TV。请确认它已开机、与 iPhone 在同一 Wi-Fi 网络下，然后重试。")
                : AppText.text("无法连接本机安装服务。请先在 LocalDevVPN 中点按连接，并保持 Wi-Fi 开启；如果正在使用其他代理或 VPN，需要先切换到 LocalDevVPN。")
        case "pairing_file":
            return AppText.text("无法读取配对文件，请重新导入。")
        case "pairing" where lowered.contains("pair-verify") || lowered.contains("auth") || lowered.contains("srp"):
            return AppText.text("配对没有完成。请确认输入的配对码正确，然后重试。")
        case "pairing":
            return appleTV
                ? AppText.text("Apple TV 没有接受这份配对。配对可能已失效，请移除后重新配对，并确认配对时停留在「遥控器与设备」页面。")
                : AppText.text("系统没有接受这份配对文件。配对文件可能已失效（系统更新、还原或重新信任电脑之后），请在电脑上重新生成并导入。")
        case "tunnel":
            return appleTV
                ? AppText.text("已连接 Apple TV，但无法建立安装通道。请确认它已开机并停留在主屏幕，然后重试。")
                : AppText.text("已连接但无法建立安装通道。请确认设备已解锁，然后重试。")
        case "lookup":
            return AppText.text("无法读取设备上的应用信息，请重试。")
        case "listen", "accept":
            return AppText.text("无法开始配对，请确认已允许 iPadn 访问本地网络，然后重试。")
        case "timeout":
            return appleTV
                ? AppText.text("等待配对超时。请重新开始，在 Apple TV 上打开「设置 › 遥控器与设备 › 遥控器 App 与设备」并停留在该页面，输入电视上显示的配对码。")
                : AppText.text("等待配对超时。请重新开始，并在 5 分钟内于「设置」中完成配对。")
        case "package":
            return AppText.text("无法读取安装包文件，请重新下载。")
        case "upload":
            if lowered.contains("nospace") || lowered.contains("no space") { return AppText.text("设备存储空间不足，无法安装。") }
            return appleTV
                ? AppText.text("安装包传输中断，请确认 Apple TV 与 iPhone 仍在同一 Wi-Fi 网络下后重试。")
                : AppText.text("安装包传输中断，请保持 LocalDevVPN 连接后重试。")
        case "install":
            if lowered.contains("applicationverificationfailed") || lowered.contains("verification") {
                return AppText.text("系统无法验证这个安装包。请确认它是用当前登录设备 App Store 的账号获取的，或重新下载。")
            }
            if lowered.contains("downgrade") { return AppText.text("设备上已安装更新的版本，系统不允许降级覆盖。") }
            if lowered.contains("notenoughspace") || lowered.contains("no space") { return AppText.text("设备存储空间不足，无法安装。") }
            return detail.isEmpty ? AppText.text("系统安装失败：未知错误")
                : AppText.text("系统安装失败：\(String(detail.prefix(160)))")
        default:
            return detail.isEmpty ? AppText.text("原生安装失败（\(stage)）")
                : AppText.text("原生安装失败（\(stage)）：\(String(detail.prefix(160)))")
        }
    }
}

extension ToolSettings {
    /// Native installation is chosen and this build can do it.
    var usesNativeInstallation: Bool { nativeInstallation && NativeInstaller.isAvailable }
    var installationMethodTitle: String {
        usesNativeInstallation ? AppText.text("原生安装") : automaticInstallation ? AppText.text("一键安装")
            : localInstallation ? AppText.text("本机证书") : AppText.text("代理服务")
    }
}

/// Finds the port of this device's remote pairing service. The system picks it
/// at boot and advertises it over Bonjour; it is not fixed. Caches discovered
/// ports briefly and invalidates on network/foreground changes or connect failures.
enum RemotePairingPort {
    struct CachedEntry: Equatable {
        let port: UInt16
        let fromDiscovery: Bool
        let resolvedAt: Date
    }

    final class Cache: @unchecked Sendable {
        private let lock = NSLock()
        private var entry: CachedEntry?
        private var inFlight: Task<(port: UInt16, fromCache: Bool), Never>?
        private let discoveryTTL: TimeInterval
        private let fallbackTTL: TimeInterval

        init(discoveryTTL: TimeInterval = 60, fallbackTTL: TimeInterval = 8) {
            self.discoveryTTL = discoveryTTL
            self.fallbackTTL = fallbackTTL
        }

        func freshEntry(now: Date = Date()) -> CachedEntry? {
            lock.lock(); defer { lock.unlock() }
            guard let entry else { return nil }
            let limit = entry.fromDiscovery ? discoveryTTL : fallbackTTL
            if now.timeIntervalSince(entry.resolvedAt) < limit { return entry }
            self.entry = nil
            return nil
        }

        func store(port: UInt16, fromDiscovery: Bool, now: Date = Date()) {
            lock.lock(); defer { lock.unlock() }
            entry = CachedEntry(port: port, fromDiscovery: fromDiscovery, resolvedAt: now)
        }

        func invalidate() {
            lock.lock(); defer { lock.unlock() }
            entry = nil
        }

        func existingTask() -> Task<(port: UInt16, fromCache: Bool), Never>? {
            lock.lock(); defer { lock.unlock() }
            return inFlight
        }

        func setTask(_ task: Task<(port: UInt16, fromCache: Bool), Never>?) {
            lock.lock(); defer { lock.unlock() }
            inFlight = task
        }
    }

    private static let cache: Cache = {
        let store = Cache()
        NotificationCenter.default.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: nil) { _ in
            store.invalidate()
        }
        return store
    }()

    static func invalidateCache() { cache.invalidate() }

    static func normalizedAddress(_ raw: String) -> String {
        var candidate = raw.split(separator: "%", maxSplits: 1).first.map(String.init) ?? raw
        candidate = candidate.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if candidate.hasPrefix("::ffff:") {
            candidate = String(candidate.dropFirst(7))
        }
        var v4 = in_addr()
        if inet_pton(AF_INET, candidate, &v4) == 1 {
            var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            if inet_ntop(AF_INET, &v4, &buffer, socklen_t(buffer.count)) != nil {
                return String(cString: buffer)
            }
        }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, candidate, &v6) == 1 {
            var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            if inet_ntop(AF_INET6, &v6, &buffer, socklen_t(buffer.count)) != nil {
                let canonical = String(cString: buffer).lowercased()
                if canonical.hasPrefix("::ffff:") {
                    return String(canonical.dropFirst(7))
                }
                return canonical
            }
        }
        return candidate
    }

    static func localInterfaceAddresses() -> Set<String> {
        var result: Set<String> = ["127.0.0.1", "::1"]
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return result }
        defer { freeifaddrs(list) }
        for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
            guard let address = pointer.pointee.ifa_addr else { continue }
            let family = Int32(address.pointee.sa_family)
            guard family == AF_INET || family == AF_INET6 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                let normalized = normalizedAddress(String(cString: host))
                if !normalized.isEmpty { result.insert(normalized) }
            }
        }
        return result
    }

    static func isLocalAddress(_ host: String, localAddresses: Set<String>) -> Bool {
        let normalized = normalizedAddress(host)
        guard !normalized.isEmpty else { return false }
        if normalized == "127.0.0.1" || normalized == "::1" || normalized == "localhost" {
            return true
        }
        if normalized.hasPrefix("127.") { return true }
        return localAddresses.contains(normalized)
    }

    private static func hostAddress(from host: NWEndpoint.Host) -> String? {
        switch host {
        case .ipv4(let address): return "\(address)"
        case .ipv6(let address): return "\(address)"
        case .name(let name, _): return name
        @unknown default: return nil
        }
    }

    private final class Search: @unchecked Sendable {
        private let queue = DispatchQueue(label: "app.local.iPadn.remote-pairing-port")
        private let localAddresses = RemotePairingPort.localInterfaceAddresses()
        private var browser: NWBrowser?
        private var connection: NWConnection?
        private var activeEndpointKey: String?
        private var rejectedEndpoints: Set<String> = []
        private var loggedRejectedPeer = false
        private var continuation: CheckedContinuation<UInt16?, Never>?
        private var cancelled = false
        private var finished = false
        private var loopbackChosen = false

        func run(timeout: TimeInterval) async -> UInt16? {
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    queue.async {
                        if self.cancelled {
                            continuation.resume(returning: nil)
                            return
                        }
                        self.continuation = continuation
                        self.start()
                        self.queue.asyncAfter(deadline: .now() + timeout) { self.finish(nil) }
                    }
                }
            } onCancel: {
                queue.async {
                    self.cancelled = true
                    self.finish(nil)
                }
            }
        }
        private func start() {
            let parameters = NWParameters.tcp
            parameters.includePeerToPeer = true
            let browser = NWBrowser(for: .bonjour(type: "_remotepairing._tcp", domain: "local."), using: parameters)
            self.browser = browser
            browser.browseResultsChangedHandler = { [weak self] results, _ in
                guard let self, self.continuation != nil else { return }
                // Other devices on the network advertise the same service;
                // this device's own record is the one seen on loopback (or
                // resolving to one of this device's own local addresses).
                let services = results.filter { if case .service = $0.endpoint { return true }; return false }
                let own = services.first { $0.interfaces.contains { $0.type == .loopback || $0.name.hasPrefix("lo") } }
                let nonRejected = services.filter { !self.rejectedEndpoints.contains(String(describing: $0.endpoint)) }
                let fallback = nonRejected.count == 1 ? nonRejected.first : nil
                guard let chosen = own ?? fallback,
                      self.connection == nil || (own != nil && !self.loopbackChosen) else { return }
                self.loopbackChosen = own != nil
                self.activeEndpointKey = String(describing: chosen.endpoint)
                self.connection?.cancel()
                let connection = NWConnection(to: chosen.endpoint, using: parameters)
                self.connection = connection
                connection.stateUpdateHandler = { [weak self, weak connection] state in
                    guard let self, let connection, self.connection === connection else { return }
                    switch state {
                    case .ready, .waiting, .preparing:
                        self.handleResolvedEndpoint(connection.currentPath?.remoteEndpoint, connection: connection)
                    default: break
                    }
                }
                connection.pathUpdateHandler = { [weak self, weak connection] path in
                    guard let self, let connection, self.connection === connection else { return }
                    self.handleResolvedEndpoint(path.remoteEndpoint, connection: connection)
                }
                connection.start(queue: self.queue)
            }
            browser.stateUpdateHandler = { [weak self] state in
                if case .failed = state { self?.finish(nil) }
            }
            browser.start(queue: queue)
        }
        private func handleResolvedEndpoint(_ endpoint: NWEndpoint?, connection: NWConnection) {
            guard case .hostPort(let host, let port) = endpoint, port.rawValue != 0 else { return }
            if loopbackChosen {
                finish(port.rawValue)
                return
            }
            if let address = RemotePairingPort.hostAddress(from: host),
               RemotePairingPort.isLocalAddress(address, localAddresses: localAddresses) {
                finish(port.rawValue)
                return
            }
            if let key = activeEndpointKey {
                rejectedEndpoints.insert(key)
            }
            activeEndpointKey = nil
            connection.cancel()
            if self.connection === connection {
                self.connection = nil
            }
            if !loggedRejectedPeer {
                loggedRejectedPeer = true
                InstallLog.shared.add("remote pairing port: ignored non-local endpoint (port \(port.rawValue))")
            }
        }
        private func finish(_ port: UInt16?) {
            guard !finished else { return }
            finished = true
            let pending = continuation
            self.continuation = nil
            browser?.cancel(); connection?.cancel()
            pending?.resume(returning: port)
        }
    }

    static func resolveWithStatus(timeout: TimeInterval = 2.5, forceRefresh: Bool = false) async -> (port: UInt16, fromCache: Bool) {
        if !forceRefresh, let cached = cache.freshEntry() {
            return (cached.port, true)
        }
        if !forceRefresh, let existing = cache.existingTask() {
            return await existing.value
        }
        let task = Task<(port: UInt16, fromCache: Bool), Never> {
            defer { cache.setTask(nil) }
            let found = await Search().run(timeout: timeout)
            guard !Task.isCancelled else { return (NativeInstaller.fallbackPort, false) }
            let port = found ?? NativeInstaller.fallbackPort
            cache.store(port: port, fromDiscovery: found != nil)
            InstallLog.shared.add("remote pairing port: " + (found.map { "\($0) (discovered)" } ?? "\(NativeInstaller.fallbackPort) (default)"))
            return (port, false)
        }
        cache.setTask(task)
        return await task.value
    }

    static func resolve(timeout: TimeInterval = 2.5, forceRefresh: Bool = false) async -> UInt16 {
        await resolveWithStatus(timeout: timeout, forceRefresh: forceRefresh).port
    }
}
