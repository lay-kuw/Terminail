import AppKit

/// 右上に出すお知らせ1枚の中身（長いコマンドの終わり・AI の完了・AI の承認待ちや質問）
struct Notice {
    enum Tone { case approve, deny, plain }
    /// 下に横並びで出すボタン（承認待ちの Deny / Approve、質問の Open Terminail）
    struct Choice {
        var label: String
        var tone = Tone.plain
        var afterReading = false    // 中身を最後まで見てから押せる（承認）
    }
    var tabIcon = ""                // タブのアイコン
    var tabColor = NSColor.white
    var badge = ""                  // AI の名前（バッジで出す。空なら出さない）
    var badgeColor = NSColor.systemOrange
    var project = ""                // プロジェクト（フォルダ）の名前
    var title = ""
    var subtitle = ""
    var detailLabel = ""            // 中身の箱の見出し（「Bash」など）
    var detail = ""                 // コマンドやファイル（等幅）
    var choices: [Choice] = []
    var dark = true
}

/// 画面の右上に出るお知らせ。macOS の通知に近いカードで、すっと降りてきて上から並ぶ。
/// 選択肢のないものは数秒で消える（マウスを乗せているあいだは待つ）。選択肢のあるものは、答えるか閉じるまで出しっぱなし。
/// クリックするとそのタブへ。どれかが消えたら、下のものは上へ詰める。
final class Toaster {
    private final class Toast {
        let panel: NSPanel
        let card: NoticeCard
        let key: String?
        var vf: NSRect
        var onClick: () -> Void
        var onChoice: ((Int) -> Void)?
        var onClose: (() -> Void)?
        var anim: Ticker?
        var hideToken = 0           // 中身を入れかえたら増やす（前の中身のために予約した、自動で消す処理を取り消す）
        init(panel: NSPanel, card: NoticeCard, key: String?, vf: NSRect, onClick: @escaping () -> Void) {
            self.panel = panel
            self.card = card
            self.key = key
            self.vf = vf
            self.onClick = onClick
        }
    }
    private var toasts: [Toast] = []
    private static let gap: CGFloat = 10
    private static let margin: CGFloat = 14

