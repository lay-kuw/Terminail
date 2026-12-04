import AppKit
import CoreText
import QuartzCore

/// ターミナルの描画・キー入力（日本語IME対応）・選択・スクロールを担当するビュー
final class TerminalView: NSView, NSTextInputClient {
    let term: Terminal
    let pty = PTY()
    private var config: Config

    private var font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
    private var boldFont = NSFont.monospacedSystemFont(ofSize: 13, weight: .bold)
    private var italicFont = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
    private var boldItalicFont = NSFont.monospacedSystemFont(ofSize: 13, weight: .bold)
    private(set) var cellW: CGFloat = 8
    private(set) var cellH: CGFloat = 16
    private var baseline: CGFloat = 12
    private var padL: CGFloat = 16
    private var padR: CGFloat = 16
    private var padT: CGFloat = 16
    private var padB: CGFloat = 16
    private var topPad: CGFloat { padT + (chromeTop ? 28 + extraTop : 0) }   // 信号ボタンのぶん（＋タブバーのぶん）
    /// タブバーが使う上の余白（dots スタイルのタブ名の行など）
    var extraTop: CGFloat = 0 { didSet { if extraTop != oldValue { updateGrid(); needsDisplay = true } } }
    /// ウィンドウの上端にある画面か（上下に分割したときの下の画面は false：信号ボタンとタブバーのぶんの余白をとらない）
    var chromeTop = true { didSet { if chromeTop != oldValue { updateGrid(); needsDisplay = true } } }

    /// 信号ボタンとタブバーのぶん、上にとっている高さ（下の画面なら 0）
    var chromeHeight: CGFloat { chromeTop ? 28 + extraTop : 0 }
    /// タブバーが出ているか（出ていれば、記録中の赤い点をタブバーの下に置く）
    var tabBarShown = false { didSet { if tabBarShown != oldValue { needsDisplay = true } } }
    /// ウィンドウの上端にあって、信号ボタンの行があいている（AI モード：信号ボタンは左の一覧の上）
    var topRowFree = false { didSet { if topRowFree != oldValue { needsDisplay = true } } }

    /// 分割しているとき、いま操作している画面か。false なら少し暗く描いて、カーソルは枠だけにする
    var isActivePane = true {
        didSet {
            guard isActivePane != oldValue else { return }
            if isActivePane { armIdle() } else { stopBreath() }
            needsDisplay = true
        }
    }
    /// クリックなどで、キー入力がこの画面に移った
    var onFocus: (() -> Void)?

    /// この画面の目印。hooks からの知らせが、どの画面のものかを見分けるのに使う（シェルに TERMINAIL_PANE で渡す）
    let paneID = UUID().uuidString

    /// いま画面に出ている、下から n 行の文字（AI の様子を推測するのに使う）
    func screenLines(_ n: Int) -> [String] {
        let sb = term.scrollback.count
        let first = max(0, term.rows - n)
        return (first..<term.rows).compactMap { r in term.line(sb + r).map { Terminal.plain($0) } }
    }
    private var balance = false     // 余ったすき間を上下左右に均等に振り分ける（padding-balance）
    private var balX: CGFloat = 0
    private var balY: CGFloat = 0
    private var gx: CGFloat { padL + balX }     // 文字の格子の左上
    /// 画面の1ピクセル（Retina なら 0.5pt）
    private var devicePx: CGFloat { 1 / max(1, window?.backingScaleFactor ?? 2) }
    /// col 列目の左端の x。マスの幅は小数になるので、画面のピクセルにそろえる（塗りの境目がにじんで細いすき間に見えないように）
    private func colX(_ col: Int) -> CGFloat {
        let s = 1 / devicePx
        return ((gx + CGFloat(col) * cellW) * s).rounded() / s
    }
    /// c0 列目から c1 列目の手前までを、ピクセルにそろえた四角で
    private func colsRect(_ c0: Int, _ c1: Int, y: CGFloat) -> CGRect {
        let x0 = colX(c0)
        return CGRect(x: x0, y: y, width: colX(c1) - x0, height: cellH)
    }
    private var gy: CGFloat { topPad + balY }
    private var cellOpacity: CGFloat = 1        // 背景色つきのマスにも透明度をかける

    private var palette: [CGColor] = []
    private var fg = CGColor(gray: 0.93, alpha: 1)
    private var bgSolid = CGColor(gray: 0.1, alpha: 1)
    private var cursorColor = CGColor(gray: 0.8, alpha: 1)
    private var selColor = CGColor(gray: 0.5, alpha: 0.35)
    private var optionAsMeta = false
    private var boldIsBright = false
    private var thicken = false

    // カーソルの形（cursor-style）：block（マス全体）/ bar（左端の縦棒）/ underline（下線）
    private enum CursorStyle { case block, bar, underline }
    private var configCursorStyle = CursorStyle.block
    /// いま描く形：アプリが DECSCUSR で頼んでいればそれ、なければ設定ファイルの形
    private var cursorStyle: CursorStyle {
        switch term.cursorShape {
        case 1, 2: return .block
        case 3, 4: return .underline
        case 5, 6: return .bar
        default: return configCursorStyle
        }
    }

    /// マスの四角を、実際に塗るカーソルの形にする
    private func cursorShape(_ r: CGRect) -> CGRect {
        switch cursorStyle {
        case .block:
            return r
        case .bar:
            return CGRect(x: r.minX, y: r.minY, width: max(2, (cellW * 0.15).rounded()), height: r.height)
        case .underline:
            let h = max(2, (cellH * 0.12).rounded())
            return CGRect(x: r.minX, y: r.maxY - h, width: r.width, height: h)
        }
    }

    // カーソルのシュン（移動するとき、残像を引きながらすべるように動く）
    private var glide = true
    private var glideFrom: CGRect = .zero
    private var glideTo: CGRect = .zero
    private var glideStart: CFTimeInterval = 0
    private var glideTicker: Ticker?
    private var lastCursor = (col: -1, row: -1)
    private static let glideHead = 0.09      // 先頭が着くまで
    private static let glideTail = 0.15      // しっぽが追いつくまで

    /// いま何行さかのぼっているか（0 = 一番下）
    private(set) var viewOffset = 0 {
        didSet {
            guard viewOffset != oldValue else { return }
            if !settingSmooth { syncSmooth(from: oldValue) }
            if viewOffset == 0 { armIdle() } else { stopBreath() }    // さかのぼっているあいだ、カーソルは見えない
            onViewOffsetChanged?()
        }
    }
    var onViewOffsetChanged: (() -> Void)?
    var onUserScroll: (() -> Void)?      // ホイールや検索で、自分でスクロールした
    /// いまの位置（0 = いちばん古い行、1 = 一番下）
    var scrollFraction: CGFloat {
        let sb = CGFloat(term.scrollback.count)
        return sb == 0 ? 1 : (sb - offF) / sb
    }

    // MARK: - スムーズスクロール
    //
    // さかのぼっている量を小数で持ち（offF）、行の途中のぶんは shiftUp（px）だけ全体を上にずらして描く。
    // トラックパッドは指の動きにそのままついてくる。マウスのホイールは目標まで、なめらかに追いかける。

    private var smoothScroll = true
    private var offF: CGFloat = 0           // さかのぼっている行数（小数あり）
    private var offTarget: CGFloat = 0      // ホイールで目指している位置
    private(set) var shiftUp: CGFloat = 0   // 行の途中まで動いているぶん（px）
    private var smoothTimer: Timer?
    private var settingSmooth = false

    /// ほかの所（キー入力・検索・つまみ）で viewOffset が変わったら、小数の位置も合わせる
    private func syncSmooth(from old: Int) {
        if viewOffset == 0 {
            offF = 0
            offTarget = 0
            shiftUp = 0
            stopSmooth()
            return
        }
        offF = max(0, CGFloat(viewOffset) - shiftUp / max(1, cellH))
        offTarget = max(0, offTarget + CGFloat(viewOffset - old))
    }

    private func setSmooth(_ v: CGFloat) {
        let sb = CGFloat(term.scrollback.count)
        offF = max(0, min(sb, v))
        var n = Int(ceil(offF - 0.001))
        var s = (CGFloat(n) - offF) * cellH
        if s < 0.5 { s = 0 }
        if s > cellH - 0.5 { s = 0; n -= 1 }   // ほぼ1行ぶん：ひとつ下の行にそろえる
        shiftUp = s
        settingSmooth = true
        viewOffset = max(0, n)
        settingSmooth = false
        needsDisplay = true
        followDragSelection()
    }

    // 目標に近づく速さ（秒）。小さいほどキビキビ、大きいほどゆったり。
    // 経過時間で計算するので、60Hz の画面でも 120Hz の画面でも同じ速さ・同じなめらかさになる
    private static let tauTrackpad: CGFloat = 0.035   // トラックパッド：指の動きをならしてついてくる
    private static let tauWheel: CGFloat = 0.085      // マウスのホイール
    private static let tauDrag: CGFloat = 0.03        // 右端の光の粒をつまんで動かす
    private static let tauJump: CGFloat = 0.11        // レールのクリック・一番下へ戻る：すーっと移動
    private var tau: CGFloat = 0.085
    private var lastTick: CFTimeInterval = 0
    private var displayLinkRef: AnyObject?

    /// 目標の位置まで、なめらかに移動する
    private func glide(to target: CGFloat, tau t: CGFloat) {
        let to = max(0, min(CGFloat(term.scrollback.count), target))
        // もう端にいて動かない（いちばん下でさらに下へ、など）なら、なにも動かさない
        if to == offTarget && to == offF && smoothTimer == nil && displayLinkRef == nil { return }
        offTarget = to
        tau = t
        startSmooth()
        onUserScroll?()
    }

    /// 画面の書き換え（垂直同期）に合わせて動かす。macOS 14 より前はタイマーで、画面の最大フレームレートで動かす
    private func startSmooth() {
        guard smoothTimer == nil && displayLinkRef == nil else { return }
        lastTick = CACurrentMediaTime()
        if #available(macOS 14.0, *) {
            let dl = displayLink(target: self, selector: #selector(displayTick))
            dl.add(to: .main, forMode: .common)
            displayLinkRef = dl
        } else {
            let fps = Double(window?.screen?.maximumFramesPerSecond ?? 60)
            let t = Timer(timeInterval: 1.0 / max(60, fps), repeats: true) { [weak self] _ in self?.smoothTick() }
            RunLoop.main.add(t, forMode: .common)
            smoothTimer = t
        }
    }

    @objc private func displayTick() { smoothTick() }

    private func smoothTick() {
        let now = CACurrentMediaTime()
        let dt = min(0.05, max(0.001, now - lastTick))
        lastTick = now
        let d = offTarget - offF
        if abs(d) < 0.005 {
            setSmooth(offTarget)
            stopSmooth()
        } else {
            // 指数でなめらかに近づく（残りの距離のうち、経過時間に応じた割合だけ進む）
            let k = CGFloat(1 - Foundation.exp(-dt / Double(tau)))
            setSmooth(offF + d * k)
        }
        onUserScroll?()
    }

