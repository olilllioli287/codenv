import AppKit
import QuartzCore
import SwiftUI

/// 「工作中」綠點的柔和呼吸閃爍：一個全域時鐘控制啟停狀態，動畫由 CoreAnimation 驅動
/// （不經 SwiftUI @Published 重繪，避免 NSHostingView 每次重繪把游標重設成箭頭）；
/// 沒有任何工作中的點、codenv 在背景、或開了「減少動態效果」時時鐘不跑，點維持靜態外觀。
final class PulseClock {
    static let shared = PulseClock()
    static let period: TimeInterval = 1.4
    /// `isRunning` 翻轉（開／關）時發送的通知；沒翻轉時不發。
    static let runningDidChange = Notification.Name("PulseClock.runningDidChange")

    private(set) var users = 0
    private(set) var isRunning = false
    private var active = NSApp?.isActive ?? true
    private var observers: [NSObjectProtocol] = []

    /// 測試掛鉤（僅 --state-dir 隔離實例可啟用）：背景測試略過 NSApp.isActive 檢查，讓光環／脈動時鐘正常推進
    static var forceAnimateForTest = false {
        didSet { shared.update() }
    }

    /// 0..<1 單調循環相位（由 systemUptime 即時算出；停止時為 0）
    var phase: Double {
        guard isRunning else { return 0 }
        return Self.currentPhase()
    }

    /// 1 → 0.35 → 1 呼吸不透明度（由 systemUptime 即時算出；停止時為 1）
    var alpha: Double {
        guard isRunning else { return 1 }
        let p = Self.currentPhase()
        return 0.675 + 0.325 * cos(p * 2 * .pi)
    }

    static func currentPhase(at uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Double {
        let remainder = uptime.truncatingRemainder(dividingBy: period)
        let normalized = (remainder < 0 ? remainder + period : remainder) / period
        return normalized >= 1 ? 0 : normalized
    }

    private init() {
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.active = true
            self?.update()
        })
        observers.append(nc.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.active = false
            self?.update()
        })
        observers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.update()
        })
    }

    func retain() {
        users += 1
        update()
    }

    func release() {
        users = max(0, users - 1)
        update()
    }

    private func update() {
        let go = users > 0 && (active || Self.forceAnimateForTest) && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        guard isRunning != go else { return }
        isRunning = go
        NotificationCenter.default.post(name: Self.runningDidChange, object: self)
    }
}

/// 離屏截圖（`NSView.cacheDisplay`）走 `CALayer.render(in:)` 時不會套用 `CABasicAnimation`，
/// 這裡僅在離屏軟體渲染且時鐘執行中時依當前 `phase`／`alpha` 繪出該幀；螢幕合成仍由 CoreAnimation 全權處理。
private final class PulseBackingLayer: CALayer {
    var snapshotRenderer: ((CGContext) -> Void)?

    override func render(in ctx: CGContext) {
        if PulseClock.shared.isRunning, let snapshotRenderer {
            snapshotRenderer(ctx)
        } else {
            super.render(in: ctx)
        }
    }
}

/// CoreAnimation 驅動指示器的共用 NSView 基底：
/// - `hitTest` 永遠回 `nil`，不加 tracking area、不碰 cursor rect，避免干擾游標
/// - 掛進視窗時向 `PulseClock` 登記並監聽 `runningDidChange`，離開視窗時釋放並清掉動畫
class PulseBaseNSView: NSView {
    private(set) var baseColor: NSColor
    private(set) var dotSize: CGFloat
    private var hasRetainedClock = false
    private var runningObserver: NSObjectProtocol?

    override var wantsUpdateLayer: Bool { true }