    /// 知らせを出す。key が同じものがもう出ていれば、その場で中身を入れかえる（承認待ちの選択肢が出たときなど）
    /// onChoice：押したボタンの番号　onClose：× で閉じた
    func show(_ n: Notice, near win: NSWindow, key: String? = nil, onChoice: ((Int) -> Void)? = nil, onClose: (() -> Void)? = nil,
              onClick: @escaping () -> Void) {
        if let key, let t = toasts.first(where: { $0.key == key }) {
            t.card.notice = n
            t.onClick = onClick
            t.onChoice = onChoice
            t.onClose = onClose
            t.hideToken += 1
            if n.choices.isEmpty { autoHide(t, after: 5) }
            let size = t.card.fittingSize
            var f = t.panel.frame
            f.origin.y += f.height - size.height     // 上の辺はそのままで高さを変える
            f.size = size
            t.panel.setFrame(f, display: true)
            restack()
            return
        }
        let card = NoticeCard(notice: n)
        let size = card.fittingSize
        let panel = NSPanel(contentRect: NSRect(origin: .zero, size: size),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.appearance = NSAppearance(named: n.dark ? .darkAqua : .aqua)

        let blur = NSVisualEffectView(frame: NSRect(origin: .zero, size: size))
        blur.material = .popover
        blur.blendingMode = .behindWindow
        blur.state = .active
        blur.maskImage = GlassView.mask(NoticeCard.corner)
        blur.autoresizingMask = [.width, .height]
        card.frame = blur.bounds
        card.autoresizingMask = [.width, .height]
        blur.addSubview(card)
        panel.contentView = blur

        // ウィンドウがある画面の右上（ウィンドウがしまってあればマウスのある画面）
        let scr = (win.isVisible ? win.screen : nil)
            ?? NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main
        let vf = scr?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let toast = Toast(panel: panel, card: card, key: key, vf: vf, onClick: onClick)
        toast.onChoice = onChoice
        toast.onClose = onClose
        card.onClick = { [weak self, weak toast] in
            guard let toast else { return }
            toast.onClick()
            self?.dismiss(toast)
        }
        card.onClose = { [weak self, weak toast] in
            guard let toast else { return }
            self?.dismiss(toast)
            toast.onClose?()
        }
        card.onChoice = { [weak self, weak toast] i in
            guard let toast else { return }
            let run = toast.onChoice
            self?.dismiss(toast)
            run?(i)
        }
        toasts.append(toast)

        let target = frame(for: toasts.count - 1)
        panel.setFrame(target.offsetBy(dx: 0, dy: 12), display: false)
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        animate(toast, to: target, alpha: 1)
        if n.choices.isEmpty { autoHide(toast, after: 5) }
    }

    /// その画面の知らせを消す（AI の承認待ちが終わったときなど）
    func dismiss(key: String) {
        for t in toasts where t.key == key { dismiss(t) }
    }

    /// key の知らせが出ているか
    func showing(key: String) -> Bool { toasts.contains { $0.key == key } }

    private func autoHide(_ t: Toast, after s: Double) {
        let token = t.hideToken
        DispatchQueue.main.asyncAfter(deadline: .now() + s) { [weak self, weak t] in
            guard let self, let t, t.hideToken == token, self.toasts.contains(where: { $0 === t }) else { return }
            if t.card.hovering { self.autoHide(t, after: 1.5) } else { self.dismiss(t) }
        }
    }

    private func dismiss(_ t: Toast) {
        guard let i = toasts.firstIndex(where: { $0 === t }) else { return }
        toasts.remove(at: i)
        t.card.onChoice = nil
        t.card.onClick = nil
        animate(t, to: t.panel.frame, alpha: 0, duration: 0.2) { t.panel.orderOut(nil) }
        restack()
    }

    /// i 番目の知らせの場所（上から、それぞれの高さぶん詰めて並べる）
    private func frame(for i: Int) -> NSRect {
        let t = toasts[i]
        let vf = t.vf
        let above = toasts.prefix(i).reduce(CGFloat(0)) { $0 + $1.panel.frame.height + Self.gap }
        let size = t.panel.frame.size
        return NSRect(x: vf.maxX - size.width - Self.margin, y: vf.maxY - Self.margin - above - size.height,
                      width: size.width, height: size.height)
    }

    /// 並び直す（消えたものの下にいたものを、上へ詰める）
    private func restack() {
        for i in toasts.indices {
            let target = frame(for: i)
            // 動いている途中のものも、いまの大きさと場所で動かし直す（前の大きさに戻されないように）
            if toasts[i].panel.frame != target || toasts[i].anim != nil { animate(toasts[i], to: target, alpha: 1) }
        }
    }

    /// ウィンドウの位置と濃さを、なめらかに動かす（NSWindow の animator は位置を動かさないことがあるので自分で）
    private func animate(_ t: Toast, to target: NSRect, alpha: CGFloat, duration: Double = 0.25,
                         done: (() -> Void)? = nil) {
        t.anim?.stop()
        let from = t.panel.frame, a0 = t.panel.alphaValue
        let start = CACurrentMediaTime()
        // 動いているあいだは、この動きが知らせを持っておく（並びから外した直後の、消えていく動きも最後まで見せる）
        // 画面の描き換えに合わせて動かす（ProMotion なら 120Hz）
        t.anim = Ticker.start(screen: t.panel.screen) {
            let x = min(1, (CACurrentMediaTime() - start) / duration)
            let k = CGFloat(1 - pow(1 - x, 3))          // ease-out
            func mix(_ p: CGFloat, _ q: CGFloat) -> CGFloat { p + (q - p) * k }
            t.panel.setFrame(NSRect(x: mix(from.minX, target.minX), y: mix(from.minY, target.minY),
                                    width: target.width, height: target.height), display: true)
            t.panel.alphaValue = mix(a0, alpha)
            if x >= 1 {
                t.anim = nil
                done?()
                return false
            }
            return true
        }
    }
}

/// お知らせのカード。
/// ┌────────────────────────────────────┐
/// │ [App] ✦ (Claude Code) Terminail      │  ← アプリのアイコン・タブのアイコン・AI のバッジ・プロジェクト
/// │ Wants to use Bash                    │  ← 見出し
/// │ Push the current branch to origin    │  ← 説明
/// │ ┌ Bash ──────────────────────────┐ │
/// │ │ git push origin main           │ │  ← コマンドやファイル（等幅・12行まで。長ければスクロール）
/// │ └────────────────────────────────┘ │
/// │ [    Deny    ]  [   Approve    ]     │  ← ボタンは横に並べる（淡い赤・淡い緑）
/// └────────────────────────────────────┘
private final class NoticeCard: NSView {
    static let corner: CGFloat = 16
    private static let width: CGFloat = 320
    private static let pad: CGFloat = 12
    private static let headerH: CGFloat = 18
    private static let buttonH: CGFloat = 28
    private static let maxDetailLines = 12

