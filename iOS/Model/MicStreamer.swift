import AVFoundation

/// 按住说话时用 iPhone 的麦克风录音：转成 16 位单声道 Remo.micSampleRate，每 20 毫秒左右交出一段，
/// 同时给出这一段的音量（0…1，用来画按钮上的音量）。
final class MicStreamer {
    private let engine = AVAudioEngine()
    private var converter: AVAudioConverter?
    private let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(Remo.micSampleRate),
                                       channels: 1, interleaved: true)!
    private(set) var running = false
    /// 上一次开不了的原因（给灵动岛显示）
    private(set) var lastError: String?
    /// 这次是不是成功让其他应用暂停了
    private(set) var interrupting = false
    /// 在音频线程上调用
    var onChunk: ((Data, Float) -> Void)?
    private var configObserver: NSObjectProtocol?

    static var permission: AVAudioApplication.recordPermission { AVAudioApplication.shared.recordPermission }

    /// 开始录音；失败返回 false，原因在 lastError。
    /// interruptOthers：让其他应用（抖音、音乐）暂停——灵动岛说话用；App 里按住说话不打断正在放的声音。
    /// App 在后台时，系统一般不让直接用「打断别人」的方式打开音频，所以分几步：
    /// 先试打断 → 不行就先用混音方式打开（同时把别人的声音压低），打开后再换成打断方式
    func start(interruptOthers: Bool = false) -> Bool {
        guard !running else { return true }
        lastError = nil
        interrupting = false
        let session = AVAudioSession.sharedInstance()
        if interruptOthers {
            if activate(session, [.defaultToSpeaker]) {
                interrupting = true
            } else if activate(session, [.mixWithOthers, .duckOthers, .defaultToSpeaker])
                        || activate(session, [.mixWithOthers, .defaultToSpeaker]) {
                // 已经在用音频了，再换成不混音：其他应用会收到打断，暂停播放
                do {
                    try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker])
                    try session.setActive(true)
                    interrupting = true
                    diag("麦克风：先混音打开，再换成打断方式成功")
                } catch {
                    diag("麦克风：换成打断方式失败（\(Self.describe(error))），只把别人的声音压低")
                }
            } else {
                return false
            }
        } else {
            guard activate(session, [.mixWithOthers, .defaultToSpeaker]) else { return false }
        }
        guard startEngine() else {
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
            return false
        }
        running = true
        // 音频线路变了（插拔耳机、别的应用抢占）引擎会自己停：重新接上
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            guard let self, self.running else { return }
            diag("麦克风：音频配置变了，重新开始录")
            self.engine.inputNode.removeTap(onBus: 0)
            if !self.startEngine() { diag("麦克风：重新开始录失败：\(self.lastError ?? "")") }
        }
        diag("麦克风：开始录（\(interruptOthers ? (interrupting ? "已让其他应用暂停" : "其他应用没暂停") : "不打断其他应用")）")
        return true
    }

    private func activate(_ session: AVAudioSession, _ options: AVAudioSession.CategoryOptions) -> Bool {
        do {
            try session.setCategory(.playAndRecord, mode: .default, options: options)
            try? session.setPreferredIOBufferDuration(0.01)
            try session.setActive(true)
            return true
        } catch {
            lastError = Self.describe(error)
            diag("麦克风：打开音频失败（选项 \(options.rawValue)）：\(lastError ?? "")")
            return false
        }
    }

    private func startEngine() -> Bool {
        let input = engine.inputNode
        let inFormat = input.outputFormat(forBus: 0)
        guard inFormat.sampleRate > 0, let conv = AVAudioConverter(from: inFormat, to: format) else {
            lastError = "拿不到麦克风的声音（采样率 \(Int(inFormat.sampleRate))）"
            diag("麦克风：\(lastError ?? "")")
            return false
        }
        converter = conv
        input.installTap(onBus: 0, bufferSize: AVAudioFrameCount(inFormat.sampleRate * 0.02), format: inFormat) { [weak self] buffer, _ in
            self?.process(buffer)
        }
        engine.prepare()
        do {
            try engine.start()
            return true
        } catch {
            input.removeTap(onBus: 0)
            lastError = Self.describe(error)
            diag("麦克风：启动录音失败：\(lastError ?? "")")
            return false
        }
    }

    func stop() {
        guard running else { return }
        running = false
        interrupting = false
        if let o = configObserver { NotificationCenter.default.removeObserver(o) }
        configObserver = nil
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        // 通知其他应用：可以接着放了
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        diag("麦克风：停止")
    }

    /// 把系统的音频错误翻成人话
    static func describe(_ error: Error) -> String {
        let code = (error as NSError).code
        switch AVAudioSession.ErrorCode(rawValue: code) {
        case .cannotInterruptOthers?: return "在后台不能打断其他应用的声音"
        case .cannotStartRecording?: return "系统不允许在后台开始录音"
        case .insufficientPriority?: return "麦克风正被占用（比如在通话）"
        case .isBusy?: return "音频正忙"
        case .mediaServicesFailed?: return "系统音频服务出错了"
        case .siriIsRecording?: return "Siri 正在听"
        default: return "音频错误 \(code)"
        }
    }

    private func process(_ buffer: AVAudioPCMBuffer) {
        guard let converter else { return }
        let ratio = format.sampleRate / buffer.format.sampleRate
        guard let out = AVAudioPCMBuffer(pcmFormat: format,
                                         frameCapacity: AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 32) else { return }
        var fed = false
        var error: NSError?
        let status = converter.convert(to: out, error: &error) { _, state in
            if fed { state.pointee = .noDataNow; return nil }
            fed = true
            state.pointee = .haveData
            return buffer
        }
        guard status != .error, out.frameLength > 0, let samples = out.int16ChannelData?[0] else { return }
        let n = Int(out.frameLength)
        var sum: Float = 0
        for i in 0..<n {
            let v = Float(samples[i]) / 32768
            sum += v * v
        }
        // -50 dB…0 dB 映射到 0…1
        let db = 20 * log10(max(sqrt(sum / Float(n)), 1e-5))
        let level = min(1, max(0, (db + 50) / 50))
        onChunk?(Data(bytes: samples, count: n * 2), level)
    }
}