    private func stopSmooth() {
        smoothTimer?.invalidate()
        smoothTimer = nil
        if #available(macOS 14.0, *) { (displayLinkRef as? CADisplayLink)?.invalidate() }
        displayLinkRef = nil
    }

    /// 0 = いちばん古い行、1 = 一番下 の位置へ（右端の光の粒をマウスで動かしたとき）
    /// animated = true（レールをクリックして飛ぶ）ならすーっと移動、false（つまんで動かしている）なら手にほぼくっついてくる
    func scroll(toFraction f: CGFloat, animated: Bool = false) {
        guard !term.isAlt else { return }
        let sb = term.scrollback.count
        if smoothScroll {
            glide(to: CGFloat(sb) * (1 - max(0, min(1, f))), tau: animated ? Self.tauJump : Self.tauDrag)
            return
        }
        let top = Int((f * CGFloat(sb)).rounded())
        viewOffset = max(0, min(sb, sb - top))
        onUserScroll?()
        needsDisplay = true
    }

    /// ⌘K：画面と履歴を消す（うっかり表示した秘密の値を消したいときなど）。
    /// シェルに Ctrl+L を送って、プロンプトだけ描き直してもらう
    func clearScrollback() {
        guard !term.isAlt else { return }   // vim などの中では何もしない
        noteActivity()
        clearSearch()
        term.clearScreenAndHistory()        // 画面もアプリ側で確実に消す
        viewOffset = 0
        selA = nil
        selB = nil
        // シェルが前にいるときだけ Ctrl+L でプロンプトを描き直してもらう
        // （sleep などの実行中に送ると「^L」と表示されてしまうため）
        if pty.foregroundCommand == nil { pty.write("\u{0C}") }
        needsDisplay = true
    }

    func scrollToBottom() {
        guard viewOffset != 0 || offF > 0 else { return }
        if smoothScroll { glide(to: 0, tau: Self.tauJump); return }
        viewOffset = 0
        needsDisplay = true
    }
    private var marked = NSAttributedString()
    private var markedSel = NSRange(location: 0, length: 0)    // 変換中の文字のうち、いま選んでいる文節
    private var selA: (Int, Int)?
    private var selB: (Int, Int)?
    /// Option を押しながらドラッグした矩形選択（行をまたいでも、同じ列の範囲だけを選ぶ）
    private var selRect = false
    private var scrollAccum: CGFloat = 0

    private static let defBgAsFg: UInt32 = 0xF000_0001
    private static let defFgAsBg: UInt32 = 0xF000_0002

    var onBell: (() -> Void)?
    var onEnter: ((NSRect) -> Void)?
    var onType: ((NSRect) -> Void)?
    var onShellExit: (() -> Void)?
    var onDelete: ((NSRect) -> Void)?

    /// ⌘+ / ⌘- で変えた文字サイズの差（その場だけ。設定には保存しない）
    var fontDelta: CGFloat = 0 { didSet { if fontDelta != oldValue { apply(config) } } }

    // 検索のハイライト
    private var matches: [(row: Int, col: Int, len: Int)] = []
    private var matchByRow: [Int: [Int]] = [:]   // 行 → matches の番号
    private(set) var currentMatch = -1

    // ログ保存
    private var logHandle: FileHandle?
    private var logURL: URL?
    /// ログの書き込みに失敗して、記録を止めた（ディスクがいっぱいなど）
    var onLogError: ((URL, Error) -> Void)?
    private var logBuffer = Data()
    private var logFlushScheduled = false
    var isLogging: Bool { logHandle != nil }

    /// タブの色（tab-colors が cursor / edge のとき）。nil ならテーマのカーソル色
    var tabColor: NSColor? {
        didSet {
            guard tabColor != oldValue else { return }
            cursorColor = tabColor?.cgColor ?? themeCursor
            restartBreath()
            needsDisplay = true
        }
    }
    private var themeCursor = CGColor(gray: 0.8, alpha: 1)

    // 放置するとカーソルがふわーっと呼吸する
    private var idleEffect = true
    private var idleAfter: Double = 60
    private var lastActivity = CACurrentMediaTime()
    private var idleCheck: Timer?
    private var breathTimer: Timer?
    private var breathStart: CFTimeInterval = 0
    private var breathView: BreathView?        // GPU で呼吸させているカーソル（このビューの下に敷く）
    private var breathing: Bool { breathTimer != nil || breathView != nil }

    /// キー入力・出力・クリックがあったら呼ぶ
    private func noteActivity() {
        lastActivity = CACurrentMediaTime()
        if breathing { stopBreath() }
        armIdle()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        setupIdle()
        if window == nil {
            // 裏のタブになった：くらべる用の行と、組んだ文字を手放す
            stopSmooth()
            shown = []
            textCache = [:]
        } else {
            needsDisplay = true      // 裏にいるあいだの出力は、ここでまとめて描く
        }
    }

    /// ウィンドウが前に来た・後ろに回った
    func keyChanged(_ key: Bool) {
        needsDisplay = true
        if key { armIdle() } else { stopBreath() }
    }

    private func setupIdle() {
        idleCheck?.invalidate()
        idleCheck = nil
        stopBreath()
        lastActivity = CACurrentMediaTime()
        armIdle()
    }

    /// 放置されたかを、そのころに一度だけ確かめる（呼吸が始まりうるときだけ。くり返しのタイマーは動かさない）
    private func armIdle() {
        guard idleCheck == nil, !breathing, idleEffect, isActivePane, let w = window, w.isKeyWindow else { return }
        let left = idleAfter - (CACurrentMediaTime() - lastActivity)
        let t = Timer(timeInterval: max(0.2, left), repeats: false) { [weak self] _ in
            self?.idleCheck = nil
            self?.checkIdle()
        }
        t.tolerance = 0.1
        RunLoop.main.add(t, forMode: .common)
        idleCheck = t
    }