    var notice: Notice {
        didSet {
            hover = .none
            pressed = .none
            layout = makeLayout()
            if notice.detail != oldValue.detail { scroll?.removeFromSuperview(); scroll = nil }
            placeScroll()
            needsDisplay = true
        }
    }
    var onClick: (() -> Void)?
    var onClose: (() -> Void)?
    var onChoice: ((Int) -> Void)?
    private(set) var hovering = false

    private enum Part: Equatable { case none, body, close, choice(Int) }
    private var hover: Part = .none { didSet { if hover != oldValue { needsDisplay = true } } }
    private var pressed: Part = .none { didSet { if pressed != oldValue { needsDisplay = true } } }

    init(notice: Notice) {
        self.notice = notice
        super.init(frame: NSRect(x: 0, y: 0, width: Self.width, height: 100))
        layout = makeLayout()
        placeScroll()
    }
    deinit { NotificationCenter.default.removeObserver(self) }
    required init?(coder: NSCoder) { fatalError("not supported") }

    override var isFlipped: Bool { true }

    // MARK: 文字

    private static let titleFont = NSFont.systemFont(ofSize: 13, weight: .semibold)
    private static let bodyFont = NSFont.systemFont(ofSize: 12, weight: .regular)
    private static let projectFont = NSFont.systemFont(ofSize: 11.5, weight: .medium)
    private static let monoFont = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
    private static let smallFont = NSFont.systemFont(ofSize: 10, weight: .semibold)
    private static let buttonFont = NSFont.systemFont(ofSize: 12.5, weight: .semibold)

    private var inner: CGFloat { Self.width - Self.pad * 2 }

    private static func para(_ mode: NSLineBreakMode) -> NSParagraphStyle {
        let p = NSMutableParagraphStyle()
        p.lineBreakMode = mode
        return p
    }
    private static func text(_ s: String, _ font: NSFont, _ color: NSColor, wrap: Bool = true) -> NSAttributedString {
        NSAttributedString(string: s, attributes: [.font: font, .foregroundColor: color,
                                                   .paragraphStyle: para(wrap ? .byWordWrapping : .byTruncatingTail)])
    }
    private static func mono(_ s: String, _ font: NSFont) -> NSAttributedString {
        NSAttributedString(string: s,       // 承認する中身なので、書き換えずにそのまま見せる
                           attributes: [.font: font, .foregroundColor: NSColor.labelColor, .paragraphStyle: para(.byCharWrapping)])
    }

    /// 折り返した高さ（lines 行まで）
    private static func height(_ t: NSAttributedString, width: CGFloat, lines: Int) -> CGFloat {
        guard t.length > 0 else { return 0 }
        let font = t.attribute(.font, at: 0, effectiveRange: nil) as? NSFont ?? bodyFont
        let full = ceil(t.boundingRect(with: NSSize(width: width, height: .greatestFiniteMagnitude),
                                       options: [.usesLineFragmentOrigin, .usesFontLeading]).height)
        return min(full, line(font) * CGFloat(lines))
    }
    private static func line(_ f: NSFont) -> CGFloat { ceil(f.ascender - f.descender + f.leading) }

    private static func ink(_ hue: NSColor, dark: Bool) -> NSColor {
        hue.blended(withFraction: dark ? 0.35 : 0.32, of: dark ? .white : .black) ?? hue
    }

    // MARK: 配置（上から）

    private struct Layout {
        var header = NSRect.zero, title = NSRect.zero, subtitle = NSRect.zero, box = NSRect.zero
        var choices: [NSRect] = []
        var height: CGFloat = 0
        var long = false            // 中身が箱に入りきらない（スクロールで見せる）
    }
    private var layout = Layout()   // 中身が替わったときだけ計算する（長い中身を、マウスが動くたびに測らないように）

