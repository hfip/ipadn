import Combine
import SwiftUI

/// Pairing and connection state for Apple TV settings. Mirrors the guided
/// flow: open the TV's manual-pairing screen, pick the TV when it appears,
/// type the PIN the TV shows, then verify by listing its apps.
@MainActor
final class AppleTVPairingModel: ObservableObject {
    enum Phase: Equatable {
        case idle
        case connecting(String)
        case waitingForPIN(String)
        case finishing(String)
        case finished(String)
        case failed(String)
        var isActive: Bool {
            switch self {
            case .connecting, .waitingForPIN, .finishing: return true
            default: return false
            }
        }
    }

    @Published private(set) var devices: [AppleTVDevice] = []
    @Published private(set) var phase: Phase = .idle
    @Published var pin = ""
    @Published private(set) var checkingID: String?
    @Published private(set) var installedApps: [String: [NativeInstaller.InstalledApp]] = [:]
    @Published var issue: String?

    let discovery = AppleTVDiscovery()
    private var discoveryCancellable: AnyCancellable?
    private var pairTask: Task<Void, Never>?

    init() {
        // Forward discovery changes so the view redraws as TVs appear.
        discoveryCancellable = discovery.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
    }
    private var checkTask: Task<Void, Never>?

    func refresh() {
        devices = AppleTVDeviceStore.load()
    }

    func startSearch() {
        guard !phase.isActive else { return }
        phase = .idle
        discovery.startManualPairingSearch()
    }

    func stopSearch() {
        discovery.stop()
    }

    func pair(with discovered: DiscoveredAppleTV) {
        guard !phase.isActive else { return }
        UX.feedback()
        discovery.stop()
        pin = ""
        phase = .connecting(discovered.name)
        InstallLog.shared.add("apple tv pairing selected (\(discovered.addressKind), port \(discovered.port))")
        pairTask = Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await NativeInstaller.pairRemote(host: discovered.host, port: discovered.port) { [weak self] event in
                    Task { @MainActor in
                        guard let self, self.phase.isActive else { return }
                        if event == .pinNeeded { self.phase = .waitingForPIN(discovered.name) }
                    }
                }
                let device = try AppleTVDeviceStore.record(result)
                AppleTVDeviceStore.selectedID = device.id
                refresh()
                phase = .finished(device.name)
                // Prove the pairing end to end right away: resolve the TV's
                // install endpoint and list its apps, read-only.
                await check(device)
            } catch is CancellationError {
                phase = .idle
            } catch {
                phase = .failed(error.localizedDescription)
            }
            pairTask = nil
        }
    }

    func submitPIN() {
        let code = pin.trimmingCharacters(in: .whitespacesAndNewlines)
        guard NativeInstaller.isValidRemotePairingPIN(code) else { return }
        if case .waitingForPIN(let name) = phase { phase = .finishing(name) }
        if !NativeInstaller.submitRemotePairingPIN(code) {
            phase = .failed(AppText.text("配对已结束，请重新开始。"))
        }
        pin = ""
    }

    func cancelPairing() {
        NativeInstaller.cancelRemotePairing()
        pairTask?.cancel()
        phase = .idle
        pin = ""
    }

    /// Resolves the TV's current endpoint and lists its installed apps.
    /// Read-only: nothing on the TV changes.
    func check(_ device: AppleTVDevice) async {
        guard checkingID == nil else { return }
        checkingID = device.id
        defer { checkingID = nil }
        do {
            let target = try await AppleTVDiscovery.target(for: device)
            let apps = try await NativeInstaller.installedApps(target: target)
            installedApps[device.id] = apps.sorted {
                ($0.name ?? $0.bundleID ?? "").localizedCaseInsensitiveCompare($1.name ?? $1.bundleID ?? "") == .orderedAscending
            }
            refresh()
        } catch is CancellationError {
        } catch {
            issue = error.localizedDescription
        }
    }

    func checkInBackground(_ device: AppleTVDevice) {
        checkTask?.cancel()
        checkTask = Task { [weak self] in await self?.check(device) }
    }

    func remove(_ device: AppleTVDevice) {
        do {
            try AppleTVDeviceStore.remove(device)
            installedApps[device.id] = nil
            refresh()
        } catch {
            issue = error.localizedDescription
        }
    }

    func select(_ device: AppleTVDevice) {
        AppleTVDeviceStore.selectedID = device.id
        refresh()
    }
}

struct AppleTVSettingsView: View {
    @EnvironmentObject private var store: ToolStore
    @StateObject private var model = AppleTVPairingModel()
    @State private var removing: AppleTVDevice?
    @FocusState private var pinFocused: Bool

