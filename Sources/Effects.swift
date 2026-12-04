import AppKit
import CoreText
import QuartzCore

// MARK: - 演出エンジン
//
// 演出があるときだけ、画面の描き換え（ProMotion なら 120Hz）に合わせて動き、終わったら止まる。
// 粒子などは、ウィンドウの周りに置いた透明なオーバーレイウィンドウに出す。
// キラキラ・光の線・閉じた画面の写しは GPU のレイヤーで動かす（毎コマ描き直さない）。
// ウィンドウが現れる・消えるときの粒子（数百個が曲線で集まる）だけは、そのコマごとに描く。

protocol FXItem: AnyObject {
    var drawsOverlay: Bool { get }
    /// false を返したら終了
    func step(_ now: CFTimeInterval) -> Bool
    /// 画面座標（左下原点）で描く（レイヤーで動かすものは使わない）
    func draw(_ ctx: CGContext)
}

/// レイヤーで動かす演出。オーバーレイのレイヤーにつなぎ、コマごとに位置や濃さだけを変える
protocol LayerFXItem: FXItem {
    func attach(to root: CALayer)
    /// origin：オーバーレイウィンドウの左下の画面座標（画面座標 − origin がレイヤーの座標）
    func place(origin: CGPoint)
    func detach()
}

extension LayerFXItem {
    func draw(_ ctx: CGContext) {}
}

// MARK: - 画面の描き換えに合わせて呼ぶ

/// 画面の描き換えのたびに呼ぶ（ProMotion の画面なら 120 回／秒）。macOS 14 より前は、画面の最大フレームレートのタイマー。
/// fire が false を返すか、stop() で止まる
final class Ticker: NSObject {
    private var link: AnyObject?
    private var timer: Timer?
    private let fire: () -> Bool

    private init(_ fire: @escaping () -> Bool) {
        self.fire = fire
        super.init()
    }

    /// screen：どの画面の描き換えに合わせるか（nil ならメインの画面）
    static func start(screen: NSScreen?, _ fire: @escaping () -> Bool) -> Ticker {
        let t = Ticker(fire)
        let scr = screen ?? NSScreen.main
        if #available(macOS 14.0, *), let scr {
            let dl = scr.displayLink(target: t, selector: #selector(tick))
            dl.add(to: .main, forMode: .common)
            t.link = dl
        } else {
            let fps = Double(scr?.maximumFramesPerSecond ?? 60)
            let tm = Timer(timeInterval: 1.0 / max(60, fps), repeats: true) { [weak t] _ in t?.tick() }
            RunLoop.main.add(tm, forMode: .common)
            t.timer = tm
        }
        return t
    }

    @objc private func tick() { if !fire() { stop() } }

    func stop() {
        if #available(macOS 14.0, *) { (link as? CADisplayLink)?.invalidate() }
        link = nil
        timer?.invalidate()
        timer = nil
    }
}

/// 前のコマからの時間を、60fps のコマ何個ぶんかで返す（コマごとに「残りの何割か近づく」動きを、フレームレートによらず同じ速さにする）
struct FrameClock {
    private var last = CACurrentMediaTime()
    mutating func frames() -> CGFloat {
        let now = CACurrentMediaTime()
        defer { last = now }
        return CGFloat(min(0.05, max(0.001, now - last)) * 60)
    }
    mutating func reset() { last = CACurrentMediaTime() }
}

/// 「1コマで残りの k だけ近づく」を、n コマぶんにした割合
func approach(_ k: CGFloat, frames n: CGFloat) -> CGFloat { 1 - pow(1 - k, n) }

final class OverlayWindow: NSWindow {
    init() {
        super.init(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        isReleasedWhenClosed = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
    }
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

final class OverlayView: NSView {
    weak var fx: FX?
    override var isOpaque: Bool { false }
    /// レイヤーで動かす演出をのせる所（描いた絵の上に重ねる）
    let sprites = CALayer()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
    }
    required init?(coder: NSCoder) { fatalError("not supported") }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if sprites.superlayer == nil { layer?.addSublayer(sprites) }
        sprites.frame = bounds
        CATransaction.commit()
    }

    /// 描いた絵を手放す（しまっているあいだ、大きな透明の絵をメモリに残さない）
    func dropImage() {
        layer?.contents = nil
        needsDisplay = false
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext, let fx, let win = window else { return }
        ctx.clear(bounds)
        ctx.translateBy(x: -win.frame.minX, y: -win.frame.minY)
        fx.drawItems(ctx)
    }
}

final class FX {
    private let overlay = OverlayWindow()
    private let canvas = OverlayView()
    private var items: [FXItem] = []
    private var ticker: Ticker?
    private var drew = false        // 前のコマで絵を描いた（描くものがなくなったら、一度だけ消す）

    init() {
        canvas.fx = self
        overlay.contentView = canvas
    }