    private func makeLayout() -> Layout {
        let n = notice
        var l = Layout()
        var y = Self.pad
        l.header = NSRect(x: Self.pad, y: y, width: inner, height: Self.headerH)
        y += Self.headerH + 8
        if !n.title.isEmpty {
            let h = Self.height(Self.text(n.title, Self.titleFont, .labelColor), width: inner, lines: 3)
            l.title = NSRect(x: Self.pad, y: y, width: inner, height: h)
            y += h + 2
        }
        if !n.subtitle.isEmpty {
            let h = Self.height(Self.text(n.subtitle, Self.bodyFont, .labelColor), width: inner, lines: 3)
            l.subtitle = NSRect(x: Self.pad, y: y, width: inner, height: h)
            y += h + 2
        }
        if !n.detail.isEmpty {
            y += 6
            let label: CGFloat = n.detailLabel.isEmpty ? 0 : 15
            let full = Self.height(Self.mono(n.detail, Self.monoFont), width: inner - 20, lines: .max)
            let h = min(full, Self.line(Self.monoFont) * CGFloat(Self.maxDetailLines))
            l.long = full > h + 0.5
            l.box = NSRect(x: Self.pad, y: y, width: inner, height: h + label + 14)
            y += l.box.height
        }
        if !n.choices.isEmpty {
            // ボタンは同じ幅で横に並べる
            y += 10
            let k = CGFloat(n.choices.count)
            let bw = (inner - 8 * (k - 1)) / k
            l.choices = n.choices.indices.map { NSRect(x: Self.pad + CGFloat($0) * (bw + 8), y: y, width: bw, height: Self.buttonH) }
            y += Self.buttonH
        }
        l.height = y + Self.pad + (n.choices.isEmpty && n.detail.isEmpty ? 1 : 0)
        return l
    }

    override var fittingSize: NSSize { NSSize(width: Self.width, height: layout.height) }

    // MARK: 長い中身のスクロール

    private var scroll: NSScrollView?
    private var unread = false { didSet { if unread != oldValue { needsDisplay = true } } }

    /// 箱の中で、見出しの下の文字の場所
    private func textRect(_ l: Layout) -> NSRect {
        var r = l.box.insetBy(dx: 10, dy: 7)
        if !notice.detailLabel.isEmpty {
            r.origin.y += 15
            r.size.height -= 15
        }
        return r
    }

    /// 入りきらない中身は、箱の中でスクロールして全部読めるようにする（同じ中身の出し直しなら、読んでいた場所のまま）
    private func placeScroll() {
        guard layout.long else { unread = false; return }
        var r = textRect(layout)
        r.size.width += 8           // スクロールバーは文字の右の余白に出す
        if let scroll { scroll.frame = r; return }
        let s = NSScrollView(frame: r)
        s.drawsBackground = false
        s.hasVerticalScroller = true
        s.scrollerStyle = .overlay
        s.verticalScroller?.controlSize = .mini
        s.horizontalScrollElasticity = .none
        s.documentView = LongText(Self.mono(notice.detail, Self.monoFont), width: inner - 20, fullWidth: r.width)
        s.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(scrolled), name: NSView.boundsDidChangeNotification, object: s.contentView)
        addSubview(s)
        scroll = s
        unread = true
    }

    @objc private func scrolled(_ n: Notification) {
        guard let s = scroll, n.object as? NSClipView === s.contentView, let d = s.documentView else { return }
        if s.contentView.bounds.maxY >= d.frame.height - 2 { unread = false }
    }

    private func enabled(_ i: Int) -> Bool { notice.choices.indices.contains(i) && !(unread && notice.choices[i].afterReading) }

    private var closeRect: NSRect { NSRect(x: 4, y: 4, width: 16, height: 16) }

    // MARK: 描画

    override func draw(_ dirtyRect: NSRect) {
        let n = notice
        let l = layout
        let dark = n.dark

        // ふちの細い線（macOS の通知と同じく、うっすら）
        NSColor.labelColor.withAlphaComponent(dark ? 0.14 : 0.08).setStroke()
        let edge = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: Self.corner - 0.5, yRadius: Self.corner - 0.5)
        edge.lineWidth = 1
        edge.stroke()

        drawHeader(l.header, dark: dark)