    private func checkIdle() {
        guard idleEffect, !breathing, isActivePane, let w = window, w.isVisible, w.isKeyWindow else { return }
        guard CACurrentMediaTime() - lastActivity >= idleAfter else { armIdle(); return }
        guard term.cursorVisible, viewOffset == 0, marked.length == 0 else { return }    // カーソルが見えていない
        breathStart = CACurrentMediaTime()
        if let sv = superview, plainAroundCursor {
            let wide = term.line(term.scrollback.count + term.cy).map { term.cx < $0.count && $0[term.cx].attr & A.wide != 0 } ?? false
            let v = BreathView(frame: frame, cursor: cursorShape(cellRect(term.cx, term.cy, w: wide ? 2 : 1)), color: cursorColor)
            sv.addSubview(v, positioned: .below, relativeTo: self)
            breathView = v
            setNeedsDisplay(cellRect(term.cx, term.cy, w: 2).insetBy(dx: -18, dy: -18))
            return
        }
        let t = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in self?.breathTick() }
        RunLoop.main.add(t, forMode: .common)
        breathTimer = t
    }

    /// カーソルのまわりに、背景の色・選択・検索の印がないか。あれば下に敷いた光が隠れるので、これまでどおりビューの中で描く
    private var plainAroundCursor: Bool {
        guard selA == nil, matches.isEmpty else { return false }
        for r in max(0, term.cy - 2)...min(term.rows - 1, term.cy + 2) {
            guard let l = term.line(term.scrollback.count + r) else { continue }
            for c in max(0, term.cx - 3)...(term.cx + 4) where c < l.count && eff(l[c]).bg != 0 { return false }
        }
        return true
    }

    /// 色や検索の印が変わった：呼吸していたら、新しい見た目でやり直す
    private func restartBreath() {
        guard breathing else { return }
        stopBreath()
        armIdle()
    }

    private func breathTick() {
        guard isActivePane, let w = window, w.isKeyWindow else { stopBreath(); return }
        setNeedsDisplay(cellRect(term.cx, term.cy, w: 2).insetBy(dx: -18, dy: -18))
    }

    private func stopBreath() {
        guard breathing else { return }
        breathTimer?.invalidate()
        breathTimer = nil
        breathView?.removeFromSuperview()
        breathView = nil
        setNeedsDisplay(cellRect(term.cx, term.cy, w: 2).insetBy(dx: -18, dy: -18))
    }

    /// 呼吸の明るさ 0.3〜1（最初は 1 から始めて、なめらかに暗くなっていく）
    private var breathLevel: CGFloat {
        let t = CACurrentMediaTime() - breathStart
        return CGFloat(0.3 + 0.7 * (0.5 + 0.5 * cos(t * 1.7)))
    }

    init(frame: NSRect, config: Config) {
        self.config = config
        self.term = Terminal(cols: 80, rows: 24, scrollback: config.int("shell.scrollback", 0, 200_000))
        super.init(frame: frame)
        term.onBell = { [weak self] in self?.onBell?() }
        term.onResponse = { [weak self] s in self?.pty.write(s) }
        term.onClipboard = { text in
            NSPasteboard.general.clearContents()
            if !text.isEmpty { NSPasteboard.general.setString(text, forType: .string) }
        }
        term.onInputModes = { [weak self] in
            guard let self else { return }
            self.inputOwner = self.pty.foregroundGroup
        }
        let ver = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
        term.version = "Terminail \(ver)"
        term.colorFor = { [weak self] code in
            guard let self else { return nil }
            let c = code == 10 ? self.fg : code == 11 ? self.bgSolid : self.cursorColor
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let comp = c.converted(to: space, intent: .defaultIntent, options: nil)?.components,
                  comp.count >= 3 else { return nil }
            func u8(_ v: CGFloat) -> UInt8 { UInt8(max(0, min(255, (v * 255).rounded()))) }
            return (u8(comp[0]), u8(comp[1]), u8(comp[2]))
        }
        term.onScrollIntoHistory = { [weak self] in
            guard let self, self.viewOffset > 0 else { return }
            self.viewOffset = min(self.viewOffset + 1, self.term.scrollback.count)
        }
        term.onHistoryTrimmed = { [weak self] n in self?.shiftMatches(by: n) }
        term.onHistoryChanged = { [weak self] in
            guard let self else { return }
            self.refreshSearch()
            if self.term.isAlt { self.viewOffset = 0 }
            self.viewOffset = min(self.viewOffset, self.term.scrollback.count)
            if self.selA != nil { self.needsDisplay = true }
            self.selA = nil
            self.selB = nil
        }
        pty.onData = { [weak self] data in
            self?.noteActivity()
            self?.term.feed(data)
            self?.outputArrived()
            self?.scheduleSearchRefresh()
        }
        pty.onExit = { [weak self] in self?.stopLog(); self?.onShellExit?() }
        apply(config)
    }

    required init?(coder: NSCoder) { fatalError("not supported") }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }
    override var acceptsFirstResponder: Bool { true }
    override func becomeFirstResponder() -> Bool {
        needsDisplay = true
        onFocus?()
        return true
    }
    override func resignFirstResponder() -> Bool { needsDisplay = true; return true }

    // MARK: - 設定

    /// フォントを名前で探す。PostScript 名（SymbolsNFM）、「Hiragino Sans W4」のような書き方、ファミリー名のどれでもいい
    static func findFont(_ name: String, size: CGFloat) -> NSFont? {
        func lookup() -> NSFont? {
            NSFont(name: name, size: size)
                ?? NSFont(name: name.replacingOccurrences(of: " W", with: "-W").replacingOccurrences(of: " ", with: ""), size: size)
                ?? NSFontManager.shared.font(withFamily: name, traits: [], weight: 5, size: size)
        }
        if let f = lookup() { return f }
        // ~/Library/Fonts に置いただけで、macOS にまだ登録されていないフォントもある（Nerd Font を入れた直後など）。
        // そのときはフォントのファイルを探して、このアプリの中だけで使えるようにする
        // 見つからなかった名前は覚えておく（タブを開くたびに、全部のフォントのファイルを調べないように）
        guard !missingFonts.contains(name) else { return nil }
        guard registerFontFile(named: name) else { missingFonts.insert(name); return nil }
        return lookup()
    }

    private static var missingFonts = Set<String>()
    /// 設定を読み直したら、見つからなかったフォントももう一度探す
    static func forgetMissingFonts() { missingFonts = [] }

    private static var registeredFonts = Set<String>()

    private static func registerFontFile(named name: String) -> Bool {
        let key = name.lowercased()
        let squash = { (s: String) in s.lowercased().replacingOccurrences(of: " ", with: "").replacingOccurrences(of: "-", with: "") }
        let dirs = [(NSHomeDirectory() as NSString).appendingPathComponent("Library/Fonts"), "/Library/Fonts"]
        let fm = FileManager.default
        for dir in dirs {
            guard let files = try? fm.contentsOfDirectory(atPath: dir) else { continue }
            for file in files.sorted() {
                let ext = (file as NSString).pathExtension.lowercased()
                guard ["ttf", "otf", "ttc", "otc"].contains(ext) else { continue }
                let url = URL(fileURLWithPath: (dir as NSString).appendingPathComponent(file))
                guard let ds = CTFontManagerCreateFontDescriptorsFromURL(url as CFURL) as? [CTFontDescriptor] else { continue }
                let hit = ds.contains { d in
                    [kCTFontFamilyNameAttribute, kCTFontNameAttribute, kCTFontDisplayNameAttribute].contains { attr in
                        guard let v = CTFontDescriptorCopyAttribute(d, attr) as? String else { return false }
                        return v.lowercased() == key || squash(v) == squash(name)
                    }
                }
                guard hit, !registeredFonts.contains(url.path) else { continue }
                registeredFonts.insert(url.path)
                CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
                return true
            }
        }
        return false
    }

    func apply(_ c: Config) {
        config = c
        textCache = [:]
        defer { restartBreath() }
        let size = max(6, min(72, CGFloat(c.double("font.size")) + fontDelta))
        let fam = c.string("font.family")
        font = Self.findFont(fam, size: size) ?? NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
        let fm = NSFontManager.shared
        // 日本語などメインのフォントにない文字は fallback のフォントで描く（2つ目の font-family）
        var names = c.strings("font.fallback")
        let one = c.string("font.fallback")
        if !one.isEmpty { names.append(one) }
        let fallbacks: [NSFontDescriptor] = names.compactMap { Self.findFont($0, size: size)?.fontDescriptor }
        func withFallback(_ f: NSFont) -> NSFont {
            guard !fallbacks.isEmpty else { return f }
            return NSFont(descriptor: f.fontDescriptor.addingAttributes([.cascadeList: fallbacks]), size: f.pointSize) ?? f
        }
        let regular = font
        font = withFallback(regular)
        boldFont = withFallback(fm.convert(regular, toHaveTrait: .boldFontMask))
        italicFont = withFallback(fm.convert(regular, toHaveTrait: .italicFontMask))
        boldItalicFont = withFallback(fm.convert(fm.convert(regular, toHaveTrait: .boldFontMask), toHaveTrait: .italicFontMask))

        // ASCII をまとめて描いてもマス目とずれないよう、フォントの実際の文字幅をそのまま使う
        cellW = ("M" as NSString).size(withAttributes: [.font: font]).width
        let natural = font.ascender - font.descender + font.leading
        cellH = ceil(natural * CGFloat(max(0.7, min(3, c.double("font.line_height")))))
        baseline = floor((cellH - (font.ascender - font.descender)) / 2 + font.ascender)
        // padding が全体、padding_x / padding_y / padding_top などがあればそちらを優先
        func pad(_ keys: [String]) -> CGFloat {
            // 余白は 0〜200px に収める（とんでもない数が書かれていても落ちないように）
            for k in keys { let v = c.double(k); if v >= 0 { return CGFloat(min(200, v)) } }
            return CGFloat(max(0, min(200, c.double("window.padding"))))
        }
        padL = pad(["window.padding_left", "window.padding_x"])
        padR = pad(["window.padding_right", "window.padding_x"])
        padT = pad(["window.padding_top", "window.padding_y"])
        padB = pad(["window.padding_bottom", "window.padding_y"])

        let colors = Colors(c)
        fg = colors.foreground.cgColor
        bgSolid = colors.background.cgColor
        themeCursor = colors.cursor.cgColor
        cursorColor = tabColor?.cgColor ?? themeCursor
        let wasIdle = idleEffect
        idleEffect = c.string("fx.idle") == "breathe"
        idleAfter = max(1, c.double("fx.idle_after"))
        if wasIdle != idleEffect { setupIdle() }
        selColor = colors.selection.cgColor
        optionAsMeta = c.bool("shell.option_as_meta")
        boldIsBright = c.bool("colors.bold_is_bright")
        balance = c.bool("window.padding_balance")
        smoothScroll = c.bool("fx.smooth_scroll")
        if !smoothScroll && shiftUp > 0 { shiftUp = 0; needsDisplay = true }
        cellOpacity = c.bool("window.opacity_cells") ? CGFloat(max(0, min(1, c.double("window.opacity")))) : 1
        thicken = c.bool("font.thicken")
        glide = c.bool("fx.cursor_glide")
        switch c.string("cursor.style").lowercased() {
        case "bar": configCursorStyle = .bar
        case "underline": configCursorStyle = .underline
        default: configCursorStyle = .block
        }
        term.maxScrollback = c.int("shell.scrollback", 0, 200_000)
        buildPalette(colors.palette)
        updateGrid()
        needsDisplay = true
    }


    private func buildPalette(_ base16: [NSColor]) {
        var p: [CGColor] = base16.map { $0.cgColor }
        let lv: [CGFloat] = [0, 95, 135, 175, 215, 255]
        for r in 0..<6 { for g in 0..<6 { for b in 0..<6 {
            p.append(CGColor(srgbRed: lv[r] / 255, green: lv[g] / 255, blue: lv[b] / 255, alpha: 1))
        } } }
        for i in 0..<24 {
            let v = CGFloat(8 + i * 10) / 255
            p.append(CGColor(srgbRed: v, green: v, blue: v, alpha: 1))
        }
        palette = p
    }

    // MARK: - シェル

    func startShell() {
        var shell = config.string("shell.program")
        if shell.isEmpty { shell = ProcessInfo.processInfo.environment["SHELL"] ?? "" }
        if shell.isEmpty, let pw = getpwuid(getuid()), let s = pw.pointee.pw_shell { shell = String(cString: s) }
        if shell.isEmpty { shell = "/bin/zsh" }
        // バージョンは Info.plist に書いたものをそのまま使う（2か所に書かない）
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
        var env = ["TERM": "xterm-256color", "COLORTERM": "truecolor",
                   "TERM_PROGRAM": "Terminail", "TERM_PROGRAM_VERSION": version,
                   "TERMINAIL_PANE": paneID]
        if ProcessInfo.processInfo.environment["LANG"] == nil {
            env["LANG"] = (Locale.preferredLanguages.first ?? "").hasPrefix("ja") ? "ja_JP.UTF-8" : "en_US.UTF-8"
        }
        if !pty.start(shell: shell, cols: term.cols, rows: term.rows, env: env) {
            term.feed("\u{1b}[31mTerminail: could not start the shell (\(shell))\u{1b}[0m\r\n")
            needsDisplay = true
        }
    }

    // MARK: - レイアウト

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        restartBreath()
        updateGrid()
    }

    private func updateGrid() {
        guard cellW > 0, cellH > 0 else { return }
        let c = max(10, Int((bounds.width - padL - padR) / cellW))
        let r = max(3, Int((bounds.height - topPad - padB) / cellH))
        // ドラッグで大きさを変えている最中は、文字の格子を左上に固定する。
        // 余白を均等に振り分けると、1px 動かすたびに文字全体が少しずつずれて震えて見えるため（手を離したら振り分ける）
        let (bx, by): (CGFloat, CGFloat) = balance && !inLiveResize
            ? (max(0, floor((bounds.width - padL - padR - CGFloat(c) * cellW) / 2)),
               max(0, floor((bounds.height - topPad - padB - CGFloat(r) * cellH) / 2)))
            : (0, 0)
        if bx != balX || by != balY {
            balX = bx
            balY = by
            needsDisplay = true
        }
        guard c != term.cols || r != term.rows else { return }
        if inLiveResize {
            // ドラッグ中は、折り返し直しとシェルへの通知を 0.08 秒に1回までにまとめる（プロンプトの描き直しが連続しないように）
            guard resizeWork == nil else { return }
            let w = DispatchWorkItem { [weak self] in
                self?.resizeWork = nil
                self?.updateGrid()
            }
            resizeWork = w
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08, execute: w)
            return
        }
        restartBreath()
        term.resize(cols: c, rows: r)
        pty.resize(cols: c, rows: r)
        needsDisplay = true
    }

    private var resizeWork: DispatchWorkItem?

    override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        resizeWork?.cancel()
        resizeWork = nil
        updateGrid()          // 最後の大きさで折り返し直して、余白も振り分ける
        needsDisplay = true
    }

    /// cols × rows のマスがちょうど入るビューの大きさ
    func sizeFor(cols: Int, rows: Int) -> NSSize {
        NSSize(width: ceil(padL + padR + CGFloat(cols) * cellW), height: ceil(topPad + padB + CGFloat(rows) * cellH))
    }

    private func cellRect(_ col: Int, _ row: Int, w: Int = 1) -> NSRect {
        NSRect(x: gx + CGFloat(col) * cellW, y: gy + CGFloat(row) * cellH,
               width: cellW * CGFloat(w), height: cellH)
    }

    /// カーソルのマスの画面座標（演出やIME候補窓の位置に使う）
    func cursorScreenRect() -> NSRect {
        guard let win = window else { return .zero }
        return win.convertToScreen(convert(cellRect(term.cx, term.cy), to: nil))
    }

    // MARK: - 描画

    private func color(_ code: UInt32, bold: Bool) -> CGColor {
        if code == 0 || code == Self.defFgAsBg { return fg }
        if code == Self.defBgAsFg { return bgSolid }
        switch code >> 24 {
        case 1:
            var i = Int(code & 0xFF)
            if bold && boldIsBright && i < 8 { i += 8 }
            return i < palette.count ? palette[i] : fg
        case 2:
            return CGColor(srgbRed: CGFloat((code >> 16) & 0xFF) / 255,
                           green: CGFloat((code >> 8) & 0xFF) / 255,
                           blue: CGFloat(code & 0xFF) / 255, alpha: 1)
        default:
            return fg
        }
    }

    private func eff(_ c: Cell) -> (fg: UInt32, bg: UInt32) {
        if c.attr & A.inverse != 0 {
            return (c.bg == 0 ? Self.defBgAsFg : c.bg, c.fg == 0 ? Self.defFgAsBg : c.fg)
        }
        return (c.fg, c.bg)
    }

    // MARK: - 変わった行だけ描き直す

    /// 前回くらべた時点の、画面に出ている各行とカーソル
    private var shown: [[Cell]] = []
    private var shownCursor: (Int, Int, Bool, Int) = (-1, -1, false, 0)
    private var shownTop = 0
    private var lastCompare: CFTimeInterval = 0
    private var compareScheduled = false
    private static let compareGap = 0.008

    /// 出力が来た。最初の分はすぐに、続けて来る分は1コマぶんほどまとめて、変わった行を調べる。裏のタブでは調べない
    private func outputArrived() {
        guard window != nil, !compareScheduled else { return }
        let wait = Self.compareGap - (CACurrentMediaTime() - lastCompare)
        if wait <= 0 { compareNow(); return }
        compareScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
            self?.compareScheduled = false
            self?.compareNow()
        }
    }

    private func compareNow() {
        guard window != nil else { return }
        invalidateChanged()
        lastCompare = CACurrentMediaTime()
    }

    /// 出力が来たら、前回と中身が変わった行（とカーソルのあった行）だけ描き直しを頼む。
    /// 1行だけ変わったときに画面全体を描き直さずにすむ
    private func invalidateChanged() {
        let rows = term.rows
        if shown.count != rows {
            shown = Array(repeating: [], count: rows)
            needsDisplay = true
        }
        let top = term.scrollback.count - viewOffset
        // 選択や検索の印は行といっしょに動くので、流れたら全体を描き直す（中身が同じ行に、印が残らないように）
        if top + trimmedTotal != shownTop {
            shownTop = top + trimmedTotal
            if selA != nil || !matches.isEmpty { needsDisplay = true }
        }
        for r in 0..<rows {
            let l = term.line(top + r) ?? []
            if l != shown[r] {
                shown[r] = l
                invalidateRow(r)
            }
        }
        let cur = (term.cx, term.cy, viewOffset == 0 && term.cursorVisible, term.cursorShape)
        if cur != shownCursor {
            if shownCursor.1 >= 0 && shownCursor.1 < rows { invalidateRow(shownCursor.1) }
            if cur.1 < rows { invalidateRow(cur.1) }
            shownCursor = cur
        }
    }

    private func invalidateRow(_ r: Int) {
        if shiftUp > 0 { needsDisplay = true; return }   // 行の途中までずれているときは全体を描き直す
        // 文字がマスから少しはみ出ることがあるので、上下に少し余裕をもたせる
        setNeedsDisplay(NSRect(x: 0, y: gy + CGFloat(r) * cellH - 2, width: bounds.width, height: cellH + 4))
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.clear(dirtyRect)   // 描き直す範囲だけ、前の文字を消してから描く
        ctx.setShouldSmoothFonts(thicken)   // オフにすると細めの文字になる
        let topAbs = term.scrollback.count - viewOffset
        let sel = orderedSel()
        let focused = (window?.isKeyWindow ?? false) && isActivePane
        let showCursor = viewOffset == 0 && term.cursorVisible && marked.length == 0
        let gliding = showCursor && updateGlide(animate: focused)
        if gliding { drawGlide(ctx) }
        // スムーズスクロールで行の途中にいるときは、全体を shiftUp だけ上にずらし、下に1行多く描く（はみ出しは切る）
        let shift = shiftUp
        if shift > 0 {
            ctx.saveGState()
            ctx.clip(to: CGRect(x: 0, y: gy, width: bounds.width, height: CGFloat(term.rows) * cellH))
        }
        for r in 0..<(term.rows + (shift > 0 ? 1 : 0)) {
            let a = topAbs + r
            guard let line = term.line(a) else { continue }
            let y = gy + CGFloat(r) * cellH - shift
            if y > dirtyRect.maxY || y + cellH < dirtyRect.minY { continue }
            let cur: Int? = (showCursor && !gliding && r == term.cy) ? term.cx : nil
            drawRow(ctx, line, y: y, absRow: a, sel: sel, cursorCol: cur, focused: focused)
        }
        if shift > 0 { ctx.restoreGState() }
        if marked.length > 0 { drawMarked(ctx) }
        if isLogging {   // 記録中は右上に小さな赤い点
            let red = palette.count > 1 ? palette[1] : CGColor(srgbRed: 0.97, green: 0.46, blue: 0.56, alpha: 1)
            ctx.setFillColor(red)
            // 上の余白があいていれば信号ボタンの行に。タブバーがあるときや下の画面では、そのすぐ下に
            let y: CGFloat = (chromeTop && !tabBarShown) || topRowFree ? 11 : chromeHeight + 4
            ctx.fillEllipse(in: CGRect(x: bounds.maxX - 18, y: y, width: 7, height: 7))
        }
        if !isActivePane {   // 分割中に操作していない画面は、背景の色を薄く重ねて少し暗く
            // 塗るのは自分の bounds の中だけ。macOS 14 以降、dirtyRect はビューの外まで広がることがあり、
            // dirtyRect をそのまま塗ると、となりの画面まで暗くしてしまう
            ctx.setFillColor(bgSolid.copy(alpha: 0.45) ?? bgSolid)
            ctx.fill(dirtyRect.intersection(bounds))
        }
    }

    // MARK: - 検索

    /// 過去ログも含めて探す（大文字小文字は区別しない）。見つかった数を返す。いちばん新しいものから
    @discardableResult
    func search(_ query: String) -> Int {
        searchQuery = query
        findMatches(query)
        if matchCount > 0 { showMatch(matches.count - 1) }
        needsDisplay = true
        onMatchesChanged?()
        return matches.count
    }

    private var searchQuery = ""
    private var trimHandled = false
    private var trimmedTotal = 0      // これまでに履歴からあふれて消えた行の合計
    private var firstValid = 0        // matches のうち、まだ残っている最初の番号
    var onMatchesChanged: (() -> Void)?

    /// 履歴の古い行が消えた。
    /// 検索結果は「これまでに消えた行数も足した通し番号」で覚えているので、ずらす計算はいらない。
    /// 消えた行の結果がどこまでかを二分探索で調べるだけ（大量に流れても軽い）
    private func shiftMatches(by n: Int) {
        trimmedTotal += n
        trimHandled = true
        guard !matches.isEmpty else { return }
        var lo = firstValid, hi = matches.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if matches[mid].row < trimmedTotal { lo = mid + 1 } else { hi = mid }
        }
        guard lo != firstValid else { return }
        firstValid = lo
        if currentMatch < firstValid { currentMatch = firstValid < matches.count ? firstValid : -1 }
        onMatchesChanged?()
    }

    /// 履歴が消された・画面の大きさが変わったなど：同じ言葉で探し直す（表示位置は動かさない）
    private func refreshSearch() {
        if trimHandled { trimHandled = false; return }
        refreshSearchKeepingPosition()
    }

    /// 同じ言葉で探し直す。いま選んでいる結果はそのまま（なければ近いもの）、表示位置は動かさない
    private func refreshSearchKeepingPosition() {
        searchRefreshWork?.cancel()
        searchRefreshWork = nil
        guard !searchQuery.isEmpty else { return }
        let cur: (row: Int, col: Int)? = currentMatch >= firstValid && currentMatch < matches.count
            ? (matches[currentMatch].row, matches[currentMatch].col) : nil
        findMatches(searchQuery)
        if matches.isEmpty {
            currentMatch = -1
        } else if let c = cur {
            // 同じ結果、なければそれより前で一番近いもの、それもなければ最初
            currentMatch = matches.lastIndex { $0.row < c.row || ($0.row == c.row && $0.col <= c.col) } ?? 0
        } else {
            currentMatch = matches.count - 1
        }
        needsDisplay = true
        onMatchesChanged?()
    }

    private var searchRefreshWork: DispatchWorkItem?

    /// 検索中に出力が流れてきたら、新しい行も探し直す。
    /// 流れている間は0.3秒に1回までにまとめる（毎回探すと重いので）
    private func scheduleSearchRefresh() {
        guard !searchQuery.isEmpty, searchRefreshWork == nil else { return }
        let w = DispatchWorkItem { [weak self] in
            self?.searchRefreshWork = nil
            self?.refreshSearchKeepingPosition()
        }
        searchRefreshWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: w)
    }

    /// 大文字小文字をそろえる（英字はその場で計算、それ以外は1文字のときだけ小文字に）
    private static func fold(_ ch: UInt32) -> UInt32 {
        if ch >= 65 && ch <= 90 { return ch + 32 }
        if ch < 128 { return ch }
        guard let u = Unicode.Scalar(ch) else { return ch }
        let l = String(u).lowercased().unicodeScalars
        return l.count == 1 ? l.first!.value : ch
    }

    /// 履歴と画面から探す。文字の比較は数値のまま行う（文字列を作らないので速い）
    private func findMatches(_ query: String) {
        restartBreath()
        matches = []
        matchByRow = [:]
        currentMatch = -1
        firstValid = 0
        let q = query.unicodeScalars.map { Self.fold($0.value) }
        guard !q.isEmpty else { return }
        let total = term.scrollback.count + term.rows
        var chars: [UInt32] = []
        var cols: [Int] = []
        chars.reserveCapacity(256)
        cols.reserveCapacity(256)
        for r in 0..<total {
            guard let line = term.line(r), line.count >= q.count else { continue }
            chars.removeAll(keepingCapacity: true)
            cols.removeAll(keepingCapacity: true)
            for (c, cell) in line.enumerated() where cell.attr & A.wideCont == 0 {
                chars.append(Self.fold(cell.ch == 0 ? 32 : cell.ch))
                cols.append(c)
            }
            guard chars.count >= q.count else { continue }
            var i = 0
            let last = chars.count - q.count
            while i <= last {
                var hit = true
                for k in 0..<q.count where chars[i + k] != q[k] { hit = false; break }
                if hit {
                    let endCell = cols[i + q.count - 1]
                    let w = line[endCell].attr & A.wide != 0 ? 2 : 1
                    // 行は「消えた行数を足した通し番号」で覚える（履歴があふれてもずれない）
                    matchByRow[r + trimmedTotal, default: []].append(matches.count)
                    matches.append((r + trimmedTotal, cols[i], endCell + w - cols[i]))
                    i += q.count
                } else { i += 1 }
            }
        }
    }

    /// older = true で古い方（上）へ
    func nextMatch(older: Bool) {
        // 結果が流れて消えていたら、その場で探し直してから進む
        if matchCount == 0 || searchRefreshWork != nil { refreshSearchKeepingPosition() }
        let n = matchCount
        guard n > 0 else { return }
        let idx = max(0, currentMatch - firstValid)
        showMatch(((idx + (older ? -1 : 1)) % n + n) % n + firstValid)
    }

    /// まだ履歴に残っている検索結果の数と、いま何番目か（表示用、1から）
    var matchCount: Int { matches.count - firstValid }
    var currentMatchNumber: Int { currentMatch - firstValid + 1 }

    private func showMatch(_ i: Int) {
        currentMatch = i
        let row = matches[i].row - trimmedTotal
        guard row >= 0 else { return }
        let sb = term.scrollback.count
        let top = sb - viewOffset
        if row < top || row >= top + term.rows {
            let want = max(0, min(sb, row - term.rows / 2))
            viewOffset = sb - want
            onUserScroll?()
        }
        needsDisplay = true
    }

    func clearSearch() {
        searchRefreshWork?.cancel()
        searchRefreshWork = nil
        searchQuery = ""
        restartBreath()
        matches = []
        matchByRow = [:]
        currentMatch = -1
        needsDisplay = true
    }

    // MARK: - ログ保存

    /// ここまでの履歴を書き出して、あとは行が確定するたびに書き足していく
    func startLog(to url: URL) -> Bool {
        stopLog()
        // ログには画面に出た秘密の値も残るので、自分だけが読み書きできるファイルにする
        let fm = FileManager.default
        guard fm.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]),
              (try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)) != nil,
              let h = try? FileHandle(forWritingTo: url) else { return false }
        logHandle = h
        logURL = url
        logBuffer = Data()
        for l in term.scrollback { appendLog(l) }
        term.resetCommitSkip()
        term.onCommit = { [weak self] l in self?.appendLog(l) }
        flushLog()
        needsDisplay = true
        return true
    }

    /// 止めるときに、いま画面に出ている内容も書いて閉じる
    func stopLog() {
        guard logHandle != nil else { return }
        term.onCommit = nil
        for l in term.uncommittedScreenLines() { appendLog(l) }   // まだ書いていない所だけ
        flushLog()                      // 失敗したら flushLog の中で閉じて知らせる
        guard let h = logHandle else { return }
        try? h.close()
        logHandle = nil
        needsDisplay = true
    }

    private func appendLog(_ l: [Cell]) {
        // 画面の幅で折り返しただけの行は、改行せずに次の行とつなげる（長い行が1行のまま残る）
        let wrapped = Terminal.isWrapped(l)
        logBuffer.append(contentsOf: Array((Terminal.rowText(l, trim: !wrapped) + (wrapped ? "" : "\n")).utf8))
        if logBuffer.count > 64 * 1024 { flushLog(); return }
        if !logFlushScheduled {
            logFlushScheduled = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.flushLog() }
        }
    }

    private func flushLog() {
        logFlushScheduled = false
        guard let h = logHandle, !logBuffer.isEmpty else { return }
        do {
            try h.write(contentsOf: logBuffer)
            logBuffer.removeAll(keepingCapacity: true)
        } catch {
            // 書けなかったら記録を止めて知らせる（記録中の赤い点も消える）
            term.onCommit = nil
            try? h.close()
            logHandle = nil
            logBuffer = Data()
            needsDisplay = true
            if let u = logURL { onLogError?(u, error) }
        }
    }

    // MARK: カーソルのシュン

    /// カーソルが動いていたらアニメを始める。アニメ中なら true。
    /// animate が false（操作していない画面・後ろのウィンドウ）なら、場所だけ覚えて動かさない
    private func updateGlide(animate: Bool) -> Bool {
        let now = CACurrentMediaTime()
        let target = cellRect(term.cx, term.cy)
        if term.cx != lastCursor.col || term.cy != lastCursor.row {
            let first = lastCursor.col < 0
            lastCursor = (term.cx, term.cy)
            if glide && !first && animate {
                glideFrom = isGliding(now) ? glideHeadRect(now) : glideTo
                glideStart = now
                glideInk = glideInk.union(glideFrom).union(target)
                startGlideTimer()
            }
            glideTo = target
        }
        glideTo = target
        return glide && animate && isGliding(now)
    }

    private func isGliding(_ now: CFTimeInterval) -> Bool { now - glideStart < Self.glideTail }

    private func lerpRect(_ a: CGRect, _ b: CGRect, _ k: CGFloat) -> CGRect {
        CGRect(x: a.minX + (b.minX - a.minX) * k, y: a.minY + (b.minY - a.minY) * k, width: a.width, height: a.height)
    }

    private func glideHeadRect(_ now: CFTimeInterval) -> CGRect {
        lerpRect(glideFrom, glideTo, CGFloat(easeOut(clamp01((now - glideStart) / Self.glideHead))))
    }

    /// しっぽの進み具合（0〜1）
    private func glideTailK(_ now: CFTimeInterval) -> Double {
        easeOut(clamp01((now - glideStart - 0.025) / (Self.glideTail - 0.025)))
    }

    /// 残像が残っているかもしれない範囲
    private var glideInk = CGRect.null

    private func drawGlide(_ ctx: CGContext) {
        let now = CACurrentMediaTime()
        let head = cursorShape(glideHeadRect(now))
        let tailK = glideTailK(now)
        let tail = cursorShape(lerpRect(glideFrom, glideTo, CGFloat(tailK)))
        // 先頭としっぽの四角をつなぐ形（凸包）を、うすいカーソル色で塗る
        let pts = [head, tail].flatMap { [CGPoint(x: $0.minX, y: $0.minY), CGPoint(x: $0.maxX, y: $0.minY),
                                          CGPoint(x: $0.maxX, y: $0.maxY), CGPoint(x: $0.minX, y: $0.maxY)] }
        let hull = convexHull(pts)
        if hull.count > 2 {
            ctx.setFillColor(cursorColor.copy(alpha: 0.35 * CGFloat(1 - tailK)) ?? cursorColor)
            ctx.addLines(between: hull)
            ctx.closePath()
            ctx.fillPath()
        }
        ctx.setFillColor(cursorColor.copy(alpha: 0.85) ?? cursorColor)
        ctx.fill(head)
    }

    private func convexHull(_ points: [CGPoint]) -> [CGPoint] {
        let p = points.sorted { $0.x == $1.x ? $0.y < $1.y : $0.x < $1.x }
        guard p.count > 2 else { return p }
        func cross(_ o: CGPoint, _ a: CGPoint, _ b: CGPoint) -> CGFloat { (a.x - o.x) * (b.y - o.y) - (a.y - o.y) * (b.x - o.x) }
        var lower: [CGPoint] = [], upper: [CGPoint] = []
        for pt in p {
            while lower.count >= 2 && cross(lower[lower.count - 2], lower[lower.count - 1], pt) <= 0 { lower.removeLast() }
            lower.append(pt)
        }
        for pt in p.reversed() {
            while upper.count >= 2 && cross(upper[upper.count - 2], upper[upper.count - 1], pt) <= 0 { upper.removeLast() }
            upper.append(pt)
        }
        return Array(lower.dropLast() + upper.dropLast())
    }

    /// アニメのあいだだけ、残像の通る範囲を描き直す
    private func startGlideTimer() {
        guard glideTicker == nil else { return }
        glideTicker = Ticker.start(screen: window?.screen) { [weak self] in
            guard let self else { return false }
            let now = CACurrentMediaTime()
            // これから残像が通るのは、いまのしっぽから行き先まで。前のコマの残像もいっしょに消す
            let ahead = self.lerpRect(self.glideFrom, self.glideTo, CGFloat(self.glideTailK(now))).union(self.glideTo)
            self.setNeedsDisplay(self.glideInk.union(ahead).insetBy(dx: -self.cellW - 2, dy: -2))   // 全角のカーソルのぶん広めに
            self.glideInk = ahead
            if !self.isGliding(now) {
                self.glideTicker = nil
                self.glideInk = .null
                return false
            }
            return true
        }
    }

    /// 消える文字（カーソルの1つ左のマス）の画面座標
    private func deletedCharScreenRect() -> NSRect {
        guard let win = window else { return .zero }
        return win.convertToScreen(convert(cellRect(max(0, term.cx - 1), term.cy), to: nil))
    }

    // 組んだ文字は覚えておいて、描き直すときに使い回す（色は描くときに決める）
    private struct TextKey: Hashable { let text: String; let style: UInt8 }
    private struct TextLine { let line: CTLine; let width: CGFloat; let font: NSFont; let emoji: String? }
    private var textCache: [TextKey: TextLine] = [:]
    private static let colorFromContext = NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String)

    private func textLine(_ s: String, _ at: UInt8) -> TextLine {
        let key = TextKey(text: s, style: at & (A.bold | A.italic))
        if let t = textCache[key] { return t }
        let f: NSFont
        switch (at & A.bold != 0, at & A.italic != 0) {
        case (true, true): f = boldItalicFont
        case (true, false): f = boldFont
        case (false, true): f = italicFont
        default: f = font
        }
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: s, attributes: [.font: f, Self.colorFromContext: true]))
        let color = (CTLineGetGlyphRuns(line) as? [CTRun] ?? []).contains { r in
            let a = CTRunGetAttributes(r) as NSDictionary
            return (a[kCTFontAttributeName] as? NSFont).map { CTFontGetSymbolicTraits($0).contains(.traitColorGlyphs) } ?? false
        }
        let t = TextLine(line: line, width: CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil)), font: f, emoji: color ? s : nil)
        if textCache.count >= 2048 { textCache.removeAll(keepingCapacity: true) }
        textCache[key] = t
        return t
    }

    private func drawRow(_ ctx: CGContext, _ line: [Cell], y: CGFloat, absRow: Int,
                         sel: ((Int, Int), (Int, Int))?, cursorCol: Int?, focused: Bool) {
        let n = min(line.count, term.cols)

        // 背景色
        var c = 0
        while c < n {
            let code = eff(line[c]).bg
            var e = c + 1
            while e < n && eff(line[e]).bg == code { e += 1 }
            if code != 0 {
                let bgc = color(code, bold: false)
                ctx.setFillColor(bgc.copy(alpha: bgc.alpha * cellOpacity) ?? bgc)
                ctx.fill(colsRect(c, e, y: y))
            }
            c = e
        }

        // 選択範囲
        if let s = sel, absRow >= s.0.0, absRow <= s.1.0 {
            let c0 = selRect || absRow == s.0.0 ? s.0.1 : 0
            let c1 = min(selRect || absRow == s.1.0 ? s.1.1 : n - 1, n - 1)
            if c1 >= c0 {
                ctx.setFillColor(selColor)
                ctx.fill(colsRect(c0, c1 + 1, y: y))
            }
        }

        // 検索で見つかった所
        if let ids = matchByRow[absRow + trimmedTotal] {
            for i in ids {
                let m = matches[i]
                let on = i == currentMatch
                let col = palette.count > 3 ? palette[3] : CGColor(srgbRed: 0.9, green: 0.7, blue: 0.3, alpha: 1)
                ctx.setFillColor(col.copy(alpha: on ? 0.75 : 0.28) ?? col)
                let r = CGRect(x: gx + CGFloat(m.col) * cellW, y: y, width: CGFloat(m.len) * cellW, height: cellH)
                ctx.fill(r)
                if on {
                    ctx.setStrokeColor(col)
                    ctx.setLineWidth(1)
                    ctx.stroke(r.insetBy(dx: 0.5, dy: 0.5))
                }
            }
        }

        // カーソル
        if let cc = cursorCol, cc < n {
            let w: CGFloat = line[cc].attr & A.wide != 0 ? 2 : 1
            let r = cursorShape(CGRect(x: gx + CGFloat(cc) * cellW, y: y, width: cellW * w, height: cellH))
            if focused && breathView != nil {
                // 呼吸するカーソルは、下に敷いたレイヤーが描いている
            } else if focused && breathing {
                let b = breathLevel
                ctx.saveGState()
                ctx.setShadow(offset: .zero, blur: 14 * b, color: cursorColor.copy(alpha: 0.9 * b))
                ctx.setFillColor(cursorColor.copy(alpha: b) ?? cursorColor)
                ctx.fill(r)
                ctx.restoreGState()
            } else if focused {
                ctx.setFillColor(cursorColor)
                ctx.fill(r)
            } else if cursorStyle == .block {
                ctx.setStrokeColor(cursorColor)
                ctx.setLineWidth(1)
                ctx.stroke(r.insetBy(dx: 0.5, dy: 0.5))
            } else {
                // 縦棒・下線は枠にできないので、ウィンドウが後ろにあるあいだは薄く塗る
                ctx.setFillColor(cursorColor.copy(alpha: 0.5) ?? cursorColor)
                ctx.fill(r)
            }
        }

        // 文字：ASCII は色・属性ごとにまとめて、それ以外（全角・記号・絵文字）は1文字ずつマスに置く
        var run = ""
        var runFg: UInt32 = 0
        var runAttr: UInt8 = 0
        var runStart = 0
        var runEnd = 0
        let by = y + baseline

        func drawText(_ t: TextLine, _ x: CGFloat, _ fgCode: UInt32, _ at: UInt8) {
            var col = color(fgCode, bold: at & A.bold != 0)
            if at & A.dim != 0 { col = col.copy(alpha: 0.55) ?? col }
            if let emoji = t.emoji {
                // 絵文字は Core Text だと位置がわずかにずれるので、AppKit で描く（オプションなしの draw(with:) は rect の原点がベースライン）
                NSAttributedString(string: emoji, attributes: [.font: t.font, .foregroundColor: NSColor(cgColor: col) ?? NSColor.white])
                    .draw(with: NSRect(x: x, y: by, width: 100_000, height: cellH), options: [], context: nil)
                return
            }
            ctx.setFillColor(col)
            ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)    // 上下が反転したビューの中なので、文字を正しい向きに
            ctx.textPosition = CGPoint(x: x, y: by)
            CTLineDraw(t.line, ctx)
        }
        func decorate(_ c0: Int, _ c1: Int, _ fgCode: UInt32, _ at: UInt8) {
            guard at & (A.underline | A.strike) != 0 else { return }
            ctx.setFillColor(color(fgCode, bold: at & A.bold != 0))
            let x0 = gx + CGFloat(c0) * cellW
            let w = CGFloat(c1 - c0) * cellW
            if at & A.underline != 0 { ctx.fill(CGRect(x: x0, y: by + 2, width: w, height: 1)) }
            if at & A.strike != 0 { ctx.fill(CGRect(x: x0, y: y + cellH / 2, width: w, height: 1)) }
        }
        func flush() {
            if run.isEmpty { return }
            drawText(textLine(run, runAttr), gx + CGFloat(runStart) * cellW, runFg, runAttr)
            decorate(runStart, runEnd, runFg, runAttr)
            run = ""
        }

        for col in 0..<n {
            let cell = line[col]
            if cell.attr & A.wideCont != 0 { continue }
            var f = eff(cell).fg
            // ブロックのときだけ、カーソルの下の文字を背景色で抜く（縦棒・下線は文字に重ならない）
            if let cc = cursorCol, cc == col, focused, cursorStyle == .block { f = Self.defBgAsFg }
            let at = cell.attr & (A.bold | A.italic | A.underline | A.strike | A.dim)
            let ch = cell.ch == 0 ? 32 : cell.ch
            if ch == 32 && at & (A.underline | A.strike) == 0 { flush(); continue }
            let scalar = Unicode.Scalar(ch) ?? "\u{FFFD}"
            if ch < 0x80 {
                if !run.isEmpty && (f != runFg || at != runAttr) { flush() }
                if run.isEmpty { runFg = f; runAttr = at; runStart = col }
                run.unicodeScalars.append(scalar)
                runEnd = col + 1
            } else if (0xE0B0...0xE0B7).contains(ch) {
                // Powerline の区切り記号は、フォントのグリフだとマスの高さに合わず上下にすき間ができるので図形で描く
                flush()
                var pc = color(f, bold: at & A.bold != 0)
                if at & A.dim != 0 { pc = pc.copy(alpha: 0.55) ?? pc }
                drawPowerline(ctx, ch, colsRect(col, col + 1, y: y), pc)
                decorate(col, col + 1, f, at)
            } else {
                flush()
                let wide = cell.attr & A.wide != 0
                let t = textLine(String(Character(scalar)), at)
                let cw = cellW * (wide ? 2 : 1)
                drawText(t, gx + CGFloat(col) * cellW + max(0, (cw - t.width) / 2), f, at)
                decorate(col, col + (wide ? 2 : 1), f, at)
            }
        }
        flush()
    }

    /// Powerline の区切り記号（U+E0B0〜E0B7）をマスいっぱいの図形で描く
    ///   B0 ▶ 塗り / B1 ❯ 線 / B2 ◀ 塗り / B3 ❮ 線 / B4 右半円 塗り / B5 右半円 線 / B6 左半円 塗り / B7 左半円 線
    private func drawPowerline(_ ctx: CGContext, _ ch: UInt32, _ r: CGRect, _ color: CGColor) {
        let toRight = ch <= 0xE0B1 || ch == 0xE0B4 || ch == 0xE0B5   // 右向き（左の辺がまっすぐ）
        let solid = ch % 2 == 0
        let lw = max(1, (cellW * 0.08).rounded())
        ctx.saveGState()
        let path = CGMutablePath()
        let back = toRight ? r.minX : r.maxX    // まっすぐな辺の x
        let tip = toRight ? r.maxX : r.minX     // とがった方・ふくらんだ方の x
        // 塗りのときは、まっすぐな辺を1ピクセルとなりのマスに重ねる（となりの背景とのあいだにすき間が見えないように）
        let ov = solid ? devicePx : 0
        ctx.clip(to: toRight ? CGRect(x: r.minX - ov, y: r.minY, width: r.width + ov, height: r.height)
                             : CGRect(x: r.minX, y: r.minY, width: r.width + ov, height: r.height))
        if ch <= 0xE0B3 {
            // 三角：線のときは線の太さぶん内側に寄せて、マスの外で切れないようにする
            let inset = solid ? 0 : lw / 2
            let b = back, t = toRight ? tip - inset : tip + inset
            path.move(to: CGPoint(x: b, y: r.minY + (solid ? 0 : inset)))
            path.addLine(to: CGPoint(x: t, y: r.midY))
            path.addLine(to: CGPoint(x: b, y: r.maxY - (solid ? 0 : inset)))
            if solid { path.closeSubpath() }
        } else {
            // 半円：まっすぐな辺を中心にした楕円の半分（幅 = マスの幅、高さ = マスの高さ）
            let inset = solid ? 0 : lw / 2
            let rx = r.width - inset, ry = r.height / 2 - inset
            path.addEllipse(in: CGRect(x: back - rx, y: r.midY - ry, width: rx * 2, height: ry * 2))
        }
        if solid {
            ctx.setFillColor(color)
            if ov > 0 { ctx.fill(CGRect(x: toRight ? back - ov : back, y: r.minY, width: ov, height: r.height)) }
            ctx.addPath(path)
            ctx.fillPath()
        } else {
            ctx.setStrokeColor(color)
            ctx.setLineWidth(lw)
            ctx.setLineJoin(.miter)
            ctx.addPath(path)
            ctx.strokePath()
        }
        ctx.restoreGState()
    }

    /// 日本語入力の変換中の文字
    private func drawMarked(_ ctx: CGContext) {
        let s = marked.string
        let w = s.unicodeScalars.reduce(0) { $0 + Terminal.width($1.value) }
        let r = cellRect(term.cx, term.cy, w: max(1, w))
        ctx.setFillColor(bgSolid.copy(alpha: 0.92) ?? bgSolid)
        ctx.fill(r)
        NSAttributedString(string: s, attributes: [.font: font, .foregroundColor: NSColor(cgColor: fg) ?? NSColor.white])
            .draw(with: NSRect(x: r.minX, y: r.minY + baseline, width: 100_000, height: cellH), options: [], context: nil)
        // 下線は全体に細く、いま選んでいる文節だけ太く
        ctx.setFillColor(cursorColor.copy(alpha: 0.6) ?? cursorColor)
        ctx.fill(CGRect(x: r.minX, y: r.minY + baseline + 2, width: r.width, height: 1))
        if markedSel.length > 0 && markedSel.length < marked.length {
            let (x0, sw) = markedSpan(markedSel)
            let sr = cellRect(term.cx + x0, term.cy, w: max(1, sw))
            ctx.setFillColor(cursorColor)
            ctx.fill(CGRect(x: sr.minX + 1, y: r.minY + baseline + 1.5, width: max(1, sr.width - 2), height: 2.5))
        } else {
            ctx.setFillColor(cursorColor)
            ctx.fill(CGRect(x: r.minX, y: r.minY + baseline + 2, width: r.width, height: 1.5))
        }
    }

    // MARK: - キー入力

    /// 最後に Enter を押した時刻。hooks の「頼みごとを送った」知らせを、どの画面のものか見分けるのに使う
    private(set) var lastEnter: Double = 0

    private func send(_ s: String) {
        if s.contains("\r") { lastEnter = CACurrentMediaTime() }
        if viewOffset != 0 { viewOffset = 0; needsDisplay = true }
        pty.write(s)
    }

    override func keyDown(with e: NSEvent) {
        noteActivity()
        let m = e.modifierFlags
        if m.contains(.command) { return }
        // パスワード入力中は日本語入力を使わない（変換中の文字が残っていたら捨てて、矢印キーなどもふつうに送る）
        if pty.isPasswordMode && marked.length > 0 {
            inputContext?.discardMarkedText()
            unmarkText()
        }
        if !hasMarkedText() {
            if let s = special(e) {
                if e.keyCode == 36 || e.keyCode == 76 { onEnter?(cursorScreenRect()) }
                if e.keyCode == 51 { onDelete?(deletedCharScreenRect()) }
                send(s)
                return
            }
            if m.contains(.control) {
                if let ign = e.charactersIgnoringModifiers, let c = Self.ctrlCode(ign) {
                    send(c)
                    return
                }
                if let ch = e.characters, !ch.isEmpty { send(ch); return }
            }
            if m.contains(.option) && optionAsMeta, let ch = e.charactersIgnoringModifiers, !ch.isEmpty {
                send("\u{1b}" + ch)
                return
            }
        }
        // パスワード入力中は日本語入力を通さず、キーの文字（半角）をそのまま送る
        if pty.isPasswordMode, let ch = e.characters, !ch.isEmpty {
            if marked.length > 0 { marked = NSAttributedString(); needsDisplay = true }
            send(ch)
            return
        }
        interpretKeyEvents([e])
    }

    /// Ctrl+キーで送る制御文字。キーボードの配列（JIS など）によって macOS が返す文字がずれるので、キーの文字から自分で決める
    static func ctrlCode(_ ign: String) -> String? {
        guard ign.unicodeScalars.count == 1, let u = ign.unicodeScalars.first else { return nil }
        let v = u.value
        switch v {
        case 0x61...0x7a: return String(UnicodeScalar(UInt8(v - 0x60)))   // a〜z
        case 0x41...0x5a: return String(UnicodeScalar(UInt8(v - 0x40)))   // A〜Z（Shift つき）
        default: break
        }
        switch ign {
        case " ", "@", "2", "`": return "\u{0}"
        case "[", "3", "{": return "\u{1b}"
        case "\\", "4", "|", "¥": return "\u{1c}"
        case "]", "5", "}": return "\u{1d}"
        case "^", "6", "~": return "\u{1e}"
        case "/", "-", "_", "7", "?": return "\u{1f}"
        case "8": return "\u{7f}"
        default: return nil
        }
    }

    /// パスワード入力中は日本語入力（IME）をこのビューで使わせない。変換の学習にパスワードが残らないように
    override var inputContext: NSTextInputContext? {
        pty.isPasswordMode ? nil : super.inputContext
    }

    /// Shift+Enter：AI の入力欄で改行できるように送る。
    ///   アプリが kitty keyboard protocol を頼んでいれば、その形（CSI 13;2 u）。
    ///   頼んでいなくても前面が AI なら Esc+Enter（Claude Code などは、これを改行として受け取る）。ほかはふつうの Enter
    private func shiftEnter() -> String {
        // シェルが前にいるときはふつうの Enter（AI が設定を戻さずに落ちても、シェルに変な文字を送らないように）
        guard let name = pty.foregroundCommand else { return "\r" }
        if term.keyFlags != 0 { return "\u{1b}[13;2u" }
        if AgentKind.detect(name: name, args: pty.foregroundArgs) != nil { return "\u{1b}\r" }
        return "\r"
    }

    private func special(_ e: NSEvent) -> String? {
        let m = e.modifierFlags
        let alt = m.contains(.option)
        let ss = term.appCursor ? "\u{1b}O" : "\u{1b}["
        switch e.keyCode {
        case 36, 76: return m.contains(.shift) ? shiftEnter() : "\r"
        case 51: return alt ? "\u{1b}\u{7f}" : "\u{7f}"
        case 117: return "\u{1b}[3~"
        case 48: return m.contains(.shift) ? "\u{1b}[Z" : "\t"
        case 53: return "\u{1b}"
        case 126: return ss + "A"
        case 125: return ss + "B"
        case 124: return alt ? "\u{1b}f" : ss + "C"
        case 123: return alt ? "\u{1b}b" : ss + "D"
        case 115: return "\u{1b}[H"
        case 119: return "\u{1b}[F"
        case 116: return "\u{1b}[5~"
        case 121: return "\u{1b}[6~"
        case 122: return "\u{1b}OP"
        case 120: return "\u{1b}OQ"
        case 99: return "\u{1b}OR"
        case 118: return "\u{1b}OS"
        case 96: return "\u{1b}[15~"
        case 97: return "\u{1b}[17~"
        case 98: return "\u{1b}[18~"
        case 100: return "\u{1b}[19~"
        case 101: return "\u{1b}[20~"
        case 109: return "\u{1b}[21~"
        case 103: return "\u{1b}[23~"
        case 111: return "\u{1b}[24~"
        default: return nil
        }
    }

    // MARK: - NSTextInputClient（日本語入力）

    func insertText(_ string: Any, replacementRange: NSRange) {
        let s = (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
        if marked.length > 0 { marked = NSAttributedString(); needsDisplay = true }
        if s.isEmpty { return }
        onType?(cursorScreenRect())
        send(s)
    }

    override func doCommand(by selector: Selector) {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            onEnter?(cursorScreenRect())
            send("\r")
        case #selector(NSResponder.insertTab(_:)): send("\t")
        case #selector(NSResponder.deleteBackward(_:)):
            onDelete?(deletedCharScreenRect())
            send("\u{7f}")
        case #selector(NSResponder.cancelOperation(_:)): send("\u{1b}")
        default: break
        }
    }

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        if let a = string as? NSAttributedString { marked = a }
        else if let s = string as? String { marked = NSAttributedString(string: s) }
        let loc = min(max(0, selectedRange.location), marked.length)
        markedSel = NSRange(location: loc, length: max(0, min(selectedRange.length, marked.length - loc)))
        needsDisplay = true
    }

    func unmarkText() { marked = NSAttributedString(); markedSel = NSRange(location: 0, length: 0); needsDisplay = true }
    func selectedRange() -> NSRange { marked.length > 0 ? markedSel : NSRange(location: 0, length: 0) }
    func markedRange() -> NSRange {
        marked.length > 0 ? NSRange(location: 0, length: marked.length) : NSRange(location: NSNotFound, length: 0)
    }
    func hasMarkedText() -> Bool { marked.length > 0 }
    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? { nil }
    func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }
    /// 変換候補の窓の場所：変換中の文字のうち、その文節の下に出す
    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        guard marked.length > 0, let win = window else { return cursorScreenRect() }
        let loc = min(max(0, range.location == NSNotFound ? 0 : range.location), marked.length)
        let len = min(max(0, range.length), marked.length - loc)
        actualRange?.pointee = NSRange(location: loc, length: len)
        let (x0, w) = markedSpan(NSRange(location: loc, length: len))
        let r = cellRect(term.cx + x0, term.cy, w: max(1, w))
        return win.convertToScreen(convert(r, to: nil))
    }

    /// 変換中の文字の range が、カーソルから何マス目に始まって何マスぶんか
    private func markedSpan(_ range: NSRange) -> (Int, Int) {
        let ns = marked.string as NSString
        func cells(_ s: String) -> Int { s.unicodeScalars.reduce(0) { $0 + Terminal.width($1.value) } }
        let head = cells(ns.substring(to: range.location))
        return (head, cells(ns.substring(with: range)))
    }
    func characterIndex(for point: NSPoint) -> Int { NSNotFound }

    // MARK: - マウス（選択・ドラッグ）

    private func cellAt(_ e: NSEvent) -> (Int, Int) {
        cellAt(point: convert(e.locationInWindow, from: nil))
    }

    private func cellAt(point p: NSPoint) -> (Int, Int) {
        let r = max(0, min(term.rows - 1, Int((p.y - gy + shiftUp) / cellH)))
        let c = max(0, min(term.cols - 1, Int((p.x - gx) / cellW)))
        return (term.scrollback.count - viewOffset + r, c)
    }

    private func orderedSel() -> ((Int, Int), (Int, Int))? {
        guard let a = selA, let b = selB else { return nil }
        if selRect { return ((min(a.0, b.0), min(a.1, b.1)), (max(a.0, b.0), max(a.1, b.1))) }
        return (a.0 < b.0 || (a.0 == b.0 && a.1 <= b.1)) ? (a, b) : (b, a)
    }

    override func mouseDown(with e: NSEvent) {
        noteActivity()
        let p = convert(e.locationInWindow, from: nil)
        if p.y < topPad - 6 { window?.performDrag(with: e); return }   // 上の余白でウィンドウ移動
        window?.makeFirstResponder(self)
        if reportsMouse(e) { pressMouse(0, e); return }
        let pos = cellAt(e)
        selRect = e.clickCount < 2 && e.modifierFlags.contains(.option)
        if e.clickCount == 2 { selectWord(at: pos) } else { selA = pos; selB = nil }
        dragPoint = p
        needsDisplay = true
    }

    override func mouseDragged(with e: NSEvent) {
        if heldButton != nil { dragMouse(e); return }
        guard selA != nil else { return }
        let p = convert(e.locationInWindow, from: nil)
        dragPoint = p
        selB = cellAt(point: p)
        updateDragScroll()
        needsDisplay = true
    }

    // MARK: - 選択しながらスクロール
    //
    // ・ドラッグ中にホイールやトラックパッドでスクロールしたら、選択の終わりをマウスの下のマスに合わせ直す
    // ・ドラッグしたまま上下の端からはみ出したら、はみ出したぶんだけ自動でスクロールする

    private var dragPoint: NSPoint?          // 選択のドラッグ中、マウスがいまいる場所（押していなければ nil）
    private var dragScrollTicker: Ticker?
    private var dragClock = FrameClock()
    private var dragScrollAccum: CGFloat = 0

    /// スクロールして画面が動いたら、選択の終わりをマウスの下のマスに合わせ直す
    private func followDragSelection() {
        guard let p = dragPoint, selA != nil else { return }
        selB = cellAt(point: p)
        needsDisplay = true
    }

    /// 文字の格子から上（＋）・下（−）にどれだけはみ出しているか（px）。中にいれば 0
    private func dragOvershoot(_ p: NSPoint) -> CGFloat {
        let bottom = min(bounds.maxY - 2, gy + CGFloat(term.rows) * cellH)
        if p.y < gy { return gy - p.y }
        if p.y > bottom { return bottom - p.y }
        return 0
    }

    private func updateDragScroll() {
        guard let p = dragPoint, selA != nil, !term.isAlt, dragOvershoot(p) != 0 else { stopDragScroll(); return }
        guard dragScrollTicker == nil else { return }
        dragClock.reset()
        dragScrollTicker = Ticker.start(screen: window?.screen) { [weak self] in
            guard let self else { return false }
            self.dragScrollTick()
            return self.dragScrollTicker != nil
        }
    }

    private func stopDragScroll() {
        dragScrollTicker?.stop()
        dragScrollTicker = nil
        dragScrollAccum = 0
    }

    private func dragScrollTick() {
        guard let p = dragPoint, selA != nil, !term.isAlt else { stopDragScroll(); return }
        let over = dragOvershoot(p)
        guard over != 0 else { stopDragScroll(); return }
        // 大きくはみ出すほど速く（1秒あたり 6〜120 行）
        let speed: CGFloat = max(6, min(120, Swift.abs(over) / cellH * 12))
        let step: CGFloat = (over > 0 ? speed : -speed) / 60 * dragClock.frames()   // 画面のコマの速さによらず同じ速さ
        if smoothScroll {
            stopSmooth()
            setSmooth(offF + step)     // この中で選択も合わせ直す
            offTarget = offF
        } else {
            dragScrollAccum += step
            let lines = Int(dragScrollAccum)
            if lines != 0 {
                dragScrollAccum -= CGFloat(lines)
                viewOffset = max(0, min(term.scrollback.count, viewOffset + lines))
                followDragSelection()
            }
        }
        onUserScroll?()
    }

    override func mouseUp(with e: NSEvent) {
        if heldButton == 0 { releaseMouse(e); return }
        dragPoint = nil
        stopDragScroll()
        if e.clickCount < 2 {
            if let a = selA, let b = selB, a == b { selA = nil; selB = nil }
            if selB == nil { selA = nil }
        }
        needsDisplay = true
    }

    // MARK: - マウスの操作をアプリに送る（1000/1002/1003、1006）
    //
    // アプリがマウスを頼んでいるときは、クリック・ドラッグ・離したことをそのアプリに送る
    // （lazygit や vim でクリックして選べるように）。Shift か Option を押しながらなら、今までどおり文字の選択になる

    private var heldButton: Int?             // アプリに「押した」と送ったボタン（0 左、1 真ん中、2 右）
    private var lastMouseCell: (Int, Int)?   // 最後に送った場所。同じマスの中の動きは送らない
    private var moveTracking: NSTrackingArea?

    private func reportsMouse(_ e: NSEvent) -> Bool {
        checkInputOwner()
        return term.mouseTracking && ownerInFront && e.modifierFlags.intersection([.shift, .option]).isEmpty
    }

    /// マウスやキーの特別な送り方を頼んだアプリ（の前面のグループ。シェル自身なら 0）
    private var inputOwner: pid_t?

    /// 頼んだアプリが前面からいなくなっていたら、送り方をふつうに戻す。
    /// ssh が切れたときなど、アプリが後片付けできずに終わると、シェルにマウスの合図が大量に流れ込むのを防ぐ
    func checkInputOwner() {
        guard let owner = inputOwner, term.hasInputModes else { inputOwner = nil; return }
        let fg = pty.foregroundGroup
        guard fg != owner else { return }
        // 前面が変わった。頼んだアプリが終わっていれば戻す（Ctrl+Z で止めただけなら、戻ってくるまで待つ）
        if owner != 0 && kill(-owner, 0) != 0 {
            term.resetInputModes()
            inputOwner = nil
            heldButton = nil
            lastMouseCell = nil
        }
    }

    /// マウスのいるマス（1 から数える。列, 行）
    private func mouseCell(_ e: NSEvent) -> (Int, Int) {
        let p = convert(e.locationInWindow, from: nil)
        let row = max(1, min(term.rows, Int(floor((p.y - gy + shiftUp) / cellH)) + 1))
        let col = max(1, min(term.cols, Int(floor((p.x - gx) / cellW)) + 1))
        return (col, row)
    }

    /// いま前面にいるのが、マウスを頼んだアプリか
    private var ownerInFront: Bool { inputOwner.map { $0 == pty.foregroundGroup } ?? true }

    private func mouseReport(_ button: Int, _ col: Int, _ row: Int, release: Bool, _ e: NSEvent) -> String {
        var b = button
        if e.modifierFlags.contains(.control) { b += 16 }
        if term.sgrMouse { return "\u{1b}[<\(b);\(col);\(row)" + (release ? "m" : "M") }
        // 古い形は、離したときボタンを区別できない（3 と送る）。位置は 223 まで
        if release { b = (b & ~3) | 3 }
        func ch(_ v: Int) -> String { String(UnicodeScalar(UInt8(min(255, 32 + v)))) }
        return "\u{1b}[M" + ch(b) + ch(min(223, col)) + ch(min(223, row))
    }

    private func pressMouse(_ button: Int, _ e: NSEvent) {
        if selA != nil { selA = nil; selB = nil; needsDisplay = true }
        if viewOffset != 0 { viewOffset = 0; needsDisplay = true }
        let (col, row) = mouseCell(e)
        heldButton = button
        lastMouseCell = (col, row)
        pty.write(mouseReport(button, col, row, release: false, e))
    }

    private func dragMouse(_ e: NSEvent) {
        guard let b = heldButton, term.mouseMode == 1002 || term.mouseMode == 1003 else { return }
        let (col, row) = mouseCell(e)
        if let l = lastMouseCell, l == (col, row) { return }
        lastMouseCell = (col, row)
        pty.write(mouseReport(32 + b, col, row, release: false, e))
    }

    private func releaseMouse(_ e: NSEvent) {
        guard let b = heldButton else { return }
        heldButton = nil
        lastMouseCell = nil
        guard term.mouseTracking else { return }
        let (col, row) = mouseCell(e)
        pty.write(mouseReport(b, col, row, release: true, e))
    }

    override func rightMouseDown(with e: NSEvent) {
        if reportsMouse(e) { window?.makeFirstResponder(self); pressMouse(2, e) } else { super.rightMouseDown(with: e) }
    }
    override func rightMouseDragged(with e: NSEvent) {
        if heldButton == 2 { dragMouse(e) } else { super.rightMouseDragged(with: e) }
    }
    override func rightMouseUp(with e: NSEvent) {
        if heldButton == 2 { releaseMouse(e) } else { super.rightMouseUp(with: e) }
    }
    override func otherMouseDown(with e: NSEvent) {
        if e.buttonNumber == 2, reportsMouse(e) { window?.makeFirstResponder(self); pressMouse(1, e) } else { super.otherMouseDown(with: e) }
    }
    override func otherMouseDragged(with e: NSEvent) {
        if heldButton == 1 { dragMouse(e) } else { super.otherMouseDragged(with: e) }
    }
    override func otherMouseUp(with e: NSEvent) {
        if heldButton == 1 { releaseMouse(e) } else { super.otherMouseUp(with: e) }
    }

    /// 1003 のときは、ボタンを押していない移動も送る
    override func mouseMoved(with e: NSEvent) {
        guard heldButton == nil, term.mouseMode == 1003, reportsMouse(e),
              bounds.contains(convert(e.locationInWindow, from: nil)) else { super.mouseMoved(with: e); return }
        let (col, row) = mouseCell(e)
        if let l = lastMouseCell, l == (col, row) { return }
        lastMouseCell = (col, row)
        pty.write(mouseReport(35, col, row, release: false, e))
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let t = moveTracking { removeTrackingArea(t) }
        let t = NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(t)
        moveTracking = t
    }

    private func selectWord(at p: (Int, Int)) {
        guard let line = term.line(p.0) else { return }
        func isWord(_ c: Int) -> Bool {
            guard c >= 0 && c < line.count else { return false }
            let cell = line[c]
            if cell.attr & A.wideCont != 0 { return true }
            return cell.ch != 32 && cell.ch != 0
        }
        guard isWord(p.1) else { return }
        var s = p.1, e = p.1
        while isWord(s - 1) { s -= 1 }
        while isWord(e + 1) { e += 1 }
        selA = (p.0, s)
        selB = (p.0, e)
    }

    override func scrollWheel(with e: NSEvent) {
        // AI エージェントなどがマウスの操作を受け取りたがっているときは、ホイールをそのアプリに送る
        // （アプリが自分の画面の中をスクロールする。ふつうのターミナルと同じ動き）
        checkInputOwner()
        if term.mouseTracking && ownerInFront {
            let dy = e.hasPreciseScrollingDeltas ? e.scrollingDeltaY / cellH : e.scrollingDeltaY
            scrollAccum += dy
            let lines = Int(scrollAccum)
            guard lines != 0 else { return }
            scrollAccum -= CGFloat(lines)
            let (col, row) = mouseCell(e)
            let one = mouseReport(lines > 0 ? 64 : 65, col, row, release: false, e)   // 上へ / 下へ
            pty.write(String(repeating: one, count: min(Swift.abs(lines), 10)))
            return
        }
        // スムーズスクロールは、1行未満の細かい動きもそのまま使う（整数の行にまとめる前に分ける）
        if smoothScroll && !term.isAlt {
            scrollAccum = 0
            let sb = CGFloat(term.scrollback.count)
            if e.hasPreciseScrollingDeltas {
                // トラックパッド：目標を指の動きどおりに動かし、画面の書き換えに合わせて素早く追いかける
                // （合図が届く間隔のばらつきをならして、カクつかないように）。慣性も macOS がそのまま送ってくる
                if e.phase == .began { offTarget = offF }
                glide(to: offTarget + e.scrollingDeltaY / cellH, tau: Self.tauTrackpad)
            } else {
                // マウスのホイール：目標の位置まで、なめらかに追いかける
                glide(to: min(sb, offTarget + e.scrollingDeltaY), tau: Self.tauWheel)
            }
            return
        }
        let dy = e.hasPreciseScrollingDeltas ? e.scrollingDeltaY / cellH : e.scrollingDeltaY
        scrollAccum += dy
        let lines = Int(scrollAccum)
        if lines == 0 { return }
        scrollAccum -= CGFloat(lines)
        if term.isAlt {   // vim や less の中では矢印キーとして送る
            let seq = (term.appCursor ? "\u{1b}O" : "\u{1b}[") + (lines > 0 ? "A" : "B")
            pty.write(String(repeating: seq, count: min(Swift.abs(lines), 10)))
            return
        }
        viewOffset = max(0, min(term.scrollback.count, viewOffset + lines))
        onUserScroll?()
        needsDisplay = true
        followDragSelection()
    }

    // MARK: - メニューから呼ばれる操作
    //
    // Edit メニューは macOS 標準の copy: / paste: を送る。ターミナルではここで受け、
    // 保存ダイアログや検索窓などの入力欄では、その入力欄が受ける

    @objc func copy(_ sender: Any?) {
        guard let s = orderedSel() else { return }
        let text = selRect ? term.rectText(rows: s.0.0...s.1.0, cols: s.0.1...s.1.1) : term.text(from: s.0, to: s.1)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    @objc func paste(_ sender: Any?) {
        guard var s = NSPasteboard.general.string(forType: .string) else { return }
        s = s.replacingOccurrences(of: "\r\n", with: "\r").replacingOccurrences(of: "\n", with: "\r")
        // 貼り付けた文字の中に「貼り付け終わり」の合図が仕込まれていると、そこから先がコマンドとして実行されてしまうので取り除く
        s = s.replacingOccurrences(of: "\u{1b}[201~", with: "").replacingOccurrences(of: "\u{1b}[200~", with: "")
        send(term.bracketedPaste ? "\u{1b}[200~" + s + "\u{1b}[201~" : s)
    }
}

