import AppKit
import QuartzCore

/// スクロールしたときに右端に出る「すべる光」。
/// 細いレールの上を光の粒がすべり、速く動かすと尾を引いてのびる。止まって1秒ほどで消える。
/// 右端にマウスを持っていくとレールが出て、光の粒をつかんで（レールをクリックして）動かせる。
final class ScrollGlowView: NSView {
    var color: NSColor = .white { didSet { if color != oldValue { updateColors() } } }
    var topInset: CGFloat = 34
    /// マウスで動かしたとき（0 = いちばん古い、1 = 一番下）
    /// 2つ目は、クリックで飛んだとき true（すーっと移動）、つまんで動かしているとき false
    var onDrag: ((CGFloat, Bool) -> Void)?
    /// さかのぼれる履歴があるか（vim の中などでは出さない）
    var canScroll: () -> Bool = { false }

    private var hovering = false
    private var dragging = false
    private var tracking: NSTrackingArea?

    private var pos: CGFloat = 1        // いま描いている位置（0 = いちばん古い、1 = 一番下）
    private var target: CGFloat = 1     // 本当の位置。pos が少し遅れて追いかける
    private var vel: CGFloat = 0
    private var alpha: CGFloat = 0
    private var lastKick: CFTimeInterval = -100
    private var ticker: Ticker?
    private var clock = FrameClock()

    // 絵は GPU のレイヤーで：レール（細い線）、尾（色から透明へのグラデーション、影でにじませる）、光の粒
    private let rail = CALayer()
    private let tail = CAGradientLayer()
    private let dot = CALayer()

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        tail.shadowOffset = .zero
        tail.shadowRadius = 5
        tail.shadowOpacity = 1
        tail.cornerRadius = 1.5
        dot.shadowOffset = .zero
        dot.shadowRadius = 5
        dot.shadowOpacity = 1
        for l in [rail, tail, dot] { l.opacity = 0; layer?.addSublayer(l) }
        updateColors()
    }
    required init?(coder: NSCoder) { fatalError("not supported") }

    private func updateColors() {
        rail.backgroundColor = color.withAlphaComponent(0.18).cgColor
        tail.colors = [color.cgColor, color.withAlphaComponent(0).cgColor]
        tail.shadowColor = color.cgColor
        dot.backgroundColor = NSColor.white.withAlphaComponent(0.9).cgColor
        dot.shadowColor = color.cgColor
    }

    /// 見えているときだけクリックを受ける（ふだんはターミナルの操作を邪魔しない）
    override func hitTest(_ point: NSPoint) -> NSView? {
        (hovering || dragging || alpha > 0.05) && canScroll() ? super.hitTest(point) : nil
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let t = tracking { removeTrackingArea(t) }
        let t = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow, .inVisibleRect],
                               owner: self, userInfo: nil)
        addTrackingArea(t)
        tracking = t
    }

    override func mouseEntered(with event: NSEvent) { hover(true) }
    override func mouseMoved(with event: NSEvent) { hover(true) }
    override func mouseExited(with event: NSEvent) { hover(false) }

    private func hover(_ on: Bool) {
        hovering = on && canScroll()
        if hovering { kick() }
    }

    override func mouseDown(with event: NSEvent) {
        dragging = true
        drag(event, jump: true)
    }
    override func mouseDragged(with event: NSEvent) { drag(event, jump: false) }
    override func mouseUp(with event: NSEvent) {
        dragging = false
        kick()
    }

    private func drag(_ e: NSEvent, jump: Bool) {
        let y = convert(e.locationInWindow, from: nil).y
        let bot = bounds.height - 46
        guard bot > topInset else { return }
        onDrag?(max(0, min(1, (y - topInset) / (bot - topInset))), jump)
        kick()
    }

    /// 位置を更新する。動いていないときは、そのまま飛ぶ（見えていないので）
    func setTarget(_ f: CGFloat) {
        target = max(0, min(1, f))
        if ticker == nil { pos = target }
    }

    /// 自分でスクロールした：光を出す
    func kick() {
        lastKick = CACurrentMediaTime()
        guard ticker == nil else { return }
        clock.reset()
        ticker = Ticker.start(screen: window?.screen) { [weak self] in self?.tick() ?? false }
    }

    /// タブを切り替えたときなど：すぐ消す
    func hide() {
        ticker?.stop()
        ticker = nil
        alpha = 0
        pos = target
        render()
    }

    override func removeFromSuperview() {
        ticker?.stop()
        ticker = nil
        super.removeFromSuperview()
    }

    /// 1コマ進める。まだ動くなら true
    private func tick() -> Bool {
        let n = clock.frames()
        let prev = pos
        // スクロール自体がなめらかに動くので、光の粒はそれにほぼそのままついていく（二重にゆっくりにならないように）
        pos += (target - pos) * approach(dragging ? 0.6 : 0.4, frames: n)
        // 速さは「60fps の1コマあたり」でそろえる（120Hz でも尾の長さが変わらないように）
        vel += ((pos - prev) / n - vel) * approach(0.3, frames: n)
        let want: CGFloat = hovering || dragging || CACurrentMediaTime() - lastKick < 1 ? 1 : 0
        alpha += (want - alpha) * approach(want > 0 ? 0.25 : 0.08, frames: n)
        var running = true
        if alpha < 0.01 && abs(target - pos) < 0.0005 && !hovering && !dragging {
            ticker = nil
            alpha = 0
            pos = target
            running = false
        }
        render()
        return running
    }

    override func layout() {
        super.layout()
        render()
    }

    /// レイヤーの位置と濃さを、いまの状態に合わせる（描き直しはしない）
    private func render() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        let top = topInset, bot = bounds.height - 46
        guard alpha > 0.01, bot > top + 20 else {
            for l in [rail, tail, dot] { l.opacity = 0 }
            return
        }
        let x = bounds.maxX - 8
        let py = top + pos * (bot - top)
        let a = Float(alpha)
        // このビューは上が 0（isFlipped）なので、レイヤーの座標もそれに合わせて置く
        rail.frame = CGRect(x: x - 0.5, y: top, width: 1, height: bot - top)
        rail.opacity = a
        // 尾（動いている向きの反対側にのびる）
        let len = 6 + min(60, abs(vel) * (bot - top) * 9)
        let down = vel < 0          // 上へ動いている → 尾は下へ
        tail.frame = CGRect(x: x - 1.5, y: down ? py : py - len, width: 3, height: len)
        tail.startPoint = CGPoint(x: 0.5, y: down ? 0 : 1)
        tail.endPoint = CGPoint(x: 0.5, y: down ? 1 : 0)
        tail.opacity = a
        // 光の粒（マウスが近くにあるときは、つかめるように少し大きく）
        let r: CGFloat = hovering || dragging ? 3.4 : 2.2
        dot.frame = CGRect(x: x - r, y: py - r, width: r * 2, height: r * 2)
        dot.cornerRadius = r
        dot.opacity = a
    }
}