        if !n.title.isEmpty {
            Self.text(n.title, Self.titleFont, .labelColor)
                .draw(with: l.title, options: [.usesLineFragmentOrigin, .usesFontLeading, .truncatesLastVisibleLine])
        }
        if !n.subtitle.isEmpty {
            Self.text(n.subtitle, Self.bodyFont, n.title.isEmpty ? .labelColor : .secondaryLabelColor)
                .draw(with: l.subtitle, options: [.usesLineFragmentOrigin, .usesFontLeading, .truncatesLastVisibleLine])
        }

        // 中身（コマンド・ファイル）：うっすら色のついた箱に、等幅で
        if !n.detail.isEmpty {
            NSColor.labelColor.withAlphaComponent(dark ? 0.07 : 0.05).setFill()
            NSBezierPath(roundedRect: l.box, xRadius: 8, yRadius: 8).fill()
            let r = textRect(l)
            if !n.detailLabel.isEmpty {
                let top = NSRect(x: r.minX, y: r.minY - 15, width: r.width, height: 13)
                Self.text(n.detailLabel.uppercased(), Self.smallFont, .tertiaryLabelColor, wrap: false)
                    .draw(with: top, options: [.usesLineFragmentOrigin])
                if unread {
                    let hint = Self.text("Scroll to read all ↓", Self.smallFont, .secondaryLabelColor, wrap: false)
                    hint.draw(at: NSPoint(x: top.maxX - hint.size().width, y: top.minY))
                }
            }
            if !l.long {
                Self.mono(n.detail, Self.monoFont)
                    .draw(with: r, options: [.usesLineFragmentOrigin, .usesFontLeading, .truncatesLastVisibleLine])
            }
        }

        for (i, (c, r)) in zip(n.choices, l.choices).enumerated() { drawButton(r, c, i, dark: dark) }