    var isSummoning: Bool { items.contains { $0 is SummonFX } }
    var isShaking: Bool { items.contains { $0 is ShakeFX } }
    /// 何か演出が動いているか（アプリを終わる前に、消えていく演出を見届けるため）
    var isBusy: Bool { !items.isEmpty }

    func add(_ item: FXItem, near win: NSWindow) {
        items.append(item)
        if item.drawsOverlay {
            let scr = (win.screen ?? NSScreen.screens.first(where: { $0.frame.intersects(win.frame) }) ?? NSScreen.main)?.frame ?? win.frame
            var f = win.frame.insetBy(dx: -360, dy: -360).intersection(scr)
            if f.isEmpty { f = scr }
            if overlay.isVisible { f = f.union(overlay.frame) }
            overlay.level = NSWindow.Level(rawValue: win.level.rawValue + 1)
            if overlay.frame != f {
                overlay.setFrame(f, display: false)
                canvas.layoutSubtreeIfNeeded()
                // もう動いている演出も、新しい範囲に合わせて置き直す（1コマだけずれて見えないように）
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                for it in items where it !== item { (it as? LayerFXItem)?.place(origin: f.origin) }
                CATransaction.commit()
            }
            if let l = item as? LayerFXItem {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                l.attach(to: canvas.sprites)
                l.place(origin: overlay.frame.origin)
                CATransaction.commit()
            } else {
                canvas.needsDisplay = true
            }
            if !overlay.isVisible {
                canvas.displayIfNeeded()
                overlay.orderFrontRegardless()
            }
        }
        if ticker == nil {
            ticker = Ticker.start(screen: win.screen) { [weak self] in self?.tick() ?? false }
        }
    }

    /// 1コマ進める。まだ動くものがあれば true
    private func tick() -> Bool {
        let now = CACurrentMediaTime()
        let current = items
        var alive: [FXItem] = []
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let origin = overlay.frame.origin
        for it in current {
            if it.step(now) {
                alive.append(it)
                (it as? LayerFXItem)?.place(origin: origin)
            } else {
                (it as? LayerFXItem)?.detach()
            }
        }
        CATransaction.commit()
        let added = items.filter { n in !current.contains { $0 === n } }   // step 中に追加された分
        items = alive + added
        // 絵で描くもの（ウィンドウが現れる・消えるときの粒子）があるときだけ、オーバーレイを描き直す
        let drawing = items.contains { $0.drawsOverlay && !($0 is LayerFXItem) }
        if drawing || drew { canvas.needsDisplay = true }
        drew = drawing
        if !items.contains(where: { $0.drawsOverlay }) && overlay.isVisible {
            overlay.orderOut(nil)
            canvas.dropImage()
            drew = false
        }
        if items.isEmpty {
            ticker = nil
            return false
        }
        return true
    }

    fileprivate func drawItems(_ ctx: CGContext) {
        for it in items where it.drawsOverlay && !(it is LayerFXItem) {
            ctx.saveGState()
            it.draw(ctx)
            ctx.restoreGState()
        }
    }
}

// MARK: - 小物

func clamp01(_ v: Double) -> Double { max(0, min(1, v)) }
func easeOut(_ t: Double) -> Double { 1 - pow(1 - t, 3) }
func smooth(_ t: Double) -> Double { t * t * (3 - 2 * t) }

func sparkle(_ ctx: CGContext, _ x: CGFloat, _ y: CGFloat, _ r: CGFloat, _ c: CGColor) {
    ctx.setStrokeColor(c)
    ctx.setLineWidth(1)
    ctx.move(to: CGPoint(x: x - r, y: y)); ctx.addLine(to: CGPoint(x: x + r, y: y))
    ctx.move(to: CGPoint(x: x, y: y - r)); ctx.addLine(to: CGPoint(x: x, y: y + r))
    ctx.strokePath()
    ctx.setFillColor(c)
    ctx.fill(CGRect(x: x - 1, y: y - 1, width: 2, height: 2))
}

// MARK: - 出現 / 消える アニメーション

enum SummonKind: String, CaseIterable {
    case fade, particle, glitch
}

/// 出現・消える演出。
/// fade / glitch は p = 0（消えている）〜 1（表示）で、消えるときは逆再生。
/// particle は出るときと消えるときで別の動き（集まってウィンドウになる／ほどけて舞い上がる）。
final class SummonFX: FXItem {
    let kind: SummonKind
    let showing: Bool
    private let win: AppWindow      // 動いているあいだに閉じられても困らないように、終わるまで持っておく
    private let box: NSView
    private let colors: [CGColor]          // [0] はカーソル色。残りはキラキラに混ぜるテーマの色
    private var accent: CGColor { colors[0] }
    private let blurRadius: Int
    private let setBlur: (Int) -> Void
    private let duration: Double
    private var start: CFTimeInterval = 0
    private let done: () -> Void
    private var p: Double = 0              // 表示の度合い
    private var t: Double = 0              // 経過（0〜1）

