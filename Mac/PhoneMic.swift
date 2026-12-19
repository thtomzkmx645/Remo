import AppKit
import AVFoundation
import CoreAudio
import os

private let log = Logger(subsystem: "app.remo.mac", category: "mic")

/// 手机麦克风：把 iPhone 传来的声音写进 DSBridge 装的虚拟声卡（BlackHole 改的环回设备）。
/// 「Remo 手机麦克风通道（内部）」是写入端（输出设备），应用从「Remo 手机麦克风」（输入设备）录到的就是写进去的声音（驱动见 driver/build-driver.sh）。
/// 只在从手机按住说话的这几秒把系统默认输入切过去，松手后恢复原来的麦克风；在 Mac 上直接说话不受影响。
final class PhoneMic: @unchecked Sendable {
    static let writeUID = "DSBridgeMic_UID"
    static let recordUID = "DSBridgeMic_2_UID"

    /// 抖动缓冲：攒够 60 毫秒再开始放，网络抖一下也不会断音
    private static let primeSeconds = 0.06

    private let queue = DispatchQueue(label: "app.remo.mic", qos: .userInteractive)
    private var output: AudioUnit?
    /// 这次按住说话收到的手机声音（采样数），松手后写进日志
    private var receivedFrames = 0
    private var converter: AVAudioConverter?
    private var deviceRate: Double = 48_000
    private let ring = SampleRing(capacity: 48_000 * 8)
    private var stopWork: DispatchWorkItem?
    private var restoreWork: DispatchWorkItem?
    private var active = false
    /// Chatterfly 现在被临时换到了手机麦克风
    private var chatterflySwitched = false

    /// 按住说话之前系统用的麦克风（存下来，Remo 中途退出 / 崩溃后下次启动也能换回去）
    private static let savedInputKey = "mic.originalInput"
    private static let builtInUID = "BuiltInMicrophoneDevice"