/// さかのぼっているあいだ右下に出る「一番下へ戻る」ボタン。光の玉から波紋が広がり続ける
final class JumpButton: NSView {
    var onClick: (() -> Void)?
    var color: NSColor = .white { didSet { if color != oldValue { updateColors() } } }

    private let orb = CALayer()
    private let ring = CAShapeLayer()
    private let chevron = CAShapeLayer()
    private(set) var shown = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        alphaValue = 0
        let c = CGPoint(x: frame.width / 2, y: frame.height / 2)
        let r: CGFloat = 7

        ring.frame = bounds
        ring.path = CGPath(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2), transform: nil)
        ring.fillColor = nil
        ring.lineWidth = 1
        ring.bounds = bounds
        ring.position = c

        orb.frame = CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)
        orb.cornerRadius = r
        orb.shadowOffset = .zero
        orb.shadowRadius = 8
        orb.shadowOpacity = 1

        // 小さな下向きの山形
        let p = CGMutablePath()
        p.move(to: CGPoint(x: c.x - 3, y: c.y + 1.2))
        p.addLine(to: CGPoint(x: c.x, y: c.y - 1.8))
        p.addLine(to: CGPoint(x: c.x + 3, y: c.y + 1.2))
        chevron.path = p
        chevron.fillColor = nil
        chevron.lineWidth = 1.5
        chevron.lineCap = .round
        chevron.lineJoin = .round
        chevron.strokeColor = NSColor(srgbRed: 0.1, green: 0.1, blue: 0.15, alpha: 0.9).cgColor

        layer?.addSublayer(ring)
        layer?.addSublayer(orb)
        layer?.addSublayer(chevron)
        updateColors()
    }
    required init?(coder: NSCoder) { fatalError("not supported") }

    private func updateColors() {
        orb.backgroundColor = color.cgColor
        orb.shadowColor = color.cgColor
        ring.strokeColor = color.withAlphaComponent(0.75).cgColor
    }

    func setShown(_ on: Bool) {
        guard on != shown else { return }
        shown = on
        if on { startRipple() }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.3
            animator().alphaValue = on ? 1 : 0
        }, completionHandler: { [weak self] in
            if let s = self, !s.shown { s.ring.removeAllAnimations() }
        })
    }

    private func startRipple() {
        let scale = CABasicAnimation(keyPath: "transform.scale")
        scale.fromValue = 0.8
        scale.toValue = 2.0
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1
        fade.toValue = 0
        let g = CAAnimationGroup()
        g.animations = [scale, fade]
        g.duration = 1.8
        g.timingFunction = CAMediaTimingFunction(name: .easeOut)
        g.repeatCount = .infinity
        ring.add(g, forKey: "ripple")
    }

    override func hitTest(_ point: NSPoint) -> NSView? { shown ? super.hitTest(point) : nil }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { onClick?() }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
}
