import AVFoundation
import SwiftUI
import VisionKit

/// 添加 Mac：扫 Mac 上 Remo 显示的二维码，或者粘贴配对链接
struct PairingView: View {
    @Environment(Store.self) private var store
    @Environment(MacLink.self) private var link
    @Environment(\.dismiss) private var dismiss
    @State private var pasted = ""
    @State private var error: String?
    @State private var paired = false
    @State private var cameraDenied = false
    @State private var scannerReady = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 18) {
                    scanner
                    steps
                    pasteBox
                    if !link.discovered.isEmpty { nearby }
                }
                .padding(16)
            }
            .background(Color.pageBackground)
            .navigationTitle("添加 Mac")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } } }
            .sensoryFeedback(.success, trigger: paired)
            .task { await checkCamera() }
        }
    }

    @ViewBuilder private var scanner: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 30, style: .continuous).fill(Color.black)
            if scannerReady {
                QRScanner { code in handle(code) }
                    .clipShape(.rect(cornerRadius: 30, style: .continuous))
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .strokeBorder(.white.opacity(0.85), style: StrokeStyle(lineWidth: 3, dash: [18, 10]))
                    .frame(width: 200, height: 200)
                    .allowsHitTesting(false)
            } else {
                VStack(spacing: 10) {
                    MascotView(mood: .oops).frame(width: 100)
                    Text(cameraDenied ? "没有相机权限" : DataScannerViewController.isSupported ? "正在打开相机…" : "这台设备不能扫码")
                        .font(.headline).foregroundStyle(.white)
                    Text(cameraDenied ? "可以在 设置 › Remo 里打开相机，或者用下面的配对链接。" : "用下面的配对链接，或者用系统相机扫码。")
                        .font(.subheadline).foregroundStyle(.white.opacity(0.75)).multilineTextAlignment(.center)
                }
                .padding(24)
            }
            if paired {
                RoundedRectangle(cornerRadius: 30, style: .continuous).fill(.ultraThinMaterial)
                VStack(spacing: 8) {
                    MascotView(mood: .happy).frame(width: 120)
                    Text("配对好了").font(.title3.bold())
                }
            }
        }
        .frame(height: 320)
    }

    private var steps: some View {
        VStack(alignment: .leading, spacing: 10) {
            step(1, "在 Mac 上打开 Remo（菜单栏里的指针图标）")
            step(2, "点「配对新 iPhone…」，屏幕上会出现二维码")
            step(3, "把二维码放进上面的框里")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .card()
    }

    private func step(_ n: Int, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text("\(n)").font(.caption.weight(.heavy)).foregroundStyle(.white)
                .frame(width: 22, height: 22).background(Color.accentColor, in: .circle)
            Text(text).font(.subheadline)
        }
    }

    private var pasteBox: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("或者粘贴配对链接").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary).padding(.leading, 4)
            HStack(spacing: 8) {
                TextField("remo://pair?…", text: $pasted)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .padding(.horizontal, 14).frame(height: 46)
                    .card(23)
                Button("粘贴") {
                    if let s = UIPasteboard.general.string { pasted = s; handle(s) }
                }
                .buttonStyle(.glass)
                Button("配对") { handle(pasted) }
                    .buttonStyle(.glassProminent)
                    .disabled(pasted.isEmpty)
            }
            if let error {
                Text(error).font(.footnote).foregroundStyle(.red).padding(.leading, 4)
            }
        }
    }

    private var nearby: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("附近开着 Remo 的 Mac").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary).padding(.leading, 4)
            VStack(spacing: 0) {
                ForEach(link.discovered) { m in
                    HStack {
                        Image(systemName: "laptopcomputer")
                        Text(m.name)
                        Spacer()
                        Text(store.pairedMacs.contains { $0.id == m.id } ? "已配对" : "需要扫码").font(.caption).foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 14).frame(height: 48)
                }
            }
            .card(22)
        }
    }

    private func handle(_ code: String) {
        guard !paired else { return }
        guard let info = PairingInfo(string: code) else {
            error = "这不是 Remo 的配对码。请扫 Mac 上 Remo 显示的二维码。"
            return
        }
        error = nil
        store.pair(info)
        link.connect(info.macID)
        paired = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { dismiss() }
    }

    private func checkCamera() async {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .notDetermined: cameraDenied = !(await AVCaptureDevice.requestAccess(for: .video))
        case .denied, .restricted: cameraDenied = true
        default: cameraDenied = false
        }
        // 授权之后 isAvailable 才会变成 true
        scannerReady = !cameraDenied && DataScannerViewController.isSupported && DataScannerViewController.isAvailable
    }
}

/// VisionKit 扫码
private struct QRScanner: UIViewControllerRepresentable {
    var onCode: (String) -> Void

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let vc = DataScannerViewController(
            recognizedDataTypes: [.barcode(symbologies: [.qr])],
            qualityLevel: .balanced,
            isHighFrameRateTrackingEnabled: false,
            isHighlightingEnabled: true)
        vc.delegate = context.coordinator
        // 等控制器上屏之后再开始扫描
        DispatchQueue.main.async { try? vc.startScanning() }
        return vc
    }

    func updateUIViewController(_ vc: DataScannerViewController, context: Context) {
        context.coordinator.onCode = onCode
    }

    static func dismantleUIViewController(_ vc: DataScannerViewController, coordinator: Coordinator) {
        vc.stopScanning()
    }

    func makeCoordinator() -> Coordinator { Coordinator(onCode: onCode) }

    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        var onCode: (String) -> Void
        init(onCode: @escaping (String) -> Void) { self.onCode = onCode }

        func dataScanner(_ s: DataScannerViewController, didAdd items: [RecognizedItem], allItems: [RecognizedItem]) {
            for item in items {
                if case .barcode(let b) = item, let v = b.payloadStringValue {
                    onCode(v)
                    return
                }
            }
        }
    }
}