    private struct Part {
        var sx, sy: CGFloat     // ウィンドウから遠い側の点
        var cx, cy: CGFloat     // 曲線の制御点（ふわっと回り込む）
        var tx, ty: CGFloat     // ウィンドウ上の点
        var delay: Double
        var phase, speed: Double
        var color: CGColor
        var size: CGFloat
        var star: Bool
    }
    private var parts: [Part] = []
    // glitch 用
    private struct GlitchState {
        var on = true
        var dx: CGFloat = 0
        var ghost: CGFloat = 0
        var slices: [(top: CGFloat, h: CGFloat, dx: CGFloat)] = []
        var blocks: [(x: CGFloat, y: CGFloat, w: CGFloat, h: CGFloat, white: Bool)] = []
    }
    private var g = GlitchState()
    private var gStep = -1
    private var snap: CGImage?        // ウィンドウの中身の写し

    var drawsOverlay: Bool { kind != .fade }

    init(kind: SummonKind, showing: Bool, window: AppWindow, box: NSView,
         colors: [CGColor], speed: Double, blur: Int, setBlur: @escaping (Int) -> Void, done: @escaping () -> Void) {
        self.kind = kind
        self.showing = showing
        self.win = window
        self.box = box
        self.colors = colors.isEmpty ? [CGColor(gray: 1, alpha: 1)] : colors
        self.blurRadius = blur
        self.setBlur = setBlur
        self.done = done
        let d: Double
        switch kind {
        case .fade: d = 0.2
        case .particle: d = 0.4
        case .glitch: d = 0.4
        }
        duration = d * max(0.1, speed)
        prepare()
        start = CACurrentMediaTime()
        apply(0)
    }

    // MARK: 準備

    private func prepare() {
        win.hasShadow = false
        if kind == .glitch { prepareGlitch() }
        guard kind == .particle else { return }
        let f = win.frame
        let rad = win.cornerRadius
        let white = CGColor(gray: 1, alpha: 1)
        let swirl: CGFloat = Bool.random() ? 1 : -1      // 全体で同じ向きに渦を巻く
        func pick() -> CGColor {
            let r = Double.random(in: 0..<1)
            if r < 0.42 { return white }
            if r < 0.62 { return accent }
            return colors.count > 1 ? colors[Int.random(in: 1..<colors.count)] : accent
        }
        /// 角丸の縁の上のランダムな点
        func onEdge() -> CGPoint {
            let w = f.width - 2 * rad, h = f.height - 2 * rad
            let arc = .pi / 2 * rad
            let total = 2 * w + 2 * h + 4 * arc
            var d = CGFloat.random(in: 0..<total)
            if d < w { return CGPoint(x: f.minX + rad + d, y: f.maxY) }; d -= w
            if d < h { return CGPoint(x: f.maxX, y: f.maxY - rad - d) }; d -= h
            if d < w { return CGPoint(x: f.maxX - rad - d, y: f.minY) }; d -= w
            if d < h { return CGPoint(x: f.minX, y: f.minY + rad + d) }; d -= h
            // 4つの角
            let corner = Int(d / arc), a = (d - CGFloat(corner) * arc) / rad
            let centers = [CGPoint(x: f.maxX - rad, y: f.maxY - rad), CGPoint(x: f.maxX - rad, y: f.minY + rad),
                           CGPoint(x: f.minX + rad, y: f.minY + rad), CGPoint(x: f.minX + rad, y: f.maxY - rad)]
            let base: [CGFloat] = [.pi / 2, 0, -.pi / 2, .pi]
            let c = centers[min(corner, 3)], ang = base[min(corner, 3)] - a
            return CGPoint(x: c.x + cos(ang) * rad, y: c.y + sin(ang) * rad)
        }
        let n = 760
        parts.reserveCapacity(n)
        for i in 0..<n {
            let star = i < 120
            let edge = Double.random(in: 0..<1) < (star ? 0.7 : 0.55)
            let target = edge ? onEdge() : CGPoint(x: f.minX + CGFloat.random(in: 0...f.width), y: f.minY + CGFloat.random(in: 0...f.height))
            // 遠い側の点：出るときは周りから、消えるときは少し上へ舞い上がる
            let ang = CGFloat.random(in: 0..<(2 * .pi))
            let dist = showing ? CGFloat.random(in: 140...380) : CGFloat.random(in: 60...220)
            var far = CGPoint(x: target.x + cos(ang) * dist, y: target.y + sin(ang) * dist)
            if !showing { far.y += CGFloat.random(in: 50...170) }
            let mid = CGPoint(x: (far.x + target.x) / 2, y: (far.y + target.y) / 2)
            let dx = target.x - far.x, dy = target.y - far.y
            let curl = swirl * CGFloat.random(in: 0.2...0.45)
            let ctrl = CGPoint(x: mid.x - dy * curl, y: mid.y + dx * curl)
            // 消えるときは上の方からほどけていく
            let delay = showing
                ? Double.random(in: 0..<0.32) * (edge ? 0.8 : 1)
                : Double.random(in: 0..<0.12) + 0.22 * Double((f.maxY - target.y) / max(1, f.height))
            parts.append(Part(sx: far.x, sy: far.y, cx: ctrl.x, cy: ctrl.y, tx: target.x, ty: target.y,
                              delay: delay, phase: Double.random(in: 0..<(2 * .pi)), speed: Double.random(in: 6...14),
                              color: pick(), size: star ? CGFloat.random(in: 1.6...3.0) : CGFloat.random(in: 1.0...2.1), star: star))
        }
    }