    init() {
        ChatterflyMic.recoverIfNeeded()
        Self.restoreSystemInput()
        // Remo 退出时别把系统和 Chatterfly 留在手机麦克风上
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: nil) { [weak self] _ in
            self?.queue.sync {
                if self?.chatterflySwitched == true { ChatterflyMic.restore() }
                Self.restoreSystemInput()
            }
        }
    }

    /// 虚拟声卡装了没有（「Remo 手机麦克风」驱动，和 DSBridge 的是同一个）
    var isAvailable: Bool {
        Self.device(uid: Self.writeUID) != nil && Self.device(uid: Self.recordUID) != nil
    }

    /// 开始接收手机的声音。返回 nil 表示虚拟声卡不可用，调用方应退回用 Mac 自己的麦克风；
    /// 否则返回按语音键之前该等多久（刚让 Chatterfly 换麦克风时多等一会儿，让它先换好）。
    func begin() -> TimeInterval? {
        queue.sync {
            guard beginLocked() else { return nil }
            if !chatterflySwitched, ChatterflyMic.switchTo(Self.recordUID) {
                chatterflySwitched = true
                return 0.35
            }
            return 0.15
        }
    }

    private func beginLocked() -> Bool {
        stopWork?.cancel(); stopWork = nil
        restoreWork?.cancel(); restoreWork = nil
        guard let writeID = Self.device(uid: Self.writeUID), let recordID = Self.device(uid: Self.recordUID) else {
            log.notice("没有找到虚拟麦克风（DSBridge 驱动），这次用 Mac 自己的麦克风")
            return false
        }
        // 系统默认输入切到虚拟麦克风（记住原来的，松手后换回去）
        let current = Self.defaultInput()
        let defaults = UserDefaults.standard
        if defaults.string(forKey: Self.savedInputKey) == nil {
            // 已经是手机麦克风（上次没换回去）就当原来用的是 Mac 自带麦克风
            let original = current != recordID ? Self.deviceUID(current) : nil
            defaults.set(original ?? Self.builtInUID, forKey: Self.savedInputKey)
        }
        if current != recordID {
            guard Self.setDefaultInput(recordID) else {
                log.error("切换系统麦克风失败")
                return false
            }
            log.notice("按住说话：系统麦克风临时切到手机")
        }
        if output == nil, !startOutput(device: writeID) { return false }
        ring.reset(prime: Int(deviceRate * Self.primeSeconds))
        active = true
        return true
    }

    /// 收到一段手机的声音（16 位小端单声道，Remo.micSampleRate）
    func push(_ pcm: Data) {
        queue.async { [self] in
            guard active, let converter, pcm.count >= 2 else { return }
            let frames = AVAudioFrameCount(pcm.count / 2)
            receivedFrames += Int(frames)
            guard let input = AVAudioPCMBuffer(pcmFormat: converter.inputFormat, frameCapacity: frames),
                  let dst = input.int16ChannelData?[0] else { return }
            input.frameLength = frames
            pcm.withUnsafeBytes { raw in
                if let base = raw.baseAddress { memcpy(dst, base, Int(frames) * 2) }
            }
            let ratio = converter.outputFormat.sampleRate / converter.inputFormat.sampleRate
            guard let output = AVAudioPCMBuffer(pcmFormat: converter.outputFormat,
                                                frameCapacity: AVAudioFrameCount(Double(frames) * ratio) + 64) else { return }
            var fed = false
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { _, state in
                if fed { state.pointee = .noDataNow; return nil }
                fed = true
                state.pointee = .haveData
                return input
            }
            guard status != .error, let samples = output.floatChannelData?[0] else { return }
            ring.write(samples, count: Int(output.frameLength))
        }
    }

    /// 缓冲里还没放出去的声音有多长（秒）
    func pendingSeconds() -> Double {
        Double(ring.count) / deviceRate
    }

    /// 取消这次：缓冲里没放完的声音不要了，然后照常收尾
    func cancel() {
        queue.async { [self] in ring.reset(prime: 0) }
        end()
    }

    /// 松手：再放一会儿剩下的声音，然后停；系统麦克风稍后恢复（等语音工具收尾）
    func end() {
        queue.async { [self] in
            guard active else { return }
            active = false
            let stop = DispatchWorkItem { [weak self] in self?.stopEngine() }
            stopWork = stop
            queue.asyncAfter(deadline: .now() + 1.5, execute: stop)
            let restore = DispatchWorkItem { [weak self] in self?.restoreInput() }
            restoreWork = restore
            queue.asyncAfter(deadline: .now() + 2, execute: restore)
        }
    }

    // MARK: 播放引擎（写进虚拟声卡）

    /// 直接绑在虚拟声卡写入端上的输出单元（AUHAL）。
    /// 不用 AVAudioEngine：它跟着系统默认设备走，按住说话时一切系统麦克风它就重建、停掉，手机的声音就断了。
    private func startOutput(device: AudioDeviceID) -> Bool {
        var desc = AudioComponentDescription(componentType: kAudioUnitType_Output,
                                             componentSubType: kAudioUnitSubType_HALOutput,
                                             componentManufacturer: kAudioUnitManufacturer_Apple,
                                             componentFlags: 0, componentFlagsMask: 0)
        guard let comp = AudioComponentFindNext(nil, &desc) else { return false }
        var made: AudioUnit?
        guard AudioComponentInstanceNew(comp, &made) == noErr, let au = made else { return false }
        func fail(_ what: String, _ st: OSStatus) -> Bool {
            log.error("虚拟声卡输出\(what, privacy: .public)失败：\(st)")
            AudioComponentInstanceDispose(au)
            return false
        }
        var dev = device
        var st = AudioUnitSetProperty(au, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                      &dev, UInt32(MemoryLayout<AudioDeviceID>.size))
        guard st == noErr else { return fail("选设备", st) }

        var rate: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        deviceRate = AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &rate) == noErr && rate > 0 ? rate : 48_000

        // 两个声道放同样的声音（虚拟声卡是双声道，有的应用只录左声道、有的混在一起）
        var fmt = AudioStreamBasicDescription(mSampleRate: deviceRate, mFormatID: kAudioFormatLinearPCM,
                                              mFormatFlags: kAudioFormatFlagsNativeFloatPacked | kAudioFormatFlagIsNonInterleaved,
                                              mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
                                              mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)
        st = AudioUnitSetProperty(au, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0,
                                  &fmt, UInt32(MemoryLayout<AudioStreamBasicDescription>.size))
        guard st == noErr else { return fail("设格式", st) }

        var cb = AURenderCallbackStruct(inputProc: { refCon, _, _, _, frames, ioData in
            guard let ioData else { return noErr }
            let ring = Unmanaged<SampleRing>.fromOpaque(refCon).takeUnretainedValue()
            let buffers = UnsafeMutableAudioBufferListPointer(ioData)
            guard let first = buffers.first?.mData?.assumingMemoryBound(to: Float.self) else { return noErr }
            ring.read(into: first, count: Int(frames))
            for b in buffers.dropFirst() {
                if let p = b.mData { memcpy(p, first, Int(frames) * MemoryLayout<Float>.size) }
            }
            return noErr
        }, inputProcRefCon: Unmanaged.passUnretained(ring).toOpaque())
        st = AudioUnitSetProperty(au, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0,
                                  &cb, UInt32(MemoryLayout<AURenderCallbackStruct>.size))
        guard st == noErr else { return fail("设回调", st) }
        st = AudioUnitInitialize(au)
        guard st == noErr else { return fail("初始化", st) }
        st = AudioOutputUnitStart(au)
        guard st == noErr else { AudioUnitUninitialize(au); return fail("启动", st) }

        guard let mono = AVAudioFormat(standardFormatWithSampleRate: deviceRate, channels: 1),
              let pcm16 = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(Remo.micSampleRate),
                                        channels: 1, interleaved: true),
              let conv = AVAudioConverter(from: pcm16, to: mono) else {
            AudioOutputUnitStop(au); AudioUnitUninitialize(au); AudioComponentInstanceDispose(au)
            return false
        }
        converter = conv
        output = au
        return true
    }

    private func stopEngine() {
        guard !active else { return }
        if let au = output {
            AudioOutputUnitStop(au)
            AudioUnitUninitialize(au)
            AudioComponentInstanceDispose(au)
        }
        output = nil
        converter = nil
        ring.reset(prime: 0)
        let got = Double(receivedFrames) / Double(Remo.micSampleRate)
        if receivedFrames > 0 {
            log.notice("这次收到手机的声音 \(String(format: "%.1f", got), privacy: .public) 秒")
        } else {
            log.notice("这次没收到手机的声音")
        }
        receivedFrames = 0
    }

    private func restoreInput() {
        guard !active else { return }
        if chatterflySwitched {
            chatterflySwitched = false
            ChatterflyMic.restore()
        }
        Self.restoreSystemInput()
    }

    /// 系统默认输入换回按住说话之前的那个；用户这期间自己换过麦克风就不动它
    private static func restoreSystemInput() {
        let defaults = UserDefaults.standard
        guard let uid = defaults.string(forKey: savedInputKey) else { return }
        defaults.removeObject(forKey: savedInputKey)
        guard let recordID = device(uid: recordUID), defaultInput() == recordID,
              let target = device(uid: uid) ?? device(uid: builtInUID) else { return }
        if setDefaultInput(target) { log.notice("系统麦克风已恢复") }
    }

    // MARK: CoreAudio

    private static let system = AudioObjectID(kAudioObjectSystemObject)

    static func device(uid: String) -> AudioDeviceID? {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &addr, 0, nil, &size) == noErr else { return nil }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(system, &addr, 0, nil, &size, &ids) == noErr else { return nil }
        return ids.first { deviceUID($0) == uid }
    }

    private static func deviceUID(_ id: AudioDeviceID) -> String? {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceUID,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr else { return nil }
        return value?.takeRetainedValue() as String?
    }

    static func defaultInput() -> AudioDeviceID {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var id: AudioDeviceID = 0
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        AudioObjectGetPropertyData(system, &addr, 0, nil, &size, &id)
        return id
    }

    @discardableResult
    static func setDefaultInput(_ id: AudioDeviceID) -> Bool {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var dev = id
        return AudioObjectSetPropertyData(system, &addr, 0, nil, UInt32(MemoryLayout<AudioDeviceID>.size), &dev) == noErr
    }
}

