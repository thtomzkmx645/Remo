import AppKit
import ApplicationServices
import CoreImage
import CoreImage.CIFilterBuiltins
import Observation
import os
import ServiceManagement

private let log = Logger(subsystem: "app.remo.mac", category: "app")

/// 菜单栏和配对窗口用到的状态。只在主线程读写。
@Observable
final class AppModel {
    static let shared = AppModel()

    private(set) var devices: [ConnectedDevice] = []
    private(set) var accessibilityGranted = AXIsProcessTrusted()
    private(set) var launchAtLogin = SMAppService.mainApp.status == .enabled
    private(set) var macName = MacIdentity.computerName
    private(set) var modelName = MacIdentity.cachedModelName
    /// TCP 监听端口；nil 表示还没开始监听
    private(set) var port: UInt16?
    private(set) var pairingURL = ""
    private(set) var qrImage: CGImage?
    /// 灵动岛推送接通了没有
    private(set) var pushStatus: IslandPusher.Status = .noKey

    @ObservationIgnored private let server = RemoServer()
    @ObservationIgnored private var secret = Data()
    @ObservationIgnored private var started = false
    @ObservationIgnored private var axTimer: Timer?
    @ObservationIgnored private var appsChangeWork: DispatchWorkItem?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    var hostName: String { MacIdentity.localHostName }

    /// 选开发者网站下载的 AuthKey_XXXXXXXXXX.p8 导入（只存在本机）
    func importPushKey() {
        let panel = NSOpenPanel()
        panel.title = "选择 APNs 推送密钥"
        panel.message = "选开发者网站「Keys」里下载的 AuthKey_XXXXXXXXXX.p8（不要改文件名）"
        panel.prompt = "导入"
        panel.allowedContentTypes = [.init(filenameExtension: "p8") ?? .data]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        NSApp.activate()
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try server.pusher.importKey(from: url)
            pushStatus = server.pusher.status
        } catch {
            log.error("导入推送密钥失败：\(error.localizedDescription, privacy: .public)")
            let alert = NSAlert()
            alert.messageText = "没能导入推送密钥"
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
    }

    func testPush() { server.pusher.test() }

    func start(promptForAccessibility: Bool) {
        guard !started else { return }
        started = true

        accessibilityGranted = AXIsProcessTrustedWithOptions(
            ["AXTrustedCheckOptionPrompt": promptForAccessibility] as CFDictionary)
        secret = PairingStore.loadOrCreateSecret()
        updatePairing()

        server.onDevicesChanged = { [weak self] in self?.devices = $0 }
        server.pusher.onStatus = { [weak self] in self?.pushStatus = $0 }
        pushStatus = server.pusher.status
        server.onPortChanged = { [weak self] port in
            guard let self else { return }
            self.port = port
            if let port { PairingStore.lastPort = port }
            self.updatePairing()
        }
        server.start(secret: secret, macID: PairingStore.macID, serviceName: macName, modelName: modelName)

        observeWorkspace()
        if let app = NSWorkspace.shared.frontmostApplication { frontAppChanged(app) }

        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in self?.refreshAccessibility() }
        RunLoop.main.add(timer, forMode: .common)
        axTimer = timer

        MacIdentity.refreshModelName { [weak self] name in
            guard let self else { return }
            self.modelName = name
            self.server.setModelName(name)
        }
    }

    // MARK: - 操作

    /// 换新密钥：已配对的 iPhone 全部失效，需要重新扫码
    func resetPairing() {
        secret = PairingStore.resetSecret()
        port = nil
        updatePairing()
        server.reset(secret: secret)
        log.notice("已重置配对")
    }

    func copyPairingLink() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(pairingURL, forType: .string)
    }

    func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    func setLaunchAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            log.error("登录时启动设置失败：\(error.localizedDescription, privacy: .public)")
        }
        if SMAppService.mainApp.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
        refreshStatus()
    }

    /// 菜单打开时刷新一下（权限、登录项、电脑名都可能在别处改过）
    func refreshStatus() {
        launchAtLogin = SMAppService.mainApp.status == .enabled
        refreshAccessibility()
        let name = MacIdentity.computerName
        if name != macName { macName = name; updatePairing() }
    }

    // MARK: - 内部

    private func refreshAccessibility() {
        let granted = AXIsProcessTrusted()
        guard granted != accessibilityGranted else { return }
        accessibilityGranted = granted
        server.setAccessibility(granted: granted)
    }

    private func updatePairing() {
        let url = PairingStore.pairingInfo(secret: secret, port: port).url.absoluteString
        guard url != pairingURL else { return }
        pairingURL = url
        qrImage = Self.qrCode(url)
    }

    private func observeWorkspace() {
        let nc = NSWorkspace.shared.notificationCenter
        observers.append(nc.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
                                        object: nil, queue: .main) { [weak self] note in
            if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication {
                self?.frontAppChanged(app)
            }
        })
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            observers.append(nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.scheduleAppsChanged()
            })
        }
    }

    private func frontAppChanged(_ app: NSRunningApplication) {
        guard let id = app.bundleIdentifier else { return }
        server.setFrontApp(bundleID: id, name: app.localizedName ?? id)
    }

    /// 应用连续启动/退出时合并成一次
    private func scheduleAppsChanged() {
        appsChangeWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.server.appsChanged() }
        appsChangeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    private static func qrCode(_ text: String) -> CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let image = filter.outputImage else { return nil }
        return CIContext(options: [.useSoftwareRenderer: false]).createCGImage(image, from: image.extent)
    }
}