    // MARK: 進行

    func step(_ now: CFTimeInterval) -> Bool {
        let tt = clamp01((now - start) / duration)
        apply(tt)
        if tt >= 1 { finish(); return false }
        return true
    }

    private func apply(_ tt: Double) {
        t = tt
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        switch kind {
        case .fade:
            p = showing ? tt : 1 - tt
            let e = easeOut(p)
            win.alphaValue = CGFloat(p)
            transform(scale: 0.96 + 0.04 * e, ty: -8 * (1 - e))
        case .particle:
            // 出るとき：キラキラが集まりきる少し前から、ウィンドウがふわっと現れる
            // 消えるとき：ウィンドウが先にほどけて、キラキラだけが残って舞い上がる
            p = showing ? easeOut(clamp01((tt - 0.42) / 0.45)) : 1 - easeOut(clamp01(tt / 0.4))
            win.alphaValue = CGFloat(p)
            transform(scale: 0.985 + 0.015 * p)
        case .glitch:
            p = showing ? tt : 1 - tt
            // 0.04秒ごとにカクッと状態を切り替える（なめらかに動かさないのが「ヴヴッ」のコツ）
            let stepIndex = Int((CACurrentMediaTime() - start) / 0.04)
            if stepIndex != gStep { gStep = stepIndex; rollGlitch() }
            if p >= 0.97 {
                win.alphaValue = 1
                transform()
            } else {
                win.alphaValue = g.on ? CGFloat(0.6 + 0.4 * p) : 0
                transform(tx: g.dx)
            }
        }
        if blurRadius > 0 {
            setBlur(Int(Double(blurRadius) * (kind == .glitch ? p * p * p : p)))
        }
        win.standardWindowButton(.closeButton)?.superview?.alphaValue = kind == .glitch ? (p > 0.95 ? 1 : 0) : CGFloat(p)
    }

    /// box の中心を軸に拡大縮小・移動
    private func transform(scale: Double = 1, tx: CGFloat = 0, ty: Double = 0) {
        guard let layer = box.layer else { return }
        let b = layer.bounds
        let dx = b.width / 2 - layer.anchorPoint.x * b.width
        let dy = b.height / 2 - layer.anchorPoint.y * b.height
        var m = CATransform3DMakeTranslation(-dx, -dy, 0)
        m = CATransform3DConcat(m, CATransform3DMakeScale(CGFloat(scale), CGFloat(scale), 1))
        m = CATransform3DConcat(m, CATransform3DMakeTranslation(dx + tx, dy + CGFloat(ty), 0))
        layer.transform = m
    }

    private func finish() {
        if showing { reset(); done() } else { done(); reset() }
    }

