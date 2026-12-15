import AppKit
import Carbon
import UserNotifications

extension Notification.Name {
    static let terminailToggle = Notification.Name("TerminailToggle")
    static let terminailOpen = Notification.Name("io.github.lay-kuw.terminail.open")
}

/// WindowServer の背景ぼかし（非公開APIなので、見つからなければ何もしない）
enum WindowBlur {
    private typealias ConnFn = @convention(c) () -> Int32
    private typealias BlurFn = @convention(c) (Int32, Int32, Int32) -> Int32
    private static let rtldDefault = UnsafeMutableRawPointer(bitPattern: -2)
    private static let conn: ConnFn? = dlsym(rtldDefault, "CGSMainConnectionID").map { unsafeBitCast($0, to: ConnFn.self) }
    private static let blur: BlurFn? = dlsym(rtldDefault, "CGSSetWindowBackgroundBlurRadius").map { unsafeBitCast($0, to: BlurFn.self) }

    @discardableResult
    static func set(_ window: NSWindow, radius: Int) -> Bool {
        guard let c = conn, let b = blur, window.windowNumber > 0 else { return false }
        return b(c(), Int32(window.windowNumber), Int32(radius)) == 0
    }
}

/// macOS 標準のすりガラス（NSVisualEffectView）から、色味の層を取り除いてぼかしの強さだけ調整できるようにしたもの。
/// 角丸は maskImage で切り抜くので、ぼかしも角に沿う。
final class GlassView: NSVisualEffectView {
    var radius: Int = 20 { didSet { if radius != oldValue { tune() } } }
    var corner: CGFloat = 8 { didSet { if corner != oldValue { maskImage = GlassView.mask(corner) } } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        blendingMode = .behindWindow
        state = .active
        material = .hudWindow
        maskImage = GlassView.mask(corner)
    }
    required init?(coder: NSCoder) { fatalError("not supported") }

    override func layout() { super.layout(); tune() }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); tune() }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); tune() }

    static func mask(_ r: CGFloat) -> NSImage? {
        guard r > 0 else { return nil }
        let d = r * 2 + 1
        let img = NSImage(size: NSSize(width: d, height: d), flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: r, yRadius: r).fill()
            return true
        }
        img.capInsets = NSEdgeInsets(top: r, left: r, bottom: r, right: r)
        img.resizingMode = .stretch
        return img
    }

    /// 中の層を調べて、ぼかし以外のフィルタと色の層を消し、ぼかしの半径を設定する
    func tune() {
        guard let root = layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        _ = walk(root)
        CATransaction.commit()
    }

    /// 戻り値：この層の下にぼかしの層があるか
    private func walk(_ l: CALayer) -> Bool {
        if NSStringFromClass(type(of: l)).contains("Backdrop") {
            if let fs = l.filters as? [NSObject] {
                let blurs = fs.filter { (($0.value(forKey: "name") as? String) ?? "").lowercased().contains("blur") }
                if !blurs.isEmpty && blurs.count != fs.count { l.filters = blurs }
                for f in blurs {
                    if let n = f.value(forKey: "name") as? String {
                        l.setValue(radius, forKeyPath: "filters.\(n).inputRadius")
                    }
                }
            }
            // 標準では背景を 1/8 に縮めてからぼかしているので半径がほぼ効かない。等倍にして半径をそのまま px で効かせる
            l.setValue(1.0, forKey: "scale")
            return true
        }
        var has = false
        for s in l.sublayers ?? [] where walk(s) { has = true }
        if !has && l !== layer {
            l.isHidden = true   // ぼかしと関係ない層（色味・ハイライトなど）は消す
        }
        return has
    }
}