    override var intrinsicContentSize: NSSize {
        NSSize(width: dotSize, height: dotSize)
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func makeBackingLayer() -> CALayer {
        PulseBackingLayer()
    }

    init(color: NSColor, size: CGFloat) {
        self.baseColor = color
        self.dotSize = size
        super.init(frame: NSRect(origin: .zero, size: NSSize(width: size, height: size)))
        wantsLayer = true
        layer?.masksToBounds = false
        if let backing = layer as? PulseBackingLayer {
            backing.snapshotRenderer = { [weak self] ctx in
                self?.renderSnapshot(in: ctx)
            }
        }
        setupLayers()
        layoutSublayers()
        updateColors()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        if let obs = runningObserver {
            NotificationCenter.default.removeObserver(obs)
            runningObserver = nil
        }
        if hasRetainedClock {
            hasRetainedClock = false
            PulseClock.shared.release()
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            if runningObserver == nil {
                runningObserver = NotificationCenter.default.addObserver(
                    forName: PulseClock.runningDidChange,
                    object: PulseClock.shared,
                    queue: nil
                ) { [weak self] _ in
                    if Thread.isMainThread {
                        self?.syncAnimationState()
                    } else {
                        DispatchQueue.main.async { self?.syncAnimationState() }
                    }
                }
            }
            if !hasRetainedClock {
                hasRetainedClock = true
                PulseClock.shared.retain()
            }
            syncAnimationState()
        } else {
            if let obs = runningObserver {
                NotificationCenter.default.removeObserver(obs)
                runningObserver = nil
            }
            stopAnimations()
            if hasRetainedClock {
                hasRetainedClock = false
                PulseClock.shared.release()
            }
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    override func layout() {
        super.layout()
        layoutSublayers()
    }

    func update(color: NSColor, size: CGFloat) {
        let sizeChanged = abs(dotSize - size) > 0.001
        let colorChanged = !baseColor.isEqual(color)
        guard sizeChanged || colorChanged else { return }
        if sizeChanged {
            dotSize = size
            invalidateIntrinsicContentSize()
            layoutSublayers()
        }
        if colorChanged {
            baseColor = color
            updateColors()
        }
    }

    func syncAnimationState() {
        if window != nil && PulseClock.shared.isRunning {
            startAnimations()
        } else {
            stopAnimations()
        }
    }

    func resolvedCGColor() -> CGColor {
        var cg = baseColor.cgColor
        effectiveAppearance.performAsCurrentDrawingAppearance {
            cg = baseColor.cgColor
        }
        return cg
    }

    func centerPoint() -> CGPoint {
        if bounds.width > 0 && bounds.height > 0 {
            return CGPoint(x: bounds.midX, y: bounds.midY)
        }
        return CGPoint(x: dotSize / 2, y: dotSize / 2)
    }

    func alignedBeginTime(for targetLayer: CALayer, phase: Double = PulseClock.currentPhase()) -> CFTimeInterval {
        let now = targetLayer.convertTime(CACurrentMediaTime(), from: nil)
        return now - phase * PulseClock.period
    }

    func setupLayers() {}
    func layoutSublayers() {}
    func updateColors() {}
    func startAnimations() {}
    func stopAnimations() {}
    func renderSnapshot(in ctx: CGContext) {}
}

final class PulseDotNSView: PulseBaseNSView {
    static let opacityAnimKey = "pulseDotOpacity"
    let dotLayer = CAShapeLayer()

    override func setupLayers() {
        dotLayer.strokeColor = nil
        dotLayer.opacity = 1
        layer?.addSublayer(dotLayer)
    }

    override func layoutSublayers() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let rect = CGRect(x: 0, y: 0, width: dotSize, height: dotSize)
        dotLayer.bounds = rect
        dotLayer.position = centerPoint()
        dotLayer.path = CGPath(ellipseIn: rect, transform: nil)
        CATransaction.commit()
    }

    override func updateColors() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dotLayer.fillColor = resolvedCGColor()
        CATransaction.commit()
    }

    override func startAnimations() {
        guard dotLayer.animation(forKey: Self.opacityAnimKey) == nil else { return }
        let anim = CABasicAnimation(keyPath: "opacity")
        anim.fromValue = 1.0
        anim.toValue = 0.35
        anim.duration = PulseClock.period / 2
        anim.autoreverses = true
        anim.repeatCount = .infinity
        anim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        anim.isRemovedOnCompletion = false
        anim.beginTime = alignedBeginTime(for: dotLayer)
        dotLayer.add(anim, forKey: Self.opacityAnimKey)
    }

    override func stopAnimations() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dotLayer.removeAllAnimations()
        dotLayer.opacity = 1
        CATransaction.commit()
    }

    override func renderSnapshot(in ctx: CGContext) {
        let c = centerPoint()
        let rect = CGRect(x: c.x - dotSize / 2, y: c.y - dotSize / 2, width: dotSize, height: dotSize)
        let cg = resolvedCGColor()
        ctx.saveGState()
        ctx.setFillColor(cg.copy(alpha: cg.alpha * PulseClock.shared.alpha) ?? cg)
        ctx.fillEllipse(in: rect)
        ctx.restoreGState()
    }
}

final class PulseHaloNSView: PulseBaseNSView {
    static let glowScaleAnimKey = "pulseHaloGlowScale"
    static let glowOpacityAnimKey = "pulseHaloGlowOpacity"
    static let ringScaleAnimKey = "pulseHaloRingScale"
    static let ringOpacityAnimKey = "pulseHaloRingOpacity"
    static let ringWidthAnimKey = "pulseHaloRingWidth"
    static let coreOpacityAnimKey = "pulseHaloCoreOpacity"

    let glowLayer = CAShapeLayer()
    let ringLayer = CAShapeLayer()
    let coreLayer = CAShapeLayer()