    private func reset() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        box.layer?.transform = CATransform3DIdentity
        CATransaction.commit()
        win.standardWindowButton(.closeButton)?.superview?.alphaValue = 1
        if blurRadius > 0 { setBlur(blurRadius) }
        win.alphaValue = 1
        win.hasShadow = true
        win.invalidateShadow()
        parts = []
        snap = nil
    }

    // MARK: 描画

    func draw(_ ctx: CGContext) {
        switch kind {
        case .particle: drawParticles(ctx)
        case .glitch: drawGlitch(ctx)
        case .fade:
            break
        }
    }

    private func drawParticles(_ ctx: CGContext) {
        let now = CACurrentMediaTime()
        let travel = showing ? 0.58 : 0.7
        for pt in parts {
            let local = (t - pt.delay) / travel            // この粒の進み具合
            if showing && local <= 0 { continue }
            let k = showing ? smooth(clamp01(local)) : easeOut(clamp01(local))
            // 出るとき：遠く → ウィンドウ。消えるとき：ウィンドウ → 遠く
            let u = CGFloat(showing ? k : 1 - k)
            let a1 = 1 - u
            let x = a1 * a1 * pt.sx + 2 * a1 * u * pt.cx + u * u * pt.tx
            let y = a1 * a1 * pt.sy + 2 * a1 * u * pt.cy + u * u * pt.ty
            let tw = 0.55 + 0.45 * sin(pt.phase + now * pt.speed)
            var alpha: Double
            var grow: CGFloat = 1
            if showing {
                let fadeIn = clamp01(local / 0.18)
                let arrived = max(0, local - 1)                 // 着いてからの時間（粒の進み具合の単位）
                alpha = fadeIn * max(0, 1 - arrived / 0.35)
                if arrived > 0 { grow = 1 + CGFloat(max(0, 0.6 - arrived * 2)) }   // 着いた瞬間に少しだけ弾ける
            } else {
                let emerge = local < 0 ? 0.0 : clamp01(local / 0.1)
                alpha = emerge * pow(max(0, 1 - clamp01(local)), 1.3)
                if local < 0 { continue }
            }
            alpha *= tw
            if alpha <= 0.01 { continue }
            ctx.setAlpha(CGFloat(alpha))
            if pt.star {
                sparkle(ctx, x, y, pt.size * grow * CGFloat(0.8 + 0.4 * tw), pt.color)
            } else {
                ctx.setFillColor(pt.color)
                let r = pt.size * grow
                ctx.fillEllipse(in: CGRect(x: x - r / 2, y: y - r / 2, width: r, height: r))
            }
        }
        ctx.setAlpha(1)
        if showing { drawShimmer(ctx) }
    }

    // MARK: glitch（画面が乗っ取られるような白黒のデジタルノイズ）

    private func prepareGlitch() {
        guard let view = win.contentView, view.bounds.width > 0,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        snap = rep.cgImage
    }

    private func rollGlitch() {
        let amp = CGFloat(1 - p)
        g.on = p > 0.8 || Double.random(in: 0..<1) < 0.35 + 0.6 * p
        g.dx = (Bool.random() ? -1 : 1) * CGFloat.random(in: 3...13) * amp
        g.ghost = Double.random(in: 0..<1) < 0.6 * Double(amp) ? (Bool.random() ? -1 : 1) * CGFloat.random(in: 4...12) * amp : 0
        let n = Int(((2 + CGFloat.random(in: 0...5)) * amp).rounded())
        g.slices = (0..<n).map { _ in
            (top: CGFloat.random(in: 0...0.92), h: CGFloat.random(in: 0.02...0.16), dx: (Bool.random() ? -1 : 1) * CGFloat.random(in: 10...80) * amp)
        }
        let m = Int(((4 + CGFloat.random(in: 0...10)) * amp).rounded())
        g.blocks = (0..<m).map { _ in
            (x: CGFloat.random(in: 0...1), y: CGFloat.random(in: 0...1), w: CGFloat.random(in: 6...96), h: CGFloat.random(in: 1...6), white: Double.random(in: 0..<1) < 0.55)
        }
    }

    private func drawGlitch(_ ctx: CGContext) {
        guard g.on, p < 0.97 else { return }
        let f = win.frame
        let x0 = f.minX + g.dx
        // 白い残像
        if g.ghost != 0 {
            ctx.setFillColor(CGColor(gray: 1, alpha: 0.07))   // まぶしくならないよう、ごく薄く
            ctx.addPath(CGPath(roundedRect: CGRect(x: x0 + g.ghost, y: f.minY, width: f.width, height: f.height),
                               cornerWidth: win.cornerRadius, cornerHeight: win.cornerRadius, transform: nil))
            ctx.fillPath()
        }
        let img = snap
        // 中身を横に切り裂いて、左右にずらす
        if let src = img {
            let iw = CGFloat(src.width), ih = CGFloat(src.height)
            for s in g.slices {
                let crop = CGRect(x: 0, y: (s.top * ih).rounded(), width: iw, height: max(1, (s.h * ih).rounded()))
                guard let part = src.cropping(to: crop) else { continue }
                let y = f.maxY - (s.top + s.h) * f.height
                ctx.draw(part, in: CGRect(x: x0 + s.dx, y: y, width: f.width, height: s.h * f.height))
            }
        }
        // 白と黒のデジタルノイズ
        for b in g.blocks {
            ctx.setFillColor(CGColor(gray: b.white ? 1 : 0, alpha: 0.9))
            ctx.fill(CGRect(x: x0 + b.x * (f.width - b.w), y: f.minY + b.y * (f.height - b.h), width: b.w, height: b.h))
        }
    }

    /// 現れる瞬間に、ガラスの上を光がすっと横切る
    private func drawShimmer(_ ctx: CGContext) {
        let s = clamp01((t - 0.55) / 0.4)
        guard s > 0 && s < 1 else { return }
        let f = win.frame
        let band = f.width * 0.22
        let x = f.minX - band + (f.width + band * 2) * CGFloat(smooth(s))
        ctx.saveGState()
        ctx.addPath(CGPath(roundedRect: f, cornerWidth: win.cornerRadius, cornerHeight: win.cornerRadius, transform: nil))
        ctx.clip()
        let path = CGMutablePath()
        path.move(to: CGPoint(x: x - band / 2 + 60, y: f.maxY))
        path.addLine(to: CGPoint(x: x + band / 2 + 60, y: f.maxY))
        path.addLine(to: CGPoint(x: x + band / 2 - 60, y: f.minY))
        path.addLine(to: CGPoint(x: x - band / 2 - 60, y: f.minY))
        path.closeSubpath()
        ctx.addPath(path)
        ctx.setFillColor(CGColor(gray: 1, alpha: CGFloat(0.09 * sin(Double.pi * s))))
        ctx.fillPath()
        ctx.restoreGState()
    }
}