/// タイトルバーなし・画面外にも動かせるウィンドウ
final class AppWindow: NSWindow {
    /// macOS が実際にこのウィンドウに使っている角の丸さ。
    /// macOS 26 以降はウィンドウの種類で丸さが変わり、それを取り出す公開の方法がないので、
    /// AppKit の中の値を読めれば読む（読むだけ。書き換えはしない）。読めなければ大きめの値にして、
    /// 光る枠やすりガラスが角で切れないようにする。フルスクリーンでは角がないので 0
    var cornerRadius: CGFloat {
        if styleMask.contains(.fullScreen) { return 0 }
        let key = "_cornerRadius"
        let candidates: [NSObject?] = [self, contentView?.superview]   // ウィンドウ本体と、その枠のビュー
        for obj in candidates.compactMap({ $0 }) where obj.responds(to: NSSelectorFromString(key)) {
            if let n = obj.value(forKey: key) as? NSNumber, n.doubleValue > 0, n.doubleValue < 100 {
                return CGFloat(n.doubleValue)
            }
        }
        if #available(macOS 26.0, *) { return 26 }
        return 10
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSMenuItemValidation, UNUserNotificationCenterDelegate {
    private var config = Config.load()
    private var windows: [TermWindow] = []      // 開いているウィンドウ（どれも同じ扱い）
    private var hidden: [TermWindow] = []       // ホットキーで隠したウィンドウ（次に呼んだとき出す）
    private var windowsMenu: NSMenu?
    private var configWatch: DispatchSourceFileSystemObject?
    private var configFileWatch: DispatchSourceFileSystemObject?
    private var lastConfigText = ""
    private var reloadWork: DispatchWorkItem?
    private let fx = FX()
    private var hotKeyRef: EventHotKeyRef?
    private var handlerInstalled = false
    private var lastKind: SummonKind = .fade
    private var launched = false
    private var hiding = false
    private var secureOn = false                // いま Secure Keyboard Entry が効いているか
    private let toaster = Toaster()
    private var badgeCount = 0
    private var askedNotify = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        // すでに Terminail が動いていたら、そっちのウィンドウを出してもらって自分は終わる（ホットキーの取り合いを防ぐ）
        let me = NSRunningApplication.current
        if let id = Bundle.main.bundleIdentifier,
           NSRunningApplication.runningApplications(withBundleIdentifier: id).contains(where: { $0.processIdentifier != me.processIdentifier }) {
            DistributedNotificationCenter.default().postNotificationName(.terminailOpen, object: nil, userInfo: nil, deliverImmediately: true)
            NSApp.terminate(nil)
            return
        }
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(openTerminal), name: .terminailOpen, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(toggle), name: .terminailToggle, object: nil)
        buildMenu()
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        registerHotKey()
        watchConfig()
        watchTabKeys()
        // AI の hooks からの知らせ（`Terminail --hook …` が送ってくる）。裏にいるときも、すぐ受け取る
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(agentHook(_:)), name: AgentHookEvent.name,
                                                            object: nil, suspensionBehavior: .deliverImmediately)
        if AgentHooks.consent == "on" { AgentHooks.install() }   // アプリの場所が変わっていても、hooks がここを指すように
        clearOldApprovals()
        HookReply.sweep()
        newWindow()
        launched = true
        // AI モードで始める設定なら、ウィンドウが出てから hooks のことを一度だけ聞く
        if config.bool("agent.mode") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in self?.askHooksIfNeeded() }
        }
    }

    /// ⌘Tab などでアプリに切り替えたとき、ウィンドウが1枚も出ていなければ出す
    func applicationDidBecomeActive(_ notification: Notification) {
        updateSecureInput()
        badgeCount = 0
        NSApp.dockTile.badgeLabel = nil
        guard launched, !fx.isSummoning, !hiding else { return }
        if !windows.contains(where: { $0.window.isVisible }) { showAll() }
    }

    /// Finder や Dock から、すでに起動中の Terminail をもう一度開いたとき
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openTerminal()
        return false
    }

    func applicationWillResignActive(_ notification: Notification) {
        setSecureInput(false)
    }

    func applicationWillTerminate(_ notification: Notification) {
        setSecureInput(false)
        windows.forEach { $0.terminateAll() }
    }

    // MARK: - Secure Keyboard Entry（ほかのアプリからキー入力を盗み見られないようにする）

    /// アプリが前にいるあいだだけ有効にする（後ろにいるときまで効かせると、ほかのアプリの入力を邪魔するため）
    private func updateSecureInput() {
        setSecureInput(config.bool("security.secure_input") && NSApp.isActive)
    }

    private func setSecureInput(_ on: Bool) {
        guard on != secureOn else { return }
        if on { EnableSecureEventInput() } else { DisableSecureEventInput() }
        secureOn = on
    }

    // MARK: - 長いコマンドが終わったときの通知

    private static func duration(_ s: Double) -> String {
        let n = Int(s.rounded())
        if n < 60 { return "\(n)s" }
        if n < 3600 { return "\(n / 60)m \(n % 60)s" }
        return String(format: "%dh %02dm", n / 3600, (n % 3600) / 60)
    }

    /// notify の設定に合わせて知らせる：toast（既定）/ system / dock / tab（tab は TermWindow 側で光らせる）
    private func commandFinished(_ w: TermWindow, _ t: Tab, _ cmd: String, _ took: Double) {
        let styles = Set(config.strings("notify.style"))
        let time = Self.duration(took)
        if styles.contains("toast") {
            var n = notice(w, t, nil)
            n.title = "\(cmd) finished"
            n.subtitle = "Took \(time)"
            toaster.show(n, near: w.window) { [weak self, weak w, weak t] in
                guard let w, let t else { return }
                self?.focus(w, t)
            }
        }
        if styles.contains("system") { systemNotify(w, t, cmd, time) }
        if styles.contains("dock") && !NSApp.isActive {
            badgeCount += 1
            NSApp.dockTile.badgeLabel = "\(badgeCount)"
            NSApp.requestUserAttention(.informationalRequest)
        }
    }

    private func focus(_ w: TermWindow, _ t: Tab, pane: String? = nil) {
        hidden.removeAll { $0 === w }
        NSApp.activate(ignoringOtherApps: true)
        w.window.makeKeyAndOrderFront(nil)
        w.select(tab: t, pane: pane)
    }

    /// 承認のボタン（カード）：その画面に答える。答えられなかったら、その画面を開く
    private func answer(_ pane: String, _ request: Int, yes: Bool) {
        for w in windows {
            guard let sent = w.answer(paneID: pane, request: request, yes: yes) else { continue }
            if !sent, let t = w.tabs.first(where: { $0.panes.contains { $0.view.paneID == pane } }) { focus(w, t, pane: pane) }
            return
        }
    }

    private func systemNotify(_ w: TermWindow, _ t: Tab, _ cmd: String, _ time: String) {
        let content = UNMutableNotificationContent()
        content.title = "\(cmd) finished"
        content.body = "Took \(time) · \(w.iconText(t)) \(t.name)"
        content.sound = .default
        content.userInfo = ["seq": w.seq, "slot": t.slot]
        postSystem(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }

    private static func approvalID(_ paneID: String) -> String { "approval." + paneID }

    /// macOS の通知を出す。初めてなら許可を頼んでから。
    /// still：出す直前にまだ出してよいか（許可を待っているあいだに承認待ちが終わっていたら出さない）
    private func postSystem(_ req: UNNotificationRequest, still: @escaping () -> Bool = { true }) {
        guard Bundle.main.bundleIdentifier != nil else { return }
        let center = UNUserNotificationCenter.current()
        let add = { [weak self] in
            guard still() else { return }
            center.add(req) { _ in
                // 出しているあいだに承認待ちが終わっていたら、すぐ消す
                DispatchQueue.main.async {
                    guard let self, let pane = req.content.userInfo["pane"] as? String, self.postedApproval[pane] == nil else { return }
                    center.removeDeliveredNotifications(withIdentifiers: [req.identifier])
                }
            }
        }
        if askedNotify { add(); return }
        center.delegate = self
        center.requestAuthorization(options: [.alert, .sound]) { [weak self] ok, _ in
            DispatchQueue.main.async {
                self?.askedNotify = true
                if ok { add() }
            }
        }
    }

    /// 前に動いていたときの承認待ちの通知は、もう答えられないので消す
    private func clearOldApprovals() {
        guard Bundle.main.bundleIdentifier != nil else { return }
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.getDeliveredNotifications { list in
            let ids = list.map(\.request.identifier).filter { $0.hasPrefix(Self.approvalID("")) }
            if !ids.isEmpty { center.removeDeliveredNotifications(withIdentifiers: ids) }
        }
    }

    /// 画面ごとに、macOS の通知で出した承認待ち（要求の番号と中身）
    private var postedApproval: [String: [String]] = [:]

    /// AI の承認待ちを macOS の通知で知らせる（画面ごとに1つ。出し直すと置き換わる）。
    /// バナーは長い中身を途中で切るので、ボタンはつけない。クリックでその画面を開いて答えてもらう
    private func systemApproval(_ w: TermWindow, _ t: Tab, _ p: Pane, _ a: AgentState) {
        let content = UNMutableNotificationContent()
        let paneID = p.view.paneID, request = String(a.requestID)
        content.title = "\(t.name) · \(a.kind.title) " + (a.asking ? "has a question" : "needs you")
        let what = a.asking || a.requestDetail.isEmpty ? a.request : [a.requestTool, a.requestDetail].filter { !$0.isEmpty }.joined(separator: ": ")
        content.body = what.isEmpty ? (a.asking ? "Answer in the tab" : "Waiting for your OK") : String(what.prefix(200)) + (what.count > 200 ? "…" : "")
        if !a.asking { content.subtitle = a.requestNote }
        let mark = [request, content.title, content.subtitle, content.body]
        let before = postedApproval[paneID]
        guard mark != before else { return }
        content.sound = before?.first == request ? nil : .default       // 同じ要求の出し直しでは、音を鳴らさない
        postedApproval[paneID] = mark
        content.userInfo = ["seq": w.seq, "slot": t.slot, "pane": paneID]
        postSystem(UNNotificationRequest(identifier: Self.approvalID(paneID), content: content, trigger: nil)) { [weak self, weak p] in
            self?.postedApproval[paneID] == mark && p?.agent?.status == .approval && p?.agent?.answered == false
        }
    }

    /// 承認待ちが終わった（Terminail で答えた・AI が先に進んだ）：その通知を消す
    private func removeSystemApproval(_ paneID: String) {
        postedApproval[paneID] = nil
        guard askedNotify else { return }
        let id = Self.approvalID(paneID)
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [id])
        center.removeDeliveredNotifications(withIdentifiers: [id])
    }

    /// アプリが前にあっても（別のタブを見ているときなど）バナーを出す
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) {
        done([.banner, .sound])
    }

    /// 通知をクリックしたら、そのタブ（承認待ちなら、その画面）を前に出す
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler done: @escaping () -> Void) {
        let info = response.notification.request.content.userInfo
        DispatchQueue.main.async { [weak self] in
            defer { done() }
            guard let self else { return }
            if let seq = info["seq"] as? Int, let w = self.windows.first(where: { $0.seq == seq }) {
                if let pane = info["pane"] as? String, let t = w.tabs.first(where: { $0.panes.contains { $0.view.paneID == pane } }) {
                    self.focus(w, t, pane: pane)
                } else if let slot = info["slot"] as? Int, let t = w.tabs.first(where: { $0.slot == slot }) {
                    self.focus(w, t)
                } else if let t = w.tabs.first {
                    self.focus(w, t)
                }
            }
        }
    }

    // MARK: - 検索・ログ

    @objc func find() { keyTermWindow?.showSearch() }

    /// Edit → New Log…：保存先を選んだら、いまのタブの内容を全部テキストで記録しはじめる
    @objc func newLog() {
        guard let w = keyTermWindow else { return }
        let panel = NSSavePanel()
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH-mm"
        panel.nameFieldStringValue = "Terminail \(f.string(from: Date())).log"
        panel.canCreateDirectories = true
        panel.beginSheetModal(for: w.window) { [weak w] res in
            guard res == .OK, let url = panel.url, let w else { return }
            if !w.startLog(to: url) {
                let a = NSAlert()
                a.messageText = "Couldn't start the log"
                a.informativeText = url.path
                a.runModal()
            }
        }
    }

    @objc func stopLog() { keyTermWindow?.stopLog() }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(newLog): return keyTermWindow.map { !$0.isLogging } ?? false
        case #selector(stopLog): return keyTermWindow?.isLogging ?? false
        case #selector(find): return keyTermWindow != nil
        case #selector(toggleAgentMode):
            item.state = keyTermWindow?.agentMode == true ? .on : .off
            return keyTermWindow != nil
        default: return true
        }
    }

    // MARK: - AI エージェント

    /// ⌘\：いま前にあるウィンドウだけ、AI モード（タブが左に縦に並ぶ）と通常モードを切り替える（ほかのウィンドウはそのまま）
    @objc func toggleAgentMode(_ sender: Any?) {
        guard let w = keyTermWindow else { return }
        w.setAgentMode(!w.agentMode)
        if w.agentMode { askHooksIfNeeded() }
    }

    /// 初めて AI モードにしたとき、AI の設定に hooks を足してよいか一度だけ聞く
    private func askHooksIfNeeded() {
        guard AgentHooks.consent == nil, let w = keyTermWindow ?? windows.first, w.window.isVisible else { return }
        let a = NSAlert()
        a.messageText = "Let Terminail see what your AI agents are doing?"
        a.informativeText = """
            Terminail can add small hooks to Claude Code, Codex, Antigravity CLI and OpenCode, \
            so it knows right away when one is thinking, done, or needs your OK.

            Your other settings stay as they are, and a backup is saved next to each file. \
            Without hooks, Terminail guesses from what is on the screen.
            """
        a.addButton(withTitle: "Add Hooks")
        a.addButton(withTitle: "Not Now")
        a.beginSheetModal(for: w.window) { r in
            let yes = r == .alertFirstButtonReturn
            AgentHooks.consent = yes ? "on" : "off"
            if yes { AgentHooks.install() }
        }
    }

    /// hooks からの知らせを、その画面があるウィンドウに渡す
    @objc private func agentHook(_ n: Notification) {
        guard let info = n.userInfo, let e = AgentHookEvent(info) else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            guard let (w, t, p) = self.hookTarget(e) else {
                // 宛て先がわからない Codex の承認は、待たせずに端末へ返す（つないで、すぐ離れる）
                if e.kind == .codex && !e.reply.isEmpty { _ = HookReply.Line(e.reply, shell: 0, server: true, update: { _, _ in }) }
                return
            }
            w.deliverHook(e, t, p)
        }
    }

    /// 会話の ID → その会話の AI が動いている画面の目印
    private var hookSessions: [String: String] = [:]

    /// hooks の知らせの宛て先。知らせについてくる画面の目印（TERMINAIL_PANE）は、そのまま信じない：
    /// Codex は裏で動く app-server が hooks を呼ぶので、そのサーバーを最初に起動した画面の目印が、ほかの画面の知らせにもつく。
    /// その AI が前面で動いている画面だけを候補にして、確かな順に決める
    private func hookTarget(_ e: AgentHookEvent) -> (TermWindow, Tab, Pane)? {
        let all = windows.flatMap { w in w.panes(running: e.kind).map { (w, $0.0, $0.1) } }
        guard !all.isEmpty else { return nil }
        func bind(_ hit: (TermWindow, Tab, Pane)) -> (TermWindow, Tab, Pane) {
            guard !e.session.isEmpty else { return hit }
            let id = hit.2.view.paneID
            hookSessions = hookSessions.filter { $0.value != id }     // その画面の前の会話は忘れる（/new など）
            hookSessions[e.session] = id
            return hit
        }
        // 1. hooks を呼んだプロセスの端末が、その画面（AI の画面から直接呼ばれた。いちばん確か）
        if !e.tty.isEmpty, let hit = all.first(where: { $0.2.view.pty.ttyName == e.tty }) { return bind(hit) }
        // 2. この会話の画面が、もうわかっている
        if !e.session.isEmpty, let id = hookSessions[e.session], let hit = all.first(where: { $0.2.view.paneID == id }) { return hit }
        // 3. 頼みごとを送った知らせ：直前（3秒以内）に Enter を押した画面が1つだけなら、そこ（会話の ID を覚える）
        if e.event == "UserPromptSubmit" || e.event == "PreInvocation" {
            let now = CACurrentMediaTime()
            let typed = all.filter { now - $0.2.view.lastEnter < 3 }
            if typed.count == 1 { return bind(typed[0]) }
        }
        // 4. 作業フォルダで絞る。1つだけならそこ（会話の ID を覚える）。いくつもあれば、取り違えるより捨てる
        //    （目印の画面にはしない：裏のサーバーから来た知らせの目印は、あてにならないため）
        func norm(_ path: String) -> String { URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path }
        let cwd = e.cwd.isEmpty ? nil : norm(e.cwd)
        let inCwd = cwd.map { c in all.filter { $0.2.view.pty.currentDirectory.map(norm) == c } } ?? all
        return inCwd.count == 1 ? bind(inCwd[0]) : nil
    }

    /// 知らせのカードの見出し（タブのアイコン・プロジェクトの名前）と、テーマに合わせた明るさ
    private func notice(_ w: TermWindow, _ t: Tab, _ p: Pane?) -> Notice {
        var n = Notice()
        n.tabIcon = w.iconText(t)
        n.tabColor = w.tabColor(t)
        let pane = p ?? t.panes[max(0, min(t.focus, t.panes.count - 1))]
        if let dir = pane.view.pty.currentDirectory {
            n.project = dir == NSHomeDirectory() ? "~" : (dir as NSString).lastPathComponent
        }
        if n.project.isEmpty { n.project = t.name }
        let bg = Colors(config).background.usingColorSpace(.sRGB) ?? .black
        n.dark = 0.299 * bg.redComponent + 0.587 * bg.greenComponent + 0.114 * bg.blueComponent < 0.5
        return n
    }

    /// 承認待ち・質問のカード。承認なら何をしようとしているかと Deny / Approve、質問なら質問の文と Open Terminail
    private func approvalNotice(_ w: TermWindow, _ t: Tab, _ p: Pane, _ a: AgentState) -> (Notice, (Int) -> Void) {
        var n = notice(w, t, p)
        n.badge = a.kind.title
        n.badgeColor = AgentStatus.approval.color(Colors(config).palette)
        let key = p.view.paneID
        if a.asking {
            // 質問は、選択肢やプレビューを AI の画面で見て答えてもらう
            n.title = a.request.isEmpty ? "Has a question for you" : a.request
            n.subtitle = "Answer in the tab"
            n.choices = [Notice.Choice(label: "Open Terminail")]
            return (n, { [weak self, weak w, weak t] _ in
                guard let w, let t else { return }
                self?.focus(w, t, pane: key)
            })
        }
        if !a.requestTool.isEmpty {
            n.title = "Wants to use \(a.requestTool)"
            n.subtitle = a.requestNote
            n.detailLabel = a.requestTool
            n.detail = a.requestDetail.isEmpty ? a.request : a.requestFull
        } else {
            n.title = "Needs your OK"
            n.detail = a.request
        }
        // 中身が長すぎて全部は届いていないとき・ボタンで答えてよい要求でないときは、タブで見て答えてもらう
        let long = a.requestCut
        if long || !a.direct {
            n.subtitle = [n.subtitle, long ? "Too long to show here. Check it in the tab" : "Answer in the tab"].filter { !$0.isEmpty }.joined(separator: "\n")
            n.choices = [Notice.Choice(label: "Open Terminail")]
            return (n, { [weak self, weak w, weak t] _ in
                guard let w, let t else { return }
                self?.focus(w, t, pane: key)
            })
        }
        // 押したときに、まだこの要求が待っていれば答える（ちがえば、その画面を開く）
        let request = a.requestID
        n.choices = [Notice.Choice(label: "Deny", tone: .deny), Notice.Choice(label: "Approve", tone: .approve, afterReading: true)]
        return (n, { [weak self] i in self?.answer(key, request, yes: i == 1) })
    }

    /// いままさにそのタブを見ているか（Terminail が前でも、別のタブを見ているなら知らせる）
    private func looking(_ w: TermWindow, _ t: Tab) -> Bool {
        NSApp.isActive && w.window.isKeyWindow && w.window.isVisible && w.isShowing(t)
    }

    private func showApproval(_ w: TermWindow, _ t: Tab, _ p: Pane, _ a: AgentState) {
        let (n, answer) = approvalNotice(w, t, p, a)
        let key = p.view.paneID
        // 答えずに閉じたら、端末の承認画面に任せる
        let close: () -> Void = { [weak w, weak p] in if let p { w?.letGo(p) } }
        toaster.show(n, near: w.window, key: key, onChoice: answer, onClose: close) { [weak self, weak w, weak t] in
            guard let w, let t else { return }
            self?.focus(w, t, pane: key)
        }
    }

    /// AI の様子が変わった：承認待ち・質問はカード（ボタンつき）、完了・エラーは知らせる設定ならカード
    private func agentStatus(_ w: TermWindow, _ t: Tab, _ p: Pane, _ s: AgentStatus) {
        let key = p.view.paneID
        if s != .approval {
            toaster.dismiss(key: key)
            removeSystemApproval(key)
        }
        updateAgentBadge()
        guard let a = p.agent else { return }
        // いままさにそのタブを見ているなら、知らせない（Codex は、端末の承認画面で答えてもらう）
        if s == .approval && a.kind == .codex && (looking(w, t) || !config.strings("notify.approval").contains("toast")) {
            w.letGo(p)
            toaster.dismiss(key: key)
        }
        guard !looking(w, t) else { return }
        let c = Colors(config)
        var n = notice(w, t, p)
        n.badge = a.kind.title
        n.badgeColor = s.color(c.palette)
        let open: () -> Void = { [weak self, weak w, weak t] in
            guard let w, let t else { return }
            self?.focus(w, t, pane: key)
        }
        switch s {
        case .approval:
            // 少しだけ待ってから知らせる（すぐに自動で通った承認や、画面の一瞬の見えかたで、知らせが出ては消えないように。
            // 待っているあいだに届いた中身もいっしょに出せる）。出したあとに中身が替われば、同じカードを置きかえる
            let styles = Set(config.strings("notify.approval"))
            let request = a.requestID
            let shown = toaster.showing(key: key) || postedApproval[key]?.first == String(request)
            DispatchQueue.main.asyncAfter(deadline: .now() + (shown ? 0 : 0.8)) { [weak self, weak w, weak t, weak p] in
                guard let self, let w, let t, let p, let a = p.agent, a.status == .approval, a.requestID == request, !a.answered,
                      !self.looking(w, t) else { return }
                if styles.contains("system") { self.systemApproval(w, t, p, a) }
                if styles.contains("toast") { self.showApproval(w, t, p, a) }
            }
        case .error where Set(config.strings("notify.style")).contains("toast"):
            n.title = "Stopped \(s.face)"
            n.subtitle = a.doing
            toaster.show(n, near: w.window, key: key, onClick: open)
        case .done where Set(config.strings("notify.style")).contains("toast"):
            n.title = "Done \(s.face)"
            n.subtitle = a.prompt.isEmpty ? "" : "“" + a.prompt + "”"
            toaster.show(n, near: w.window, key: key, onClick: open)
        default:
            break
        }
    }

    /// 画面が閉じた：その画面の知らせ（カード・macOS の通知）を消して、その画面の会話も忘れる
    private func panesGone(_ ids: [String]) {
        for id in ids {
            toaster.dismiss(key: id)
            removeSystemApproval(id)
        }
        let gone = Set(ids)
        hookSessions = hookSessions.filter { !gone.contains($0.value) }
        updateAgentBadge()
    }

    /// 裏にいるあいだ、Dock のアイコンに承認待ちの数を出す
    private func updateAgentBadge() {
        guard !NSApp.isActive else { return }
        let n = windows.reduce(0) { $0 + $1.pendingApprovals }
        NSApp.dockTile.badgeLabel = n > 0 ? "\(n)" : (badgeCount > 0 ? "\(badgeCount)" : nil)
    }

    /// ⌘Q：AI が動いていれば、止めてよいか確かめる
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let n = windows.reduce(0) { $0 + $1.runningAgents }
        guard n > 0 else { return .terminateNow }
        let a = NSAlert()
        a.messageText = "Quit Terminail?"
        a.informativeText = n == 1 ? "An AI agent is still running. Quitting stops it."
                                   : "\(n) AI agents are still running. Quitting stops them."
        a.addButton(withTitle: "Quit")
        a.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        return a.runModal() == .alertFirstButtonReturn ? .terminateNow : .terminateCancel
    }

    // MARK: - ウィンドウを作る

    private func makeWindow() -> TermWindow {
        let w = TermWindow(config: config)
        w.apply(config)
        w.onBell = { [weak self] w in self?.bell(w) }
        w.onEnter = { [weak self] w, r in self?.enterBurst(w, r) }
        w.onType = { [weak self] w, r in self?.typeTrail(w, r) }
        w.onDelete = { [weak self] w, r in self?.deleteSuck(w, r) }
        w.onTransition = { [weak self] w, t in self?.transition(w, t) }
        w.onClosed = { [weak self] w in self?.windowClosed(w) }
        w.onCommandFinished = { [weak self] w, t, cmd, took in self?.commandFinished(w, t, cmd, took) }
        w.onAgentStatus = { [weak self] w, t, p, s in self?.agentStatus(w, t, p, s) }
        w.onPanesGone = { [weak self] ids in self?.panesGone(ids) }
        w.setAgentMode(config.bool("agent.mode"))     // 新しいウィンドウは、設定のモードで始める
        return w
    }

    /// ⌘N：新しいウィンドウ。前にあるウィンドウから少しずらして置く（なければマウスのある画面の真ん中）
    @objc func newWindow() {
        let w = makeWindow()
        if let key = NSApp.keyWindow, key.isVisible, windows.contains(where: { $0.window === key }) {
            w.window.setFrameOrigin(NSPoint(x: key.frame.minX + 28, y: key.frame.minY - 28))
        } else {
            centerOnMouseScreen(w.window)
        }
        windows.append(w)
        w.startShell()
        appear(w)
    }

    /// ⌘T：いまのウィンドウに新しいタブ（ウィンドウがなければ新しいウィンドウ）
    @objc func newTab() {
        if let w = keyTermWindow { w.newTab() } else { newWindow() }
    }

    /// ⌘] / ⌘[ で画面とタブの切り替え、⌘W で画面分割、⌘+ / ⌘- / ⌘0 で文字サイズ、⌘K で履歴を消す（メニューには出さない）
    private func watchTabKeys() {
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            guard let self,
                  e.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.capsLock, .numericPad, .function, .shift]) == .command,
                  let w = self.keyTermWindow else { return e }
            switch e.charactersIgnoringModifiers {
            case "]": w.selectNext(); return nil
            case "[": w.selectPrevious(); return nil
            case "w": w.splitOrFlip(); return nil
            case "=", "+", ";": w.zoom(1); return nil
            case "-": w.zoom(-1); return nil
            case "0": w.zoom(0); return nil
            case "k": w.clearScrollback(); return nil
            case "l":                       // のぞき見は AI モードのときだけ
                guard w.agentMode else { return e }
                w.togglePeek(); return nil
            case "\\", "¥": self.toggleAgentMode(nil); return nil   // 日本語キーボードの ¥ キーでも
            default: return e
            }
        }
    }

    private var keyTermWindow: TermWindow? {
        let key = NSApp.keyWindow ?? NSApp.mainWindow
        return windows.first { $0.window === key }
    }

    /// 赤ボタン・最後のタブで exit：最後のウィンドウだったらアプリも終わる
    private func windowClosed(_ w: TermWindow) {
        windows.removeAll { $0 === w }
        hidden.removeAll { $0 === w }
        guard windows.isEmpty else { return }
        // 最後のウィンドウ：消えていく演出が動いていれば、見届けてから終わる
        if fx.isBusy {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { NSApp.terminate(nil) }
        } else {
            NSApp.terminate(nil)
        }
    }

    private func applyConfig() {
        for w in windows { w.apply(config) }
    }

    /// キラキラに使う色：カーソル色＋テーマのピンク・青・水色
    private var sparkleColors: [CGColor] {
        let c = Colors(config)
        return [c.cursor.cgColor, c.palette[5].cgColor, c.palette[4].cgColor, c.palette[6].cgColor]
    }

    // MARK: - 設定ファイルの変更を見張って自動で再読み込み

    /// 設定ファイルを見張る。
    /// ・フォルダ：エディタが別ファイルに書いて置き換える保存方法（多くのエディタ）に気づける
    /// ・ファイル本体：その場で上書きする保存方法に気づける。置き換えられたら見張り直す
    private func watchConfig() {
        lastConfigText = (try? String(contentsOfFile: Config.path, encoding: .utf8)) ?? ""
        let fd = open(Config.dir, O_EVTONLY)
        guard fd >= 0 else { return }
        let src = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: .write, queue: .main)
        src.setEventHandler { [weak self] in
            self?.scheduleConfigCheck()
            self?.watchConfigFile()      // 置き換えられたファイルを見張り直す
        }
        src.setCancelHandler { close(fd) }
        src.resume()
        configWatch = src
        watchConfigFile()
    }

    private func watchConfigFile() {
        configFileWatch?.cancel()
        configFileWatch = nil
        let fd = open(Config.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let src = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd,
                                                            eventMask: [.write, .extend, .delete, .rename], queue: .main)
        src.setEventHandler { [weak self, weak src] in
            guard let self else { return }
            self.scheduleConfigCheck()
            if let e = src?.data, e.contains(.delete) || e.contains(.rename) {
                // ファイルが置き換えられた：少し待ってから新しいファイルを見張り直す
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in self?.watchConfigFile() }
            }
        }
        src.setCancelHandler { close(fd) }
        src.resume()
        configFileWatch = src
    }

    /// 少し待ってから読み直す（保存は何回かに分かれて届くので、まとめて1回にする）。中身が変わったときだけ反映
    private func scheduleConfigCheck() {
        reloadWork?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let text = (try? String(contentsOfFile: Config.path, encoding: .utf8)) ?? ""
            if text != self.lastConfigText {
                self.lastConfigText = text
                self.reloadConfig()
            }
        }
        reloadWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: w)
    }

    // MARK: - 出し入れ（ホットキー）

    /// Dock や Finder から開いたとき：隠れていれば出す、出ていれば前に持ってくる
    @objc func openTerminal() {
        if windows.contains(where: { $0.window.isVisible }) {
            NSApp.activate(ignoringOtherApps: true)
            (keyTermWindow ?? windows.last(where: { $0.window.isVisible }))?.window.makeKeyAndOrderFront(nil)
        } else {
            showAll()
        }
    }

    /// ホットキー：前に出ていれば全部しまう。しまってあれば全部出す
    @objc func toggle() {
        if fx.isSummoning || hiding { return }
        let shown = windows.filter { $0.window.isVisible && !$0.window.isMiniaturized }
        if NSApp.isActive && !shown.isEmpty && keyTermWindow != nil {
            hideAll()
        } else if !shown.isEmpty {
            NSApp.activate(ignoringOtherApps: true)
            (keyTermWindow ?? shown.last)?.window.makeKeyAndOrderFront(nil)
        } else {
            showAll()
        }
    }

    /// しまってあったウィンドウを全部出す（1枚もなければ新しく開く）
    private func showAll() {
        guard !fx.isSummoning, !hiding else { return }
        var list = hidden.filter { w in windows.contains { $0 === w } }
        hidden = []
        if list.isEmpty { list = windows.filter { !$0.window.isVisible && !$0.window.isMiniaturized } }
        if list.isEmpty, let mini = windows.last(where: { $0.window.isMiniaturized }) {
            NSApp.activate(ignoringOtherApps: true)
            mini.window.deminiaturize(nil)
            return
        }
        if list.isEmpty && windows.isEmpty { newWindow(); return }
        lastKind = pickKind()
        for w in list {
            if !NSScreen.screens.contains(where: { $0.visibleFrame.intersects(w.window.frame) }) {
                centerOnMouseScreen(w.window)
            }
            appear(w, kind: lastKind)
        }
    }

    /// 出現アニメつきで前に出す（最後に出したものがキーになる）
    private func appear(_ w: TermWindow, kind: SummonKind? = nil) {
        let k = kind ?? pickKind()
        lastKind = k
        let anim = SummonFX(kind: k, showing: true, window: w.window, box: w.box,
                            colors: sparkleColors, speed: max(0.1, min(10, config.double("summon.speed"))), blur: w.blurRadius,
                            setBlur: { [weak w] r in w?.setBlur(r) }) {}
        NSApp.activate(ignoringOtherApps: true)
        w.window.makeKeyAndOrderFront(nil)
        w.window.makeFirstResponder(w.termView)
        fx.add(anim, near: w.window)
    }

    /// 出ているウィンドウを全部しまって、前のアプリに戻る
    @objc func hideAll() {
        let shown = windows.filter { $0.window.isVisible && !$0.window.isMiniaturized }
        guard !shown.isEmpty, !fx.isSummoning, !hiding else { return }
        hiding = true
        hidden = shown
        // 演出の終わりの知らせが届かなくても、しまう操作ができなくならないように
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in self?.hiding = false }
        var left = shown.count
        for w in shown {
            let anim = SummonFX(kind: lastKind, showing: false, window: w.window, box: w.box,
                                colors: sparkleColors, speed: max(0.1, min(10, config.double("summon.speed"))), blur: w.blurRadius,
                                setBlur: { [weak w] r in w?.setBlur(r) }) { [weak self, weak w] in
                w?.window.orderOut(nil)
                left -= 1
                if left == 0 {
                    self?.hiding = false
                    NSApp.hide(nil)
                }
            }
            fx.add(anim, near: w.window)
        }
    }

    /// マウスがある画面の真ん中（少し上）に置く
    private func centerOnMouseScreen(_ win: NSWindow) {
        let mouse = NSEvent.mouseLocation
        guard let scr = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main else { win.center(); return }
        let vf = scr.visibleFrame
        let s = win.frame.size
        win.setFrameOrigin(NSPoint(x: vf.midX - s.width / 2, y: vf.midY - s.height / 2 + vf.height * 0.06))
    }

    /// random のときは random_pool の中から（直前と同じのは避ける）
    private func pickKind() -> SummonKind {
        let name = config.string("summon.animation")
        if name != "random", let k = SummonKind(rawValue: name) { return k }
        var pool = config.strings("summon.random_pool").compactMap { SummonKind(rawValue: $0) }
        if pool.isEmpty { pool = SummonKind.allCases }
        if pool.count > 1 { pool.removeAll { $0 == lastKind } }
        return pool.randomElement() ?? .fade
    }

    // MARK: - 遊び心（どのウィンドウでも）

    private func bell(_ w: TermWindow) {
        if config.bool("fx.bell_sound") { NSSound.beep() }
        guard config.bool("fx.bell_shake"), w.window.isVisible, !fx.isSummoning, !fx.isShaking else { return }
        fx.add(ShakeFX(window: w.window), near: w.window)
    }

    /// エンター：カーソル位置からキラキラが多めにはじける
    private func enterBurst(_ w: TermWindow, _ r: NSRect) {
        guard config.bool("fx.enter_burst"), w.window.isVisible, !fx.isSummoning else { return }
        let n = max(0, min(80, config.int("fx.enter_sparkles", 0, 80)))
        let accent = w.accent.cgColor
        let white = w.sparklesTinted ? accent : CGColor(gray: 1, alpha: 1)
        guard n > 0 else { return }
        fx.add(BurstFX(at: CGPoint(x: r.midX, y: r.midY), count: n, main: accent, sub: white), near: w.window)
    }

    /// 文字を消したとき：まわりのキラキラが、消えた文字に吸い込まれていく
    private func deleteSuck(_ w: TermWindow, _ r: NSRect) {
        guard config.bool("fx.delete_sparkles"), w.window.isVisible, !fx.isSummoning else { return }
        let c = w.accent.cgColor
        let center = CGPoint(x: r.midX, y: r.midY)
        let n = max(0, min(40, config.int("fx.delete_sparkle_count", 0, 40)))
        for i in 0..<n {
            fx.add(SuckFX(into: center, color: i % 3 == 0 && !w.sparklesTinted ? CGColor(gray: 1, alpha: 1) : c), near: w.window)
        }
    }

    /// 画面分割・タブの開け閉めの演出
    private func transition(_ w: TermWindow, _ t: PaneTransition) {
        guard w.window.isVisible, !fx.isSummoning else { return }
        let accent = w.accent.cgColor
        let white = w.sparklesTinted ? accent : CGColor(gray: 1, alpha: 1)
        switch t {
        case let .beam(a, b):
            fx.add(SplitBeamFX(from: a, to: b, color: accent), near: w.window)
        case let .poof(img, r):
            fx.add(PoofFX(image: img, rect: r), near: w.window)
            for i in 0..<14 {   // 消えていく画面のあちこちから、キラキラがこぼれる
                let pt = CGPoint(x: CGFloat.random(in: r.minX...r.maxX), y: CGFloat.random(in: r.minY...r.maxY))
                fx.add(SparkFX(at: pt, color: i % 3 == 0 ? white : accent, burst: true), near: w.window)
            }
        case let .sparkle(r, n, tint):
            guard n > 0 else { return }
            fx.add(BurstFX(at: CGPoint(x: r.midX, y: r.midY), count: n, main: tint?.cgColor ?? accent, sub: white), near: w.window)
        }
    }

    private func typeTrail(_ w: TermWindow, _ r: NSRect) {
        guard config.bool("fx.cursor_trail"), w.window.isVisible, !fx.isSummoning else { return }
        let c = w.accent.cgColor
        let pt = CGPoint(x: r.midX, y: r.minY + r.height * 0.3)
        let n = max(0, min(20, config.int("fx.trail_sparkles", 0, 20)))
        for i in 0..<n {
            fx.add(SparkFX(at: pt, color: i % 2 == 0 || w.sparklesTinted ? c : CGColor(gray: 1, alpha: 1)), near: w.window)
        }
    }

    // MARK: - ホットキー（Carbon。アクセシビリティ権限いらず）

    private func registerHotKey() {
        if let r = hotKeyRef { _ = UnregisterEventHotKey(r); hotKeyRef = nil }
        guard let hk = parseHotKey(config.string("hotkey.key")) else {
            NSLog("Terminail: could not parse hotkey")
            return
        }
        if !handlerInstalled {
            var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            _ = InstallEventHandler(GetApplicationEventTarget(), { _, _, _ -> OSStatus in
                NotificationCenter.default.post(name: .terminailToggle, object: nil)
                return noErr
            }, 1, &spec, nil, nil)
            handlerInstalled = true
        }
        let id = EventHotKeyID(signature: OSType(0x4C59_4C41), id: 1)   // 'LYLA'
        _ = RegisterEventHotKey(hk.code, hk.mods, id, GetApplicationEventTarget(), 0, &hotKeyRef)
    }

    private func parseHotKey(_ s: String) -> (code: UInt32, mods: UInt32)? {
        var mods: UInt32 = 0
        var code: UInt32?
        for part in s.lowercased().split(separator: "+").map({ $0.trimmingCharacters(in: .whitespaces) }) {
            switch part {
            case "cmd", "command": mods |= UInt32(cmdKey)
            case "opt", "option", "alt": mods |= UInt32(optionKey)
            case "ctrl", "control": mods |= UInt32(controlKey)
            case "shift": mods |= UInt32(shiftKey)
            default: if let k = Self.keyCodes[part] { code = UInt32(k) }
            }
        }
        guard let c = code else { return nil }
        return (c, mods)
    }

    private static let keyCodes: [String: Int] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11,
        "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21,
        "6": 22, "5": 23, "=": 24, "9": 25, "7": 26, "-": 27, "8": 28, "0": 29, "]": 30, "o": 31,
        "u": 32, "[": 33, "i": 34, "p": 35, "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42,
        ",": 43, "/": 44, "n": 45, "m": 46, ".": 47, "`": 50,
        "space": 49, "return": 36, "enter": 36, "tab": 48, "escape": 53, "esc": 53,
        "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97, "f7": 98, "f8": 100,
        "f9": 101, "f10": 109, "f11": 103, "f12": 111,
    ]

    // MARK: - メニュー

    private func menuItem(_ title: String, _ action: Selector, _ key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        return item
    }

    private let fixedWindowItems = 3

    /// Window メニューを開くたびに、今のウィンドウの一覧で作り直す
    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === windowsMenu else { return }
        // 先頭の固定の項目はそのまま（⌘N / ⌘T などが効くように）、その下の一覧だけ作り直す
        while menu.items.count > fixedWindowItems { menu.removeItem(at: fixedWindowItems) }
        // 出ているウィンドウを開いた順に並べて、Terminail 1, 2, … と詰めて番号を振る（途中を閉じたら振り直し）
        let open = windows.filter { $0.window.isVisible }.sorted { $0.seq < $1.seq }
        guard !open.isEmpty else { return }
        menu.addItem(.separator())
        let sparkle = NSImage(systemSymbolName: "sparkle", accessibilityDescription: "Active")
        for (i, w) in open.enumerated() {
            w.window.title = "Terminail \(i + 1)"
            let item = NSMenuItem(title: w.window.title, action: #selector(focusWindow(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = w
            item.onStateImage = sparkle
            item.state = w.window.isKeyWindow || (NSApp.keyWindow == nil && w.window.isMainWindow) ? .on : .off
            menu.addItem(item)
        }
    }

    @objc func focusWindow(_ sender: NSMenuItem) {
        guard let w = sender.representedObject as? TermWindow else { return }
        NSApp.activate(ignoringOtherApps: true)
        w.window.makeKeyAndOrderFront(nil)
    }

    private func buildMenu() {
        let main = NSMenu()

        let appItem = NSMenuItem()
        let appMenu = NSMenu(title: "Terminail")
        appMenu.addItem(NSMenuItem(title: "About Terminail",
                                   action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: ""))
        appMenu.addItem(.separator())
        appMenu.addItem(menuItem("Settings…", #selector(openConfig), ","))
        appMenu.addItem(.separator())
        appMenu.addItem(NSMenuItem(title: "Quit Terminail", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        appItem.submenu = appMenu
        main.addItem(appItem)

        // Window：新規・タブ・閉じる・開いているウィンドウの一覧（一覧は開くたびに作り直す）
        let windowItem = NSMenuItem()
        let wm = NSMenu(title: "Window")
        wm.addItem(menuItem("New Window", #selector(newWindow), "n"))
        wm.addItem(menuItem("New Tab", #selector(newTab), "t"))
        wm.addItem(menuItem("AI Mode", #selector(toggleAgentMode), "\\"))
        wm.delegate = self
        windowItem.submenu = wm
        main.addItem(windowItem)
        windowsMenu = wm

        let editItem = NSMenuItem()
        let edit = NSMenu(title: "Edit")
        // macOS 標準の命令（入力欄でもそのまま効く）。
        // Undo / Redo / Cut / Select All はメニューには出さず、入力欄でのショートカットだけ効かせる
        func hidden(_ title: String, _ action: Selector, _ key: String) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.isHidden = true
            item.allowsKeyEquivalentWhenHidden = true
            return item
        }
        edit.addItem(hidden("Undo", Selector(("undo:")), "z"))
        edit.addItem(hidden("Redo", Selector(("redo:")), "Z"))
        edit.addItem(hidden("Cut", #selector(NSText.cut(_:)), "x"))
        edit.addItem(NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c"))
        edit.addItem(NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v"))
        edit.addItem(hidden("Select All", #selector(NSText.selectAll(_:)), "a"))
        edit.addItem(.separator())
        edit.addItem(menuItem("Find…", #selector(find), "f"))
        edit.addItem(.separator())
        edit.addItem(menuItem("New Log…", #selector(newLog)))
        edit.addItem(menuItem("Stop Log", #selector(stopLog)))
        editItem.submenu = edit
        main.addItem(editItem)

        NSApp.mainMenu = main
    }

    @objc func openConfig() {
        let url = URL(fileURLWithPath: Config.path)
        if NSWorkspace.shared.urlForApplication(toOpen: url) != nil {
            NSWorkspace.shared.open(url)
        } else {
            NSWorkspace.shared.open([url], withApplicationAt: URL(fileURLWithPath: "/System/Applications/TextEdit.app"),
                                    configuration: NSWorkspace.OpenConfiguration())
        }
    }

    private func reloadConfig() {
        config = Config.load()
        TerminalView.forgetMissingFonts()
        applyConfig()
        registerHotKey()
        updateSecureInput()
    }
}

// hooks から `Terminail --hook …` として呼ばれたときは、知らせを送ってすぐ終わる（ウィンドウは出さない）
if let code = HookCLI.run(CommandLine.arguments) { exit(code) }

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
