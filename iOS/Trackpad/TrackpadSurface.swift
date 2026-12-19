import SwiftUI
import UIKit

/// 触控板手势识别。直接处理多点触摸，比手势识别器延迟更低、更可控。
///
/// 手势照着 Mac 触控板来（默认跟随 Mac「系统设置 → 触控板」）：
/// - 单指移动：移动指针（带加速，起步有 3 点的防抖）
/// - 单指轻点：左键；连续轻点会累加连击数（双击、三击）
/// - 单指按住不动 0.4 秒，然后移动：拖动（只按住不动不会点下去）
/// - 双指移动：滚动（松手后有惯性）；双指捏合：放大缩小；双指轻点：右键
/// - 三指拖移：三指一起移动 = 按住左键拖（拖窗口、选文字），抬手松开
/// - 四指（或 Mac 上设的三指）左右滑：切换桌面 / 全屏应用；上滑：调度中心；下滑：应用窗口
final class TrackpadSurfaceView: UIView {
    var settings = TrackpadSettings()
    var haptics = true
    /// 拖动锁定（SwiftUI 那边的开关）：锁定时轻点一下会松开左键并结束锁定
    var dragLocked = false
    var onDragLockEnded: () -> Void = {}
    var send: (ClientMessage) -> Void = { _ in }
    /// 移动和滚动单独走（可能是 UDP 快速通道）
    var move: (Double, Double) -> Void = { _, _ in }
    var scroll: (Double, Double, ScrollPhase) -> Void = { _, _, _ in }
    var onHint: (String) -> Void = { _ in }
    /// 一组触摸的进展，界面据此收起、恢复周围的按钮
    var onPhase: (TrackpadTouchPhase) -> Void = { _ in }
    /// 浮在上面的按钮、面板所在区域（窗口坐标）。落在这里的触摸不归触控区，交给上面的按钮
    var shielded: [CGRect] = []

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        guard super.point(inside: point, with: event) else { return false }
        let p = convert(point, to: nil)
        let blocked = shielded.contains { $0.insetBy(dx: -8, dy: -8).contains(p) }
        if blocked { diag("触控区让出按钮区域 \(Int(p.x)),\(Int(p.y))") }
        return !blocked
    }

    private enum Mode { case none, pointer, scroll, pinch, swipe, threeDrag }

    // 当前这一组触摸
    private var active: [UITouch] = []
    private var maxCount = 0
    private var startTime: TimeInterval = 0
    private var travelled: CGFloat = 0
    private var lastCentroid: CGPoint = .zero
    private var lastTime: TimeInterval = 0
    private var lastMoveTime: TimeInterval = 0
    private var mode: Mode = .none
    private var suppressTap = false
    private var twoFingerSince: TimeInterval = 0
    private var twoTravel: CGFloat = 0
    private var pinchStart: CGFloat = 0
    private var pinchBase: CGFloat = 0
    private var threeFingerSince: TimeInterval = 0
    private var threeTravel: CGFloat = 0

    // 拖动
    private var longPress: DispatchWorkItem?
    private var dragArmed = false
    private var dragging = false

    // 每帧发送
    private var pendingMove = CGPoint.zero
    private var moveRemainder = CGPoint.zero
    private var pendingScroll = CGPoint.zero
    private var scrollVelocity = CGPoint.zero
    private var scrolling = false
    private var momentum: CGPoint?
    private var momentumStarted = false

    private var swipeTotal = CGPoint.zero
    private var swipeFired = false

    private var lastTapTime: TimeInterval = 0
    private var lastTapPoint = CGPoint.zero
    private var tapCount = 0

    // 是否已确认在使用触控板（不是一次轻点）
    private var engaged = false
    private var engageWork: DispatchWorkItem?

    private var link: CADisplayLink?
    private var dots: [ObjectIdentifier: CAShapeLayer] = [:]
    private let light = UIImpactFeedbackGenerator(style: .light)
    private let rigid = UIImpactFeedbackGenerator(style: .rigid)

    override init(frame: CGRect) {
        super.init(frame: frame)
        isMultipleTouchEnabled = true
        backgroundColor = .clear
    }

    required init?(coder: NSCoder) { fatalError() }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            if link == nil {
                let l = CADisplayLink(target: WeakTarget(self), selector: #selector(WeakTarget.tick(_:)))
                l.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
                l.isPaused = true
                l.add(to: .main, forMode: .common)
                link = l
            }
        } else {
            // 离开屏幕（切页、旋转）：把进行中的手势都收尾，不留按住的键和没结束的滚动
            resetAll()
            link?.invalidate()
            link = nil
        }
    }

    // MARK: 触摸

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        let now = event?.timestamp ?? CACurrentMediaTime()
        let wasEmpty = active.isEmpty
        let hadMomentum = momentum != nil
        stopMomentum()
        if wasEmpty, let t = touches.first {
            let p = t.location(in: nil)
            diag("触控区收到按下 \(Int(p.x)),\(Int(p.y))")
        }
        active.append(contentsOf: touches)
        touches.forEach(showDot)
        link?.isPaused = false

        if wasEmpty {
            startTime = now
            travelled = 0
            maxCount = active.count
            mode = .none
            swipeTotal = .zero
            swipeFired = false
            scrollVelocity = .zero
            pendingScroll = .zero
            // 用手指按停惯性滚动，不算一次点击
            suppressTap = hadMomentum
            if active.count == 1, !dragLocked { scheduleLongPress() }
            light.prepare()
            onPhase(.began)
            scheduleEngage()
        } else {
            maxCount = max(maxCount, active.count)
            longPress?.cancel()
            dragArmed = false
        }
        if active.count == 2 {
            twoFingerSince = now
            twoTravel = 0
            pinchStart = fingerDistance()
        }
        if active.count == 3 {
            threeFingerSince = now
            threeTravel = 0
        }
        // 变成三指以上：先把滚动收尾，再按三指 / 四指手势重新判断（三指拖移中多放一根手指不算）
        if active.count >= 3, mode != .threeDrag, !dragging {
            if scrolling { flush(); endScroll() }
            if mode != .swipe { mode = .none }
        }
        lastCentroid = centroid()
        lastTime = now
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        touches.forEach(moveDot)
        let c = centroid()
        let now = event?.timestamp ?? CACurrentMediaTime()
        let d = CGPoint(x: c.x - lastCentroid.x, y: c.y - lastCentroid.y)
        let dt = max(now - lastTime, 1.0 / 240)
        lastCentroid = c
        lastTime = now
        travelled += hypot(d.x, d.y)
        let t = settings
        defer { engageIfCommitted() }

        // 三指拖移中：剩几根手指都继续拖，全部抬起才松开
        if mode == .threeDrag {
            addMove(d, dt)
            return
        }

        // 拖动中：不管几根手指都只移动指针
        if dragging || dragArmed {
            if dragArmed, travelled > 2 {
                dragArmed = false
                dragging = true
                send(.button(button: .left, down: true))
                tap(rigid)
                onHint("拖动中")
            }
            if dragging { addMove(d, dt) }
            return
        }

        switch active.count {
        case 1:
            if travelled > 8 { longPress?.cancel() }
            // 双指滚动或三指手势后剩一根手指时不移动指针，避免跳动
            guard mode != .scroll, mode != .swipe, mode != .pinch else { return }
            // 起步防抖：轻点时手指的微小抖动不让指针动
            guard mode == .pointer || travelled > 3 else { return }
            mode = .pointer
            addMove(d, dt)
        case 2:
            guard mode != .swipe else { return }
            twoTravel += hypot(d.x, d.y)
            if mode == .pinch { pinch(); return }
            // 先分清是捏合还是滚动：两指距离变得比整体移动多，就是捏合
            if mode != .scroll, t.pinchZoom {
                let change = abs(fingerDistance() - pinchStart)
                if change > 16, change > twoTravel * 1.5 {
                    mode = .pinch
                    pinchBase = fingerDistance()
                    pendingScroll = .zero
                    return
                }
            }
            let k = 1.4 * t.scrollSpeed * (t.naturalScroll ? 1 : -1)
            let s = CGPoint(x: d.x * k, y: d.y * k)
            pendingScroll.x += s.x
            pendingScroll.y += s.y
            scrollVelocity.x = scrollVelocity.x * 0.6 + (s.x / dt) * 0.4
            scrollVelocity.y = scrollVelocity.y * 0.6 + (s.y / dt) * 0.4
            lastMoveTime = now
            // 双指轻点时手指会晃：移动够多、并且等一下看第三根手指会不会落下，才确认是滚动
            // 两指距离变化比整体移动大（像是一根手指不动、另一根张开），先别当滚动，等捏合判断
            let pinchLike = t.pinchZoom && abs(fingerDistance() - pinchStart) > twoTravel * 1.2 + 2
            if mode != .scroll, !pinchLike, travelled > 6, now - twoFingerSince > 0.06 {
                mode = .scroll
                scrolling = true
                scroll(0, 0, .began)
            }
        default:
            pendingScroll = .zero
            threeTravel += hypot(d.x, d.y)
            // 三指拖移：三指一起动就按下左键（等 80 毫秒，看是不是还有第四根手指要落下，免得四指滑变成拖动）
            if maxCount == 3, t.threeFingerDrag, mode != .swipe {
                if threeTravel > 6, now - threeFingerSince > 0.08 {
                    mode = .threeDrag
                    longPress?.cancel()
                    dragArmed = false
                    send(.button(button: .left, down: true))
                    tap(rigid)
                    onHint("三指拖移")
                    addMove(d, dt)
                }
                return
            }
            mode = .swipe
            swipeTotal.x += d.x
            swipeTotal.y += d.y
            fireSwipeIfNeeded(fingers: min(maxCount, 4))
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) { end(touches, event, cancelled: false) }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) { end(touches, event, cancelled: true) }

    private func end(_ touches: Set<UITouch>, _ event: UIEvent?, cancelled: Bool) {
        touches.forEach(hideDot)
        active.removeAll { touches.contains($0) }
        if !active.isEmpty {
            lastCentroid = centroid()
            if active.count == 2 { pinchBase = fingerDistance() }
            return
        }
        longPress?.cancel()
        engageWork?.cancel()
        engaged = false
        onPhase(.ended)
        let now = event?.timestamp ?? CACurrentMediaTime()
        let duration = now - startTime
        flush()

        if scrolling {
            endScroll()
            // 手指停住再抬起不甩出惯性；被系统打断的也不甩
            let speed = hypot(scrollVelocity.x, scrollVelocity.y)
            if !cancelled, settings.momentum, speed > 120, now - lastMoveTime < 0.05 {
                momentum = scrollVelocity
                momentumStarted = false
            }
        }

        if mode == .threeDrag {
            send(.button(button: .left, down: false))
            tap(light)
        } else if dragging {
            dragging = false
            send(.button(button: .left, down: false))
        } else if dragArmed {
            // 按住不动然后抬起：什么都不做
        } else if !cancelled, !suppressTap, mode == .none || mode == .pointer,
                  travelled < 12, duration < 0.3, settings.tapToClick {
            if dragLocked {
                send(.button(button: .left, down: false))
                onDragLockEnded()
                onHint("已松开左键")
                tap(light)
            } else if maxCount == 1 {
                let p = touches.first?.location(in: self) ?? .zero
                let quick = now - lastTapTime < 0.35 && hypot(p.x - lastTapPoint.x, p.y - lastTapPoint.y) < 40
                tapCount = quick ? min(tapCount + 1, 3) : 1
                lastTapTime = now
                lastTapPoint = p
                send(.click(button: .left, count: tapCount))
                tap(light)
            } else if maxCount == 2, settings.secondaryClick {
                send(.click(button: .right, count: 1))
                tap(light)
                onHint("右键")
            }
        }
        dragArmed = false
        suppressTap = false
        pendingScroll = .zero
        mode = .none
    }

    private func addMove(_ d: CGPoint, _ dt: TimeInterval) {
        let t = settings
        let v = hypot(d.x, d.y) / dt                      // 手指速度（点/秒）
        let gain = 1.6 * t.pointerSpeed * (1 + t.acceleration * min(v / 700, 2.5))
        pendingMove.x += d.x * gain
        pendingMove.y += d.y * gain
    }

    private func endScroll() {
        guard scrolling else { return }
        scroll(0, 0, .ended)
        scrolling = false
    }

    /// 按住超过轻点的时长（0.3 秒）也算在用：多半是要拖动
    private func scheduleEngage() {
        engageWork?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let self, !self.active.isEmpty else { return }
            self.engage()
        }
        engageWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: w)
    }

    /// 已经不可能是轻点（移动超过轻点的范围、开始滚动 / 捏合 / 多指滑动 / 拖动）时才算在用，
    /// 免得每次轻点都让周围的按钮闪一下
    private func engageIfCommitted() {
        guard !engaged, !active.isEmpty else { return }
        let committed = travelled > 12 || dragging
            || mode == .scroll || mode == .pinch || mode == .swipe || mode == .threeDrag
        if committed { engage() }
    }

    private func engage() {
        guard !engaged else { return }
        engaged = true
        engageWork?.cancel()
        onPhase(.engaged)
    }

    private func scheduleLongPress() {
        longPress?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let self, self.active.count == 1, self.travelled < 8, !self.dragging else { return }
            // 只是「准备拖动」：等手指真的移动了才按下左键
            self.dragArmed = true
            self.tap(self.light)
        }
        longPress = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: w)
    }

    /// 和 Mac 一样：手指往左滑，画面跟着往左走，也就是去右边的桌面
    private func fireSwipeIfNeeded(fingers: Int) {
        guard !swipeFired else { return }
        let x = swipeTotal.x, y = swipeTotal.y
        let spaces = settings.effectiveSpacesFingers, mission = settings.effectiveMissionFingers
        if fingers == spaces, abs(x) > 60, abs(x) > abs(y) * 1.3 {
            swipeFired = true
            send(.key(KeyCombo(key: x < 0 ? "right" : "left", mods: [.ctrl])))
            onHint(x < 0 ? "右边的桌面" : "左边的桌面")
        } else if fingers == mission, y < -60, abs(y) > abs(x) * 1.3 {
            swipeFired = true
            send(.key(KeyCombo(key: "up", mods: [.ctrl])))
            onHint("调度中心")
        } else if fingers == mission, y > 60, abs(y) > abs(x) * 1.3 {
            swipeFired = true
            send(.key(KeyCombo(key: "down", mods: [.ctrl])))
            onHint("应用窗口")
        }
        if swipeFired { tap(rigid) }
    }

    /// 捏合：两指距离每变大 / 变小三成，放大 / 缩小一级
    private func pinch() {
        let dist = fingerDistance()
        guard pinchBase > 0 else { pinchBase = dist; return }
        let ratio = dist / pinchBase
        if ratio > 1.3 {
            send(.key(KeyCombo(key: "=", mods: [.cmd])))
            onHint("放大")
        } else if ratio < 0.77 {
            send(.key(KeyCombo(key: "-", mods: [.cmd])))
            onHint("缩小")
        } else { return }
        pinchBase = dist
        tap(light)
    }

    private func fingerDistance() -> CGFloat {
        guard active.count >= 2 else { return 0 }
        let a = active[0].location(in: nil), b = active[1].location(in: nil)
        return hypot(a.x - b.x, a.y - b.y)
    }

    // MARK: 每帧发送

    fileprivate func tick(_ l: CADisplayLink) {
        flush()
        if var v = momentum {
            let dt = l.targetTimestamp - l.timestamp
            v.x *= exp(-dt / 0.33)
            v.y *= exp(-dt / 0.33)
            if hypot(v.x, v.y) < 25 {
                stopMomentum()
            } else {
                momentum = v
                scroll(v.x * dt, v.y * dt, .momentum)
                momentumStarted = true
            }
        }
        // 没有手指也没有惯性时暂停，省电
        if active.isEmpty, momentum == nil { l.isPaused = true }
    }

    private func flush() {
        if pendingMove != .zero {
            // 发整数点，余数留到下一帧，慢速移动也不会丢精度
            let x = pendingMove.x + moveRemainder.x, y = pendingMove.y + moveRemainder.y
            let rx = x.rounded(.towardZero), ry = y.rounded(.towardZero)
            moveRemainder = CGPoint(x: x - rx, y: y - ry)
            pendingMove = .zero
            if rx != 0 || ry != 0 { move(rx, ry) }
        }
        if scrolling, pendingScroll != .zero {
            scroll(pendingScroll.x, pendingScroll.y, .changed)
            pendingScroll = .zero
        }
    }

    private func stopMomentum() {
        guard momentum != nil else { return }
        momentum = nil
        if momentumStarted { scroll(0, 0, .momentumEnded) }
        momentumStarted = false
    }

    private func resetAll() {
        longPress?.cancel()
        engageWork?.cancel()
        engaged = false
        flush()
        stopMomentum()
        endScroll()
        if dragging || mode == .threeDrag { send(.button(button: .left, down: false)) }
        dragging = false
        dragArmed = false
        active.removeAll()
        for l in dots.values { l.removeFromSuperlayer() }
        dots.removeAll()
        mode = .none
        pendingMove = .zero
        pendingScroll = .zero
    }

    /// 用窗口坐标：触控区的位置、大小在手指按着时变了（布局变化），位移也不会跳
    private func centroid() -> CGPoint {
        guard !active.isEmpty else { return .zero }
        var x: CGFloat = 0, y: CGFloat = 0
        for t in active { let p = t.location(in: nil); x += p.x; y += p.y }
        return CGPoint(x: x / CGFloat(active.count), y: y / CGFloat(active.count))
    }

    private func tap(_ g: UIImpactFeedbackGenerator) {
        guard haptics else { return }
        g.impactOccurred(intensity: 0.8)
    }

    // MARK: 触摸点的视觉反馈

    private func showDot(_ t: UITouch) {
        let l = CAShapeLayer()
        l.path = UIBezierPath(ovalIn: CGRect(x: -22, y: -22, width: 44, height: 44)).cgPath
        l.fillColor = UIColor.tintColor.withAlphaComponent(0.22).cgColor
        l.strokeColor = UIColor.tintColor.withAlphaComponent(0.55).cgColor
        l.lineWidth = 1.5
        CATransaction.begin(); CATransaction.setDisableActions(true)
        l.position = t.location(in: self)
        layer.addSublayer(l)
        CATransaction.commit()
        let a = CABasicAnimation(keyPath: "transform.scale"); a.fromValue = 0.4; a.toValue = 1; a.duration = 0.15
        l.add(a, forKey: "in")
        dots[ObjectIdentifier(t)] = l
    }

    private func moveDot(_ t: UITouch) {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        dots[ObjectIdentifier(t)]?.position = t.location(in: self)
        CATransaction.commit()
    }

    private func hideDot(_ t: UITouch) {
        guard let l = dots.removeValue(forKey: ObjectIdentifier(t)) else { return }
        CATransaction.begin()
        CATransaction.setCompletionBlock { l.removeFromSuperlayer() }
        l.opacity = 0
        l.transform = CATransform3DMakeScale(1.4, 1.4, 1)
        CATransaction.commit()
    }
}