/// 单生产者单消费者的采样环形缓冲（实时线程里只加一把很短的锁）。
/// 攒够 prime 个采样才开始输出；读空了就输出静音、重新攒。
final class SampleRing: @unchecked Sendable {
    private let capacity: Int
    private let buffer: UnsafeMutablePointer<Float>
    private let lock: UnsafeMutablePointer<os_unfair_lock>
    private var readIndex = 0, writeIndex = 0, stored = 0
    private var prime = 0, primed = false

    init(capacity: Int) {
        self.capacity = capacity
        buffer = .allocate(capacity: capacity)
        buffer.initialize(repeating: 0, count: capacity)
        lock = .allocate(capacity: 1)
        lock.initialize(to: os_unfair_lock())
    }

    deinit {
        buffer.deallocate()
        lock.deallocate()
    }

    var count: Int {
        os_unfair_lock_lock(lock); defer { os_unfair_lock_unlock(lock) }
        return stored
    }

    func reset(prime: Int) {
        os_unfair_lock_lock(lock); defer { os_unfair_lock_unlock(lock) }
        readIndex = 0; writeIndex = 0; stored = 0
        self.prime = prime; primed = false
    }

    func write(_ samples: UnsafePointer<Float>, count n: Int) {
        os_unfair_lock_lock(lock); defer { os_unfair_lock_unlock(lock) }
        for i in 0..<n {
            if stored == capacity { readIndex = (readIndex + 1) % capacity; stored -= 1 }
            buffer[writeIndex] = samples[i]
            writeIndex = (writeIndex + 1) % capacity
            stored += 1
        }
        if stored >= prime { primed = true }
    }

    func read(into out: UnsafeMutablePointer<Float>, count n: Int) {
        os_unfair_lock_lock(lock); defer { os_unfair_lock_unlock(lock) }
        guard primed else { out.update(repeating: 0, count: n); return }
        let k = min(n, stored)
        for i in 0..<k {
            out[i] = buffer[readIndex]
            readIndex = (readIndex + 1) % capacity
        }
        stored -= k
        if k < n { out.advanced(by: k).update(repeating: 0, count: n - k) }
        if stored == 0 { primed = false }
    }
}