    override func setupLayers() {
        glowLayer.strokeColor = nil
        ringLayer.fillColor = nil
        coreLayer.strokeColor = nil
        layer?.addSublayer(glowLayer)
        layer?.addSublayer(ringLayer)
        layer?.addSublayer(coreLayer)
        applyStaticState()
    }

    private func applyStaticState() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        glowLayer.transform = CATransform3DMakeScale(0.78, 0.78, 1)
        glowLayer.opacity = 0.22
        ringLayer.transform = CATransform3DMakeScale(0.84, 0.84, 1)
        ringLayer.opacity = 0.32
        coreLayer.opacity = 1.0
        CATransaction.commit()
    }

    override func layoutSublayers() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let c = centerPoint()
        let fullRect = CGRect(x: 0, y: 0, width: dotSize, height: dotSize)
        let fullPath = CGPath(ellipseIn: fullRect, transform: nil)

        glowLayer.bounds = fullRect
        glowLayer.position = c
        glowLayer.path = fullPath

        ringLayer.bounds = fullRect
        ringLayer.position = c
        ringLayer.path = fullPath
        // layer 的 transform 會連 stroke 一起縮放：靜態縮 0.84 倍，所以 lineWidth 除以 0.84，讓實際線寬維持舊版的 max(1.2, size×0.12)
        ringLayer.lineWidth = max(1.2, dotSize * 0.12) / 0.84

        let coreSize = dotSize * 0.42
        let coreRect = CGRect(x: 0, y: 0, width: coreSize, height: coreSize)
        coreLayer.bounds = coreRect
        coreLayer.position = c
        coreLayer.path = CGPath(ellipseIn: coreRect, transform: nil)
        CATransaction.commit()
    }

    override func updateColors() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let cg = resolvedCGColor()
        glowLayer.fillColor = cg
        ringLayer.strokeColor = cg
        coreLayer.fillColor = cg
        CATransaction.commit()
    }

    override func startAnimations() {
        guard glowLayer.animation(forKey: Self.glowScaleAnimKey) == nil else { return }
        let phase = PulseClock.currentPhase()
        let halfPeriod = PulseClock.period / 2
        let ease = CAMediaTimingFunction(name: .easeInEaseOut)
        let linear = CAMediaTimingFunction(name: .linear)

        // 底暈呼吸（直徑 1.0→0.64→1.0，不透明度 0.44→0.16→0.44）
        let glowBegin = alignedBeginTime(for: glowLayer, phase: phase)
        let glowScale = CABasicAnimation(keyPath: "transform.scale")
        glowScale.fromValue = 1.0
        glowScale.toValue = 0.64
        glowScale.duration = halfPeriod
        glowScale.autoreverses = true
        glowScale.repeatCount = .infinity
        glowScale.timingFunction = ease
        glowScale.isRemovedOnCompletion = false
        glowScale.beginTime = glowBegin
        glowLayer.add(glowScale, forKey: Self.glowScaleAnimKey)

        let glowOpacity = CABasicAnimation(keyPath: "opacity")
        glowOpacity.fromValue = 0.44
        glowOpacity.toValue = 0.16
        glowOpacity.duration = halfPeriod
        glowOpacity.autoreverses = true
        glowOpacity.repeatCount = .infinity
        glowOpacity.timingFunction = ease
        glowOpacity.isRemovedOnCompletion = false
        glowOpacity.beginTime = glowBegin
        glowLayer.add(glowOpacity, forKey: Self.glowOpacityAnimKey)

        // 外圈擴散淡出（直徑 0.44→1.0，不透明度 0.88→0，整週期）
        let ringBegin = alignedBeginTime(for: ringLayer, phase: phase)
        let ringScale = CABasicAnimation(keyPath: "transform.scale")
        ringScale.fromValue = 0.44
        ringScale.toValue = 1.0
        ringScale.duration = PulseClock.period
        ringScale.repeatCount = .infinity
        ringScale.timingFunction = linear
        ringScale.isRemovedOnCompletion = false
        ringScale.beginTime = ringBegin
        ringLayer.add(ringScale, forKey: Self.ringScaleAnimKey)

        // 外圈 scale 0.44→1.0 時 stroke 也會被縮放：同步動畫 lineWidth（基準線寬 ÷ 當下 scale），實際線寬維持固定
        let baseLineWidth = max(1.2, dotSize * 0.12)
        let ringWidth = CABasicAnimation(keyPath: "lineWidth")
        ringWidth.fromValue = baseLineWidth / 0.44
        ringWidth.toValue = baseLineWidth
        ringWidth.duration = PulseClock.period
        ringWidth.repeatCount = .infinity
        ringWidth.timingFunction = linear
        ringWidth.isRemovedOnCompletion = false
        ringWidth.beginTime = ringBegin
        ringLayer.add(ringWidth, forKey: Self.ringWidthAnimKey)

        let ringOpacity = CABasicAnimation(keyPath: "opacity")
        ringOpacity.fromValue = 0.88
        ringOpacity.toValue = 0.0
        ringOpacity.duration = PulseClock.period
        ringOpacity.repeatCount = .infinity
        ringOpacity.timingFunction = linear
        ringOpacity.isRemovedOnCompletion = false
        ringOpacity.beginTime = ringBegin
        ringLayer.add(ringOpacity, forKey: Self.ringOpacityAnimKey)

        // 核心圓點呼吸（不透明度 1.0→0.35→1.0）
        let coreBegin = alignedBeginTime(for: coreLayer, phase: phase)
        let coreOpacity = CABasicAnimation(keyPath: "opacity")
        coreOpacity.fromValue = 1.0
        coreOpacity.toValue = 0.35
        coreOpacity.duration = halfPeriod
        coreOpacity.autoreverses = true
        coreOpacity.repeatCount = .infinity
        coreOpacity.timingFunction = ease
        coreOpacity.isRemovedOnCompletion = false
        coreOpacity.beginTime = coreBegin
        coreLayer.add(coreOpacity, forKey: Self.coreOpacityAnimKey)
    }

    override func stopAnimations() {
        glowLayer.removeAllAnimations()
        ringLayer.removeAllAnimations()
        coreLayer.removeAllAnimations()
        applyStaticState()
    }

    override func renderSnapshot(in ctx: CGContext) {
        let c = centerPoint()
        let cg = resolvedCGColor()
        let wave = PulseClock.shared.phase
        let alpha = PulseClock.shared.alpha
        let breath = max(0, min(1, (alpha - 0.35) / 0.65))

        let glowDiameter = dotSize * (0.64 + 0.36 * breath)
        let glowOpacity = 0.16 + 0.28 * breath
        let ringDiameter = dotSize * (0.44 + 0.56 * wave)
        let ringOpacity = (1.0 - wave) * 0.88
        let coreDiameter = dotSize * 0.42
        let lineWidth = max(1.2, dotSize * 0.12)

        ctx.saveGState()
        let glowRect = CGRect(x: c.x - glowDiameter / 2, y: c.y - glowDiameter / 2, width: glowDiameter, height: glowDiameter)
        ctx.setFillColor(cg.copy(alpha: cg.alpha * glowOpacity) ?? cg)
        ctx.fillEllipse(in: glowRect)

        let ringRect = CGRect(x: c.x - ringDiameter / 2, y: c.y - ringDiameter / 2, width: ringDiameter, height: ringDiameter)
        ctx.setStrokeColor(cg.copy(alpha: cg.alpha * ringOpacity) ?? cg)
        ctx.setLineWidth(lineWidth)
        ctx.strokeEllipse(in: ringRect)

        let coreRect = CGRect(x: c.x - coreDiameter / 2, y: c.y - coreDiameter / 2, width: coreDiameter, height: coreDiameter)
        ctx.setFillColor(cg.copy(alpha: cg.alpha * alpha) ?? cg)
        ctx.fillEllipse(in: coreRect)
        ctx.restoreGState()
    }
}

