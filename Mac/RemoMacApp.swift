import AppKit
import SwiftUI

@main
enum RemoMain {
    static func main() {
        let args = CommandLine.arguments

        // 自动化测试用：打印配对链接后退出（端口取正在运行的实例最近一次监听的端口）
        if args.contains("--print-pairing-url") {
            let info = PairingStore.pairingInfo(secret: PairingStore.loadOrCreateSecret(),
                                                port: PairingStore.lastPort ?? Remo.preferredPort)
            print(info.url.absoluteString)
            exit(0)
        }

        // 只允许一个实例，否则两个实例会抢同一个端口和 Bonjour 名字
        let bundleID = Bundle.main.bundleIdentifier ?? "app.remo.mac"
        if let other = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .first(where: { $0.processIdentifier != getpid() && !$0.isTerminated }) {
            FileHandle.standardError.write(Data("Remo 已经在运行（pid \(other.processIdentifier)），退出。\n".utf8))
            exit(0)
        }

        RemoMacApp.main()
    }
}

struct RemoMacApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var model = AppModel.shared

    var body: some Scene {
        MenuBarExtra {
            MenuContentView()
                .environment(model)
        } label: {
            Image(systemName: "cursorarrow.rays")
        }
        .menuBarExtraStyle(.window)

        Window("配对新 iPhone", id: PairingView.windowID) {
            PairingView()
                .environment(model)
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)
        .defaultPosition(.center)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        AppModel.shared.start(promptForAccessibility: !CommandLine.arguments.contains("--no-prompt"))
    }
}