        // 乗せているあいだだけ、左上に閉じるボタン（macOS の通知と同じ）
        if hovering {
            let c = closeRect
            NSColor.windowBackgroundColor.setFill()
            NSBezierPath(ovalIn: c).fill()
            NSColor.labelColor.withAlphaComponent(hover == .close ? 0.4 : 0.2).setStroke()
            let ring = NSBezierPath(ovalIn: c.insetBy(dx: 0.5, dy: 0.5))
            ring.lineWidth = 1
            ring.stroke()
            let x = NSBezierPath()
            let k: CGFloat = 3
            x.move(to: NSPoint(x: c.midX - k, y: c.midY - k)); x.line(to: NSPoint(x: c.midX + k, y: c.midY + k))
            x.move(to: NSPoint(x: c.midX + k, y: c.midY - k)); x.line(to: NSPoint(x: c.midX - k, y: c.midY + k))
            x.lineWidth = 1.3
            x.lineCapStyle = .round
            NSColor.secondaryLabelColor.setStroke()
            x.stroke()
        }
    }

    /// 見出し：Terminail のアイコン・タブのアイコン・AI のバッジ・プロジェクトの名前
    private func drawHeader(_ h: NSRect, dark: Bool) {
        let n = notice
        var x = h.minX
        if let app = NSApp.applicationIconImage {
            app.draw(in: NSRect(x: x - 1, y: h.minY - 1, width: h.height + 2, height: h.height + 2),
                     from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            x += h.height + 7
        }
        if !n.tabIcon.isEmpty {
            let ic = NSAttributedString(string: n.tabIcon, attributes: [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: n.tabColor])
            let s = ic.size()
            ic.draw(at: NSPoint(x: x, y: h.midY - s.height / 2))
            x += ceil(s.width) + 6
        }
        if !n.badge.isEmpty {
            let b = NSAttributedString(string: n.badge, attributes: [.font: Self.smallFont, .foregroundColor: Self.ink(n.badgeColor, dark: dark)])
            let s = b.size()
            let r = NSRect(x: x, y: h.midY - 8, width: ceil(s.width) + 12, height: 16)
            n.badgeColor.withAlphaComponent(dark ? 0.22 : 0.16).setFill()
            NSBezierPath(roundedRect: r, xRadius: 8, yRadius: 8).fill()
            b.draw(at: NSPoint(x: r.minX + 6, y: r.midY - s.height / 2))
            x = r.maxX + 6
        }
        if !n.project.isEmpty {
            let p = Self.text(n.project, Self.projectFont, .secondaryLabelColor, wrap: false)
            let s = p.size()
            p.draw(with: NSRect(x: x, y: h.midY - s.height / 2, width: max(0, h.maxX - x), height: s.height),
                   options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        }
    }

    private func fill(_ c: Notice.Choice, _ i: Int, dark: Bool) -> (NSColor, NSColor, NSColor) {
        let hue: NSColor = c.tone == .approve ? .systemGreen : c.tone == .deny ? .systemRed : .labelColor
        let base: CGFloat = c.tone == .plain ? (dark ? 0.08 : 0.05) : (dark ? 0.20 : 0.14)
        let step: CGFloat = c.tone == .plain ? 0.06 : 0.08
        let a = pressed == .choice(i) ? base + step * 2 : hover == .choice(i) ? base + step : base
        let ring = hue.withAlphaComponent(c.tone == .plain ? (dark ? 0.12 : 0.10) : (dark ? 0.30 : 0.25))
        let ink = c.tone == .plain ? NSColor.labelColor : Self.ink(hue, dark: dark)
        return (hue.withAlphaComponent(a), ring, ink)
    }

    private func drawButton(_ r: NSRect, _ c: Notice.Choice, _ i: Int, dark: Bool) {
        // まだ押せないボタンは、うすく
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        if !enabled(i) { NSGraphicsContext.current?.cgContext.setAlpha(0.4) }
        let (bg, ring, ink) = fill(c, i, dark: dark)
        bg.setFill()
        NSBezierPath(roundedRect: r, xRadius: 8, yRadius: 8).fill()
        ring.setStroke()
        let edge = NSBezierPath(roundedRect: r.insetBy(dx: 0.5, dy: 0.5), xRadius: 7.5, yRadius: 7.5)
        edge.lineWidth = 1
        edge.stroke()
        let t = NSAttributedString(string: c.label, attributes: [.font: Self.buttonFont, .foregroundColor: ink])
        let ts = t.size()
        t.draw(at: NSPoint(x: r.midX - ts.width / 2, y: r.midY - ts.height / 2))
    }

    // MARK: マウス

    private func part(at p: NSPoint) -> Part {
        if hovering && closeRect.insetBy(dx: -3, dy: -3).contains(p) { return .close }
        if let i = layout.choices.firstIndex(where: { $0.contains(p) }) { return .choice(i) }
        return bounds.contains(p) ? .body : .none
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }
    override func mouseEntered(with event: NSEvent) {
        hovering = true
        needsDisplay = true
        hover = part(at: convert(event.locationInWindow, from: nil))
    }
    override func mouseMoved(with event: NSEvent) { hover = part(at: convert(event.locationInWindow, from: nil)) }
    override func mouseExited(with event: NSEvent) {
        hovering = false
        needsDisplay = true
        hover = .none
    }

    override func mouseDown(with event: NSEvent) { pressed = part(at: convert(event.locationInWindow, from: nil)) }
    override func mouseUp(with event: NSEvent) {
        let p = part(at: convert(event.locationInWindow, from: nil))
        let was = pressed
        pressed = .none
        guard p == was else { return }
        switch p {
        case .choice(let i): if enabled(i) { onChoice?(i) }
        case .close: onClose?()
        case .body: onClick?()
        case .none: break
        }
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// 長い中身の文字。見えているところだけを描く
private final class LongText: NSView {
    private let storage: NSTextStorage
    private let manager = NSLayoutManager()

    init(_ text: NSAttributedString, width: CGFloat, fullWidth: CGFloat) {
        storage = NSTextStorage(attributedString: text)
        let box = NSTextContainer(size: NSSize(width: width, height: .greatestFiniteMagnitude))
        box.lineFragmentPadding = 0
        manager.addTextContainer(box)
        storage.addLayoutManager(manager)
        manager.ensureLayout(for: box)
        super.init(frame: NSRect(x: 0, y: 0, width: fullWidth, height: ceil(manager.usedRect(for: box).height)))
    }
    required init?(coder: NSCoder) { fatalError("not supported") }

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        guard let box = manager.textContainers.first else { return }
        manager.drawGlyphs(forGlyphRange: manager.glyphRange(forBoundingRect: dirtyRect, in: box), at: .zero)
    }
}