    var body: some View {
        Form {
            if !NativeInstaller.remotePairingIsAvailable {
                Section { InlineIssue(message: AppText.text("当前版本不包含 Apple TV 配对组件。")) }
            } else if !NativeInstaller.isSystemVersionSupported {
                Section { InlineIssue(message: AppText.text("原生安装需要 iOS 17.4 及以上系统。当前系统请改用「一键安装」或「本机证书」。")) }
            }

            Section {
                guideRow(1, "在 Apple TV 上打开「设置 › 遥控器与设备 › 遥控器 App 与设备」", "停留在该页面，不要退出")
                guideRow(2, "确认 Apple TV 与 iPhone 在同一 Wi-Fi 网络下", "并允许 iPadn 访问本地网络")
                guideRow(3, "在下方选择你的 Apple TV", "出现可能需要 10–45 秒")
                guideRow(4, "输入电视上显示的配对码", "配对完成后会自动检查连接并列出电视上的应用")
            } header: { Text("与 Apple TV 配对") } footer: {
                Text("配对后可以直接把 App Store 的 tvOS 应用安装到这台 Apple TV，无需电脑。配对文件只保存在这台 iPhone 上，不要分享给他人。")
            }

            pairingSection
            pairedSection
        }
        .toolPage()
        .navigationTitle("Apple TV")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            model.refresh()
            if NativeInstaller.remotePairingIsAvailable { model.startSearch() }
        }
        .onDisappear {
            model.stopSearch()
            if model.phase.isActive { model.cancelPairing() }
        }
        .compatibleOnChange(of: model.phase) { phase in
            if case .waitingForPIN = phase { pinFocused = true }
            if case .finished(let name) = phase {
                store.infoMessage = AppText.text("已与 \(name) 配对。")
            }
        }
        .actionConfirmation(isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                            title: "移除这台 Apple TV？",
                            message: "配对文件会被删除，之后安装到这台电视需要重新配对。",
                            confirmTitle: "移除", destructive: true) {
            if let removing { model.remove(removing) }
            removing = nil
        }
        .alert("Apple TV", isPresented: Binding(get: { model.issue != nil }, set: { if !$0 { model.issue = nil } })) {
            Button("知道了", role: .cancel) { model.issue = nil }
        } message: { Text(model.issue ?? "") }
    }

    @ViewBuilder
    private var pairingSection: some View {
        Section {
            switch model.phase {
            case .connecting(let name):
                HStack { ProgressView(); Text("正在连接 \(name)…") }
                cancelButton
            case .waitingForPIN(let name):
                Text("输入 \(name) 上显示的配对码").font(.subheadline).foregroundStyle(.secondary)
                HStack {
                    TextField("配对码", text: $model.pin)
                        .keyboardType(.numberPad)
                        .textContentType(.oneTimeCode)
                        .font(.title3.monospacedDigit())
                        .focused($pinFocused)
                        .accessibilityIdentifier("appletv.pin")
                    Button("配对") { model.submitPIN() }
                        .disabled(!NativeInstaller.isValidRemotePairingPIN(
                            model.pin.trimmingCharacters(in: .whitespaces)))
                        .accessibilityIdentifier("appletv.pin-submit")
                }
                cancelButton
            case .finishing(let name):
                HStack { ProgressView(); Text("正在与 \(name) 完成配对…") }
                cancelButton
            case .finished(let name):
                Label("已与 \(name) 配对", systemImage: "checkmark.circle.fill")
            case .failed(let message):
                Label(message, systemImage: "exclamationmark.triangle")
                    .fixedSize(horizontal: false, vertical: true)
                searchButton
            case .idle:
                if model.discovery.searching {
                    HStack { ProgressView(); Text("正在查找 Apple TV…") }
                    if model.discovery.manualDevices.isEmpty {
                        Text("没有出现时，请确认电视停留在「遥控器 App 与设备」页面，并与 iPhone 在同一 Wi-Fi 网络下。")
                            .font(.footnote).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } else {
                    searchButton
                }
                ForEach(model.discovery.manualDevices) { discovered in
                    Button { model.pair(with: discovered) } label: {
                        Label(discovered.name, systemImage: "appletv")
                    }
                    .accessibilityIdentifier("appletv.discovered")
                }
            }
        } header: { Text("附近的 Apple TV") }
    }

    private var searchButton: some View {
        Button { model.startSearch() } label: {
            Label("重新查找", systemImage: "magnifyingglass")
        }
        .disabled(!NativeInstaller.remotePairingIsAvailable)
        .accessibilityIdentifier("appletv.search")
    }

    private var cancelButton: some View {
        Button("取消配对", role: .destructive) { model.cancelPairing() }
            .accessibilityIdentifier("appletv.pairing-cancel")
    }

    @ViewBuilder
    private var pairedSection: some View {
        if !model.devices.isEmpty {
            Section {
                ForEach(model.devices) { device in
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Label(device.name, systemImage: "appletv.fill")
                            if AppleTVDeviceStore.selectedID == device.id {
                                Text("默认").font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if model.checkingID == device.id { ProgressView() }
                        }
                        if !device.model.isEmpty {
                            Text(device.model).font(.footnote).foregroundStyle(.secondary)
                        }
                        HStack(spacing: 16) {
                            Button("检查连接") { model.checkInBackground(device) }
                                .disabled(model.checkingID != nil)
                                .accessibilityIdentifier("appletv.check")
                            if AppleTVDeviceStore.selectedID != device.id {
                                Button("设为默认") { model.select(device) }
                            }
                            Button("移除配对", role: .destructive) { removing = device }
                                .accessibilityIdentifier("appletv.remove")
                        }
                        .font(.subheadline)
                        if let apps = model.installedApps[device.id] {
                            Text("电视上已安装 \(apps.count) 个应用")
                                .font(.footnote).foregroundStyle(.secondary)
                            ForEach(Array(apps.prefix(30).enumerated()), id: \.offset) { _, app in
                                HStack {
                                    Text(app.name ?? app.bundleID ?? "")
                                        .font(.footnote).lineLimit(1)
                                    Spacer()
                                    if let version = app.version {
                                        Text(version).font(.footnote).foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                    }
                    .padding(.vertical, 2)
                }
            } header: { Text("已配对的 Apple TV") } footer: {
                Text("检查连接会列出电视上已安装的应用，不会更改电视上的任何内容。")
            }
        }
    }

    private func guideRow(_ number: Int, _ title: LocalizedStringKey, _ detail: LocalizedStringKey) -> some View {
        HStack(alignment: .top, spacing: 12) {
            ZStack {
                Circle().fill(UX.tint).frame(width: 26, height: 26)
                Text("\(number)").font(.caption.weight(.bold)).foregroundStyle(UX.onAccent)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.body)
                Text(detail).font(.footnote).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}