/// 一组触摸的进展：落下第一根手指、确认在用触控板（不是轻点）、全部抬起
enum TrackpadTouchPhase { case began, engaged, ended }

/// CADisplayLink 会强引用 target，用它中转，避免视图释放不掉
private final class WeakTarget: NSObject {
    weak var view: TrackpadSurfaceView?
    init(_ v: TrackpadSurfaceView) { view = v }
    @objc func tick(_ l: CADisplayLink) {
        if let view { view.tick(l) } else { l.invalidate() }
    }
}

/// SwiftUI 包装
struct TrackpadSurface: UIViewRepresentable {
    var link: MacLink
    var settings: TrackpadSettings
    var haptics: Bool
    var dragLocked: Bool
    var onDragLockEnded: () -> Void
    var onHint: (String) -> Void
    var shielded: [CGRect] = []
    var onPhase: (TrackpadTouchPhase) -> Void = { _ in }

    func makeUIView(context: Context) -> TrackpadSurfaceView { TrackpadSurfaceView() }

    func updateUIView(_ v: TrackpadSurfaceView, context: Context) {
        v.settings = settings
        v.haptics = haptics
        v.dragLocked = dragLocked
        v.onDragLockEnded = onDragLockEnded
        let link = link
        v.send = { link.send($0) }
        v.move = { link.move(dx: $0, dy: $1) }
        v.scroll = { link.scroll(dx: $0, dy: $1, phase: $2) }
        v.onHint = onHint
        v.onPhase = onPhase
        v.shielded = shielded
    }
}