private struct PulseDotRepresentable: NSViewRepresentable {
    let color: Color
    let size: CGFloat

    func makeNSView(context: Context) -> PulseDotNSView {
        PulseDotNSView(color: NSColor(color), size: size)
    }

    func updateNSView(_ nsView: PulseDotNSView, context: Context) {
        nsView.update(color: NSColor(color), size: size)
    }
}

private struct PulseHaloRepresentable: NSViewRepresentable {
    let color: Color
    let size: CGFloat

    func makeNSView(context: Context) -> PulseHaloNSView {
        PulseHaloNSView(color: NSColor(color), size: size)
    }

    func updateNSView(_ nsView: PulseHaloNSView, context: Context) {
        nsView.update(color: NSColor(color), size: size)
    }
}

/// 工作中才用這個（其他狀態用一般實心圓點）：出現時登記、消失時放掉
struct PulseDot: View {
    let color: Color
    let size: CGFloat

    var body: some View {
        PulseDotRepresentable(color: color, size: size)
            .frame(width: size, height: size)
    }
}

/// 背景 shell 執行中的脈動光環：沿用 PulseClock 單一時鐘，固定外框尺寸不撐高行高。
/// 執行期間外圈依週期向外擴散淡出、底暈與核心圓點柔和呼吸；結束或離開畫面時自動放掉時鐘。
struct PulseHalo: View {
    let color: Color
    let size: CGFloat

    var body: some View {
        PulseHaloRepresentable(color: color, size: size)
            .frame(width: size, height: size)
    }
}
