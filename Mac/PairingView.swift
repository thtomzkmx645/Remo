import SwiftUI

/// 配对窗口：显示二维码和配对链接
struct PairingView: View {
    static let windowID = "pairing"

    @Environment(AppModel.self) private var model
    @Environment(\.displayScale) private var displayScale
    @State private var copied = false
    @State private var confirmReset = false

    var body: some View {
        VStack(spacing: 20) {
            VStack(spacing: 6) {
                Text("配对新 iPhone")
                    .font(.title2.weight(.semibold))
                Text("在 iPhone 上打开 Remo → 添加 Mac → 扫描二维码")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            qrCode

            VStack(spacing: 4) {
                Label(model.macName, systemImage: Self.symbol(for: model.modelName))
                    .font(.headline)
                Text(verbatim: model.port.map { "\(model.hostName) · 端口 \(String($0))" } ?? "正在启动…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }

            HStack(spacing: 10) {
                Button {
                    model.copyPairingLink()
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
                } label: {
                    Label(copied ? "已复制" : "复制配对链接", systemImage: copied ? "checkmark" : "doc.on.doc")
                        .frame(minWidth: 110)
                }
                .disabled(model.port == nil)

                Button(role: .destructive) {
                    confirmReset = true
                } label: {
                    Label("重置配对…", systemImage: "arrow.counterclockwise")
                }
            }
            .controlSize(.large)

            Text("二维码里包含配对密钥，请不要分享给他人。")
                .font(.caption)
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 32)
        .padding(.top, 12)
        .padding(.bottom, 24)
        .frame(width: 420)
        .alert("重置配对？", isPresented: $confirmReset) {
            Button("重置", role: .destructive) { model.resetPairing() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("会生成新的配对密钥并断开所有 iPhone，已配对的 iPhone 需要重新扫码。")
        }
        .onAppear { model.refreshStatus() }
    }

    private var qrCode: some View {
        ZStack {
            // 二维码必须是白底黑码，深色模式下也一样
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(.white)
                .shadow(color: .black.opacity(0.15), radius: 10, y: 3)
            if let image = model.qrImage, model.port != nil,
               let crisp = Self.pixelExact(image, fitting: 244, scale: displayScale) {
                // 每个模块正好是整数个像素，不经过任何缩放，边缘清晰
                Image(decorative: crisp, scale: displayScale)
            } else {
                ProgressView()
            }
        }
        .frame(width: 280, height: 280)
    }

    /// 用最近邻把二维码放大到不超过 side 点的最大整数倍
    private static func pixelExact(_ qr: CGImage, fitting side: CGFloat, scale: CGFloat) -> CGImage? {
        let k = max(1, Int(side * scale) / max(qr.width, 1))
        let w = qr.width * k, h = qr.height * k
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceGray(),
                                  bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        ctx.interpolationQuality = .none
        ctx.draw(qr, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()
    }

    private static func symbol(for model: String) -> String {
        if model.contains("MacBook") { return "laptopcomputer" }
        if model.contains("mini") { return "macmini" }
        if model.contains("Studio") { return "macstudio" }
        if model.contains("Mac Pro") { return "macpro.gen3" }
        return "desktopcomputer"
    }
}