// MARK: - ビープでぶるっ

final class ShakeFX: FXItem {
    private let win: NSWindow
    private let base: NSPoint
    private let start = CACurrentMediaTime()
    private static let keys: [CGFloat] = [0, -7, 6, -5, 4, -3, 2, -1, 0]
    var drawsOverlay: Bool { false }

    init(window: NSWindow) {
        win = window
        base = window.frame.origin
    }

    func step(_ now: CFTimeInterval) -> Bool {
        let t = (now - start) / 0.38
        if t >= 1 { win.setFrameOrigin(base); return false }
        let f = t * Double(Self.keys.count - 1)
        let i = Int(f)
        let fr = CGFloat(f - Double(i))
        let dx = Self.keys[i] + (Self.keys[i + 1] - Self.keys[i]) * fr
        win.setFrameOrigin(NSPoint(x: base.x + dx, y: base.y))
        return true
    }

    func draw(_ ctx: CGContext) {}
}

// MARK: - キラキラの絵（GPU で動かすので、形は一度だけ描いておく）

enum SparkleImage {
    /// 絵の中のキラキラの大きさ（腕の長さ）。レイヤーの拡大で、それぞれの大きさにする
    static let radius: CGFloat = 5
    static let side: CGFloat = radius * 2 + 2
    private static var cache: [String: CGImage] = [:]

    /// 色ごとに1枚（十字の光と、まん中の点）
    static func image(_ c: CGColor) -> CGImage? {
        let key = (c.components ?? []).map { String(format: "%.3f", $0) }.joined(separator: ",")
        if let img = cache[key] { return img }
        let scale: CGFloat = 3          // 拡大しても粗くならないように、細かめに描く
        let px = Int(side * scale)
        guard let ctx = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.scaleBy(x: scale, y: scale)
        sparkle(ctx, side / 2, side / 2, radius, c)
        let img = ctx.makeImage()
        if cache.count > 64 { cache.removeAll() }
        cache[key] = img
        return img
    }

    /// キラキラ1つぶんのレイヤー
    static func layer(_ c: CGColor) -> CALayer {
        let l = CALayer()
        l.contents = image(c)
        l.bounds = CGRect(x: 0, y: 0, width: side, height: side)
        l.contentsScale = 3
        return l
    }
}

// MARK: - キラキラ（タイプ中は少し、カーソルからこぼれる）

final class SparkFX: LayerFXItem {
    private var x, y, vx, vy: CGFloat
    private var life: Double = 0
    private let maxLife: Double
    private let size: CGFloat
    private let phase: Double
    private let color: CGColor
    private var last = CACurrentMediaTime()
    private var sprite: CALayer?
    var drawsOverlay: Bool { true }

    init(at p: CGPoint, color: CGColor, burst: Bool = false) {
        x = p.x
        y = p.y
        if burst {
            let a = CGFloat.random(in: 0..<(2 * .pi))
            let v = CGFloat.random(in: 0.8...2.6)
            vx = cos(a) * v
            vy = sin(a) * v + 0.8
            maxLife = Double.random(in: 0.6...1.1)
            size = CGFloat.random(in: 2...4.5)
        } else {
            vx = CGFloat.random(in: -0.6...0.6)
            vy = CGFloat.random(in: 0.2...1.0)
            maxLife = Double.random(in: 0.45...0.8)
            size = CGFloat.random(in: 1.5...3.5)
        }
        phase = Double.random(in: 0..<(2 * .pi))
        self.color = color
    }

    func step(_ now: CFTimeInterval) -> Bool {
        let dt = min(0.05, now - last)
        last = now
        life += dt
        let fr = CGFloat(dt * 60)
        vy -= 0.05 * fr
        x += vx * fr
        y += vy * fr
        return life < maxLife
    }

    func attach(to root: CALayer) {
        let l = SparkleImage.layer(color)
        root.addSublayer(l)
        sprite = l
    }

    func place(origin: CGPoint) {
        guard let l = sprite else { return }
        let k = life / maxLife
        let tw = 0.5 + 0.5 * abs(sin(phase + life * 18))
        l.position = CGPoint(x: x - origin.x, y: y - origin.y)
        l.opacity = Float((1 - k) * tw)
        let r = size * CGFloat(1 - k * 0.5) + 1
        l.setAffineTransform(CGAffineTransform(scaleX: r / SparkleImage.radius, y: r / SparkleImage.radius))
    }