/// 呼吸するカーソル。ターミナルの文字の下に敷いて、動きは GPU に任せる（アプリは何も描き直さない）
private final class BreathView: NSView {
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    init(frame: NSRect, cursor r: CGRect, color: CGColor) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = true
        let path = CGPath(rect: r, transform: nil)
        let glow = CALayer(), fill = CAShapeLayer()
        glow.shadowPath = path
        glow.shadowColor = color
        glow.shadowOffset = .zero
        fill.path = path
        fill.fillColor = color

        // 明るさ 0.3〜1（最初は 1 から始めて、なめらかに暗くなっていく）
        let levels = (0...32).map { 0.3 + 0.7 * (0.5 + 0.5 * cos(Double($0) / 32 * 2 * .pi)) }
        func run(_ l: CALayer, _ key: String, _ value: (Double) -> Double) {
            let a = CAKeyframeAnimation(keyPath: key)
            a.values = levels.map(value)
            a.duration = 2 * .pi / 1.7
            a.repeatCount = .infinity
            a.preferredFrameRateRange = CAFrameRateRange(minimum: 15, maximum: 30, preferred: 30)   // ずっと動くので控えめに
            l.add(a, forKey: key)
        }
        run(fill, "opacity") { $0 }
        run(glow, "shadowOpacity") { 0.9 * $0 * $0 }
        run(glow, "shadowRadius") { 7 * $0 }
        layer?.addSublayer(glow)
        layer?.addSublayer(fill)
    }
    required init?(coder: NSCoder) { fatalError("not supported") }
}