    func detach() { sprite?.removeFromSuperlayer(); sprite = nil }
}

// MARK: - はじけるキラキラ（エンター・タブの切り替えなど）。CAEmitterLayer で GPU に任せる

final class BurstFX: LayerFXItem {
    private let at: CGPoint
    private let count: Int
    private let colors: [CGColor]          // [0] が多め（2/3）、[1] が少なめ（1/3）
    private let start = CACurrentMediaTime()
    private var emitter: CAEmitterLayer?
    private static let life: Double = 1.1
    var drawsOverlay: Bool { true }

    /// count 個のキラキラを、at（画面座標）から一度にはじけさせる
    init(at: CGPoint, count: Int, main: CGColor, sub: CGColor) {
        self.at = at
        self.count = count
        self.colors = [main, sub]
    }

    func step(_ now: CFTimeInterval) -> Bool {
        // はじけるのは最初の一瞬だけ。あとは出たキラキラが消えるのを待つ
        // （止めるのはコマの合図のときなので、0.03 秒を過ぎた最初のコマで。出る数は設定の数の前後になる）
        if now - start >= 0.03, let e = emitter, e.birthRate != 0 { e.birthRate = 0 }
        return now - start < Self.life + 0.1
    }

    func attach(to root: CALayer) {
        let e = CAEmitterLayer()
        e.emitterPosition = .zero
        e.emitterShape = .point
        e.renderMode = .additive        // 重なったところは明るく光る
        e.beginTime = CACurrentMediaTime()
        let shares: [Float] = [2.0 / 3.0, 1.0 / 3.0]
        e.emitterCells = zip(colors, shares).map { color, share in
            let c = CAEmitterCell()
            c.contents = SparkleImage.image(color)
            c.contentsScale = 3
            c.birthRate = Float(count) * share / 0.04     // 0.04 秒で count 個
            c.lifetime = Float(0.85)
            c.lifetimeRange = 0.25
            c.velocity = 100                // 60fps で 1 コマ 0.8〜2.6 の速さ
            c.velocityRange = 55
            c.emissionRange = .pi * 2
            c.yAcceleration = -150          // 少し落ちる
            c.scale = 0.65                  // 腕の長さ 2〜4.5 くらい
            c.scaleRange = 0.25
            c.scaleSpeed = -0.3
            c.alphaSpeed = -1.0
            c.alphaRange = 0.4              // またたくように、濃さを少しずつちがえる
            c.spinRange = 2
            return c
        }
        root.addSublayer(e)
        emitter = e
    }

    func place(origin: CGPoint) {
        // レイヤーごと動かす（もう出ているキラキラも、いっしょに動くように）
        emitter?.position = CGPoint(x: at.x - origin.x, y: at.y - origin.y)
    }

    func detach() { emitter?.removeFromSuperlayer(); emitter = nil }
}

// MARK: - 文字を消したとき、キラキラが吸い込まれていく

final class SuckFX: LayerFXItem {
    private let cx, cy: CGFloat          // 吸い込まれる先（消えた文字）
    private let ox, oy: CGFloat          // 出てくる場所（中心からのずれ）
    private let delay: Double
    private let duration: Double
    private let size: CGFloat
    private let twist: CGFloat           // 吸い込まれながら少し回る
    private let phase: Double
    private let color: CGColor
    private let start = CACurrentMediaTime()
    private var sprite: CALayer?
    var drawsOverlay: Bool { true }

    init(into center: CGPoint, color: CGColor) {
        cx = center.x
        cy = center.y
        let a = CGFloat.random(in: 0..<(2 * .pi))
        let r = CGFloat.random(in: 12...26)
        ox = cos(a) * r
        oy = sin(a) * r
        delay = Double.random(in: 0..<0.06)
        duration = Double.random(in: 0.2...0.3)
        size = CGFloat.random(in: 1.4...2.8)
        twist = CGFloat.random(in: -0.9...0.9)
        phase = Double.random(in: 0..<(2 * .pi))
        self.color = color
    }

    func step(_ now: CFTimeInterval) -> Bool { now - start < delay + duration }

    func attach(to root: CALayer) {
        let l = SparkleImage.layer(color)
        l.opacity = 0
        root.addSublayer(l)
        sprite = l
    }

    func place(origin: CGPoint) {
        guard let l = sprite else { return }
        let now = CACurrentMediaTime()
        let k = clamp01((now - start - delay) / duration)
        guard k > 0 else { l.opacity = 0; return }
        let e = CGFloat(k * k)                       // だんだん速く吸い込まれる
        let ang = twist * e
        let rx = ox * cos(ang) - oy * sin(ang), ry = ox * sin(ang) + oy * cos(ang)
        let tw = 0.6 + 0.4 * sin(phase + now * 30)
        let appear = min(1, k / 0.2)
        l.position = CGPoint(x: cx + rx * (1 - e) - origin.x, y: cy + ry * (1 - e) - origin.y)
        l.opacity = Float(CGFloat(appear * tw) * (1 - e * 0.5))
        let r = size * (1 - e * 0.7) + 0.6
        l.setAffineTransform(CGAffineTransform(scaleX: r / SparkleImage.radius, y: r / SparkleImage.radius))
    }

    func detach() { sprite?.removeFromSuperlayer(); sprite = nil }
}


// MARK: - 画面分割・タブの開け閉め

/// 分割したとき：仕切りの線が、真ん中から両端へ光りながらのびて、ふわっと消える
final class SplitBeamFX: LayerFXItem {
    private let a, b: CGPoint            // 線の両端（画面座標）
    private let color: CGColor
    private let start = CACurrentMediaTime()
    private static let grow = 0.24       // のびきるまで
    private static let fade = 0.4        // 消えるまで
    private var group: CALayer?
    private let glow = CAShapeLayer(), core = CAShapeLayer()
    private let tips = [SparkleImage.layer(CGColor(gray: 1, alpha: 1)), SparkleImage.layer(CGColor(gray: 1, alpha: 1))]
    var drawsOverlay: Bool { true }

    init(from a: CGPoint, to b: CGPoint, color: CGColor) {
        self.a = a
        self.b = b
        self.color = color
    }

    func step(_ now: CFTimeInterval) -> Bool { now - start < Self.grow + Self.fade }

    func attach(to root: CALayer) {
        let g = CALayer()
        g.frame = root.bounds
        // にじむ光（影でぼかす）と、白っぽい芯
        glow.strokeColor = color
        glow.lineWidth = 2.5
        glow.lineCap = .round
        glow.shadowColor = color
        glow.shadowRadius = 6
        glow.shadowOpacity = 1
        glow.shadowOffset = .zero
        core.strokeColor = CGColor(gray: 1, alpha: 0.85)
        core.lineWidth = 0.8
        core.lineCap = .round
        for l in [glow, core] { l.frame = g.bounds; l.fillColor = nil; g.addSublayer(l) }
        for t in tips { t.setAffineTransform(CGAffineTransform(scaleX: 0.8, y: 0.8)); g.addSublayer(t) }
        root.addSublayer(g)
        group = g
    }

    func place(origin: CGPoint) {
        let t = CACurrentMediaTime() - start
        let gr = CGFloat(easeOut(clamp01(t / Self.grow)))
        let f = clamp01((t - Self.grow) / Self.fade)
        let mid = CGPoint(x: (a.x + b.x) / 2 - origin.x, y: (a.y + b.y) / 2 - origin.y)
        let p0 = CGPoint(x: mid.x + (a.x - origin.x - mid.x) * gr, y: mid.y + (a.y - origin.y - mid.y) * gr)
        let p1 = CGPoint(x: mid.x + (b.x - origin.x - mid.x) * gr, y: mid.y + (b.y - origin.y - mid.y) * gr)
        let path = CGMutablePath()
        path.move(to: p0)
        path.addLine(to: p1)
        glow.path = path
        core.path = path
        group?.opacity = Float(1 - f)
        // のびている先っぽにキラッ
        tips[0].position = p0
        tips[1].position = p1
        for tip in tips { tip.opacity = gr < 1 ? 1 : 0 }
    }

    func detach() { group?.removeFromSuperlayer(); group = nil }
}

/// 閉じた画面・タブ：最後の姿（カードにした写し）が、少し縮んで浮き上がりながら消えていく
final class PoofFX: LayerFXItem {
    private let image: CGImage
    private let rect: CGRect             // 画面座標
    private let start = CACurrentMediaTime()
    private static let duration = 0.32
    private var card: CALayer?
    var drawsOverlay: Bool { true }

    init(image: CGImage, rect: CGRect) {
        self.image = image
        self.rect = rect
    }

    func step(_ now: CFTimeInterval) -> Bool { now - start < Self.duration }

    func attach(to root: CALayer) {
        let l = CALayer()
        l.contents = image
        l.contentsGravity = .resize
        l.bounds = CGRect(origin: .zero, size: rect.size)
        l.minificationFilter = .trilinear
        root.addSublayer(l)
        card = l
    }

    func place(origin: CGPoint) {
        guard let l = card else { return }
        let k = CGFloat(easeOut(clamp01((CACurrentMediaTime() - start) / Self.duration)))
        let s = 1 - 0.07 * k
        l.position = CGPoint(x: rect.midX - origin.x, y: rect.midY + 8 * k - origin.y)
        l.setAffineTransform(CGAffineTransform(scaleX: s, y: s))
        l.opacity = Float(1 - k)
    }

    func detach() { card?.removeFromSuperlayer(); card = nil }
}
