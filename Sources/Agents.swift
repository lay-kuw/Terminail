import AppKit
import CoreText

// MARK: - AI エージェント
//
// タブの中で Claude Code・Codex・Antigravity CLI・OpenCode が動いていたら見分けて、
// 「考え中」「承認待ち」などの様子を、hooks と画面の文字から読み取る。

/// 対応している AI
enum AgentKind: String, CaseIterable {
    case claude, codex, antigravity, opencode

    var title: String {
        switch self {
        case .claude: return "Claude"
        case .codex: return "Codex"
        case .antigravity: return "Antigravity"
        case .opencode: return "OpenCode"
        }
    }

    /// バッジの色（テーマに関係なく見分けやすいパステル）
    var badgeColor: NSColor {
        switch self {
        case .claude: return NSColor(srgbRed: 1.00, green: 0.77, blue: 0.64, alpha: 1)   // ピーチ
        case .codex: return NSColor(srgbRed: 0.83, green: 0.75, blue: 1.00, alpha: 1)    // ラベンダー
        case .antigravity: return NSColor(srgbRed: 0.66, green: 0.90, blue: 1.00, alpha: 1)   // 水色
        case .opencode: return NSColor(srgbRed: 1.00, green: 0.92, blue: 0.62, alpha: 1)      // レモン
        }
    }

    /// 前面のプロセスの名前と引数から見分ける。node で動くものは、引数のスクリプトの名前で見分ける
    static func detect(name: String, args: [String]) -> AgentKind? {
        let head = Array(args.prefix(3))
        let bases = ([name] + head).map { ($0 as NSString).lastPathComponent.lowercased() }
        let full = head.map { $0.lowercased() }
        func named(_ s: String) -> Bool { bases.contains(s) }
        func inPath(_ s: String) -> Bool { full.contains { $0.contains(s) } }
        if named("claude") || inPath("claude-code") { return .claude }
        if named("codex") || inPath("@openai/codex") { return .codex }
        if named("agy") || named("antigravity") || inPath("antigravity") { return .antigravity }
        if named("opencode") || inPath("opencode-ai") { return .opencode }
        return nil
    }
}

/// AI の様子
enum AgentStatus {
    case thinking, approval, waiting, done, error

    var label: String {
        switch self {
        case .thinking: return "Thinking"
        case .approval: return "Needs you"
        case .waiting: return "Your turn"
        case .done: return "Done"
        case .error: return "Error"
        }
    }

    var face: String {
        switch self {
        case .thinking: return "(•ᴗ•)…"
        case .approval: return "(・ω・)?"
        case .waiting: return "(•ᴗ•)ノ"
        case .done: return "(˶ᵔᵕᵔ˶)✧"
        case .error: return "(；ﾟдﾟ)"
        }
    }

    /// テーマの色から（青・黄・水色・緑・赤）
    func color(_ p: [NSColor]) -> NSColor {
        guard p.count >= 8 else { return .white }
        switch self {
        case .thinking: return p[4]
        case .approval: return p[5].blended(withFraction: 0.4, of: .white) ?? p[5]   // 薄い紫
        case .waiting: return p[6]
        case .done: return p[2]
        case .error: return p[1]
        }
    }

    /// 急ぐ順（大きいほど急ぐ）。タブにひとつだけ印を出すときに使う
    var urgency: Int {
        switch self {
        case .approval: return 5
        case .error: return 4
        case .thinking: return 3
        case .waiting: return 2
        case .done: return 1
        }
    }
}

/// 画面1つぶんの AI の様子
final class AgentState {
    let kind: AgentKind
    private(set) var status: AgentStatus = .waiting
    private(set) var since = CACurrentMediaTime()
    /// 今回の頼みごとで考えていた時間の合計（承認待ちなど、AI が止まっていた時間は数えない）
    private(set) var thought: Double = 0
    var doing = ""          // いまやっていること（「Edit login.ts」など）
    var request = "" {      // 承認待ちのときの中身
        didSet { requestTool = ""; requestDetail = ""; requestNote = ""; requestChange = ""; requestPlace = ""; requestCut = false }
    }
    /// 承認待ちの要求の番号。承認待ちになるたび・別の要求に替わるたびに増える
    /// （前の要求の通知のボタンが、あとの要求に答えてしまわないように）。
    /// 番号はアプリ全体で通し（同じ画面で AI を起動し直しても、前の番号と重ならない）
    private(set) var requestID = 0
    private static var lastRequest = 0
    func newRequest() {
        Self.lastRequest += 1
        requestID = Self.lastRequest
    }
    /// 承認待ちのコマンドが長すぎて、hooks の知らせに入りきらなかった（ボタンでは答えず、タブで見てもらう）
    var requestCut = false
    /// まだ続きがある（Antigravity の Stop が「まだ終わっていない」と言っている：サブエージェントが動いているなど）
    var more = false
    /// hooks から届いた承認待ちのくわしい中身（トーストに出す。request を変えると消える）
    var requestTool = ""
    var requestDetail = ""
    var requestNote = ""
    var requestChange = ""  // ファイルの書き換えの中身（「- 前」「+ 後」）
    var requestPlace = ""   // コマンドを動かすフォルダ
    /// 承認の中身の全部（フォルダとコマンド、またはファイルと書き換えの中身）
    var requestFull: String {
        [requestPlace.isEmpty ? "" : (kind == .codex ? "session in " : "in ") + requestPlace, requestDetail, requestChange].filter { !$0.isEmpty }.joined(separator: "\n")
    }
    /// 返事を待っている hook（中身と、つながり）。要求ごとに持ち、先頭から順に知らせに出す
    private var held: [(event: AgentHookEvent, line: HookReply.Line)] = []
    /// つながったが、まだ中身が届いていない hook
    private var joining: [HookReply.Line] = []
    /// 返事を待っている hook がある（ほかの道具の知らせでは、承認待ちを終わりにしない）
    var pending: Bool { !held.isEmpty || !joining.isEmpty }
    /// Codex は、hook が返事を待つあいだ端末に承認画面を出さない。待たせているあいだは true
    var holding: Bool { kind == .codex && pending }
    /// ボタンで答えるのをやめて、端末の承認画面に任せる
    func letGo() { held = []; joining = [] }
    /// くわしい中身が hook から届いた（ここからボタンで答えられる）。true なら、前の要求が終わって次の要求に替わった
    var onDetail: ((Bool) -> Void)?
    /// ボタンで答える前に、hook が待つのをやめた（端末で答えたなど）
    var onAnswered: (() -> Void)?
    /// 承認の中身を hooks の知らせから入れる。shell：その画面のシェル。
    /// 知らせはほかのアプリからも送れるので、ボタンで答えられるのは、答える相手から直接受け取った中身に替えてから。
    /// 先に待っている要求があれば、そちらを出したまま、後ろに並べる
    func take(_ e: AgentHookEvent, shell: pid_t) {
        if held.isEmpty {
            if status == .approval { newRequest() }      // 承認待ちのまま次の要求が来た：いつも別の要求として数える
            asking = false
            fill(e)
        }
        guard !e.reply.isEmpty, let line = HookReply.Line(e.reply, shell: shell, server: kind == .codex, update: { [weak self] in self?.heard($0, $1) }) else { return }
        joining.append(line)
    }
    private func heard(_ line: HookReply.Line, _ got: AgentHookEvent?) {
        joining.removeAll { $0 === line }
        if let got, got.kind == kind, got.event == "PermissionRequest" {
            held.append((got, line))
            if held.count == 1 { fill(got); onDetail?(false) }
        } else if let i = held.firstIndex(where: { $0.line === line }) {
            held.remove(at: i)
            if i > 0 { return }
            if next() { onDetail?(true) } else { onAnswered?() }
        }
    }
    /// 次に待っている要求があれば、それに替えて true
    func next() -> Bool {
        guard let h = held.first else { return false }
        newRequest()
        fill(h.event)
        return true
    }
    /// その道具の承認を待っていたか
    func requested(_ e: AgentHookEvent) -> Bool { !requestTool.isEmpty && e.tool == requestTool
        && e.detail.prefix(HookCLI.brief) == requestDetail.prefix(HookCLI.brief) }     // みんなに送る知らせは、途中までしか入っていない
    private func fill(_ e: AgentHookEvent) {
        request = e.what.isEmpty ? doing : e.what
        requestTool = e.tool
        requestDetail = e.detail
        requestNote = e.note
        requestChange = e.change
        requestPlace = e.place
        requestCut = e.detailCut
    }
    /// 端末で答えたばかり（hook はもう終わっていて、様子がまだ追いついていない）
    var answered: Bool { held.first.map { !$0.line.alive } ?? false }
    /// ボタン（Approve / Deny）で答えられる要求か。
    /// 要求した hook がまだ返事を待っているときだけ（端末で答えると、AI が hook を終わらせるので false になる）
    var direct: Bool { status == .approval && !asking && held.first?.line.alive == true }
    /// いまの要求に答える。届いたら true（その要求は終わり）
    func respond(_ yes: Bool) -> Bool {
        guard direct, held[0].line.send(yes) else { return false }
        held.removeFirst()
        return true
    }
    /// 知らせに出す中身（替わったら、知らせを出し直す）
    var shown: [String] {
        [String(requestID), request, requestTool, requestFull, requestNote, String(asking), String(requestCut), String(direct)]
    }
    /// 承認ではなく、AI からの質問（選択肢から選ぶもの）を待っている。トーストでは答えず、タブを開いてもらう
    var asking = false
    var prompt = ""         // 最後に頼んだこと
    var hookStatus = false  // hooks から「始まり・終わり・承認待ち」が届いている（届いていれば、そちらを正とする）
    var hookDoing = false   // hooks から「いまやっていること」が届いている
    var quiet = 0           // 画面から「考え中」が消えて何回目か（すぐに「完了」にしないため）
    var lastHook: Double = 0    // 最後に hooks から知らせが届いた時刻
    /// 起動したばかりで、まだ何も頼んでいない（「Your turn」のかわりにごあいさつ）
    private(set) var fresh = true

    init(kind: AgentKind) { self.kind = kind }

    /// 状態を変える。変わったら true
    @discardableResult
    func set(_ s: AgentStatus) -> Bool {
        guard s != status else { return false }
        fresh = false
        // 終わったら「いまやっていること」は消す（最後の作業の名前が、薄い字で残ったままにならないように）
        if s == .done || s == .waiting || s == .error { doing = ""; hookDoing = false }
        if s != .approval { asking = false; held = []; joining = [] }
        if s == .approval { newRequest() }
        if s == .done || s == .waiting || s == .error { more = false }
        let now = CACurrentMediaTime()
        if status == .thinking { thought += now - since }
        // 新しい頼みごとが始まったら数え直す（承認のあとに考えを続けるときは、そのまま足していく）
        if s == .thinking && status != .approval { thought = 0 }
        status = s
        since = now
        return true
    }

    /// 考えている時間（考え中のときだけ「2m 14s」。ほかのときは出さない）
    var timeText: String {
        guard status == .thinking else { return "" }
        let n = max(0, Int(thought + CACurrentMediaTime() - since))
        if n < 60 { return "\(n)s" }
        if n < 3600 { return "\(n / 60)m " + String(format: "%02ds", n % 60) }
        return "\(n / 3600)h " + String(format: "%02dm", (n % 3600) / 60)
    }

    /// カードに出す様子の名前
    var label: String { fresh ? "Hello World" : status.label }
    /// 様子の名前のあとに添える顔文字（起動したばかりのときと、添える一言がないとき）
    var labelFace: String { summary.isEmpty && status != .thinking ? "₍ᐢ. .ᐢ₎♡" : "" }

    /// カードに出す一言
    var summary: String {
        if fresh { return "" }
        if status == .approval { return request.isEmpty ? "Waiting for your OK" : request }
        if !doing.isEmpty { return doing }
        if !prompt.isEmpty { return "“" + prompt + "”" }
        return ""
    }
}

// MARK: - 画面の文字から推測する（hooks がないとき・承認の確認）

enum AgentScreen {
    struct Info {
        var busy = false        // 考え中・作業中（「esc to interrupt」が出ている）
        var approval = false    // 承認を待っている（「Do you want…」と「1. Yes」が出ている）
        var activity = ""       // 作業中の一言（「Pondering…」など）
        var question = ""       // 承認のたずね文
        var asking = false          // 承認ではなく、選択肢から選ぶ質問（Codex の質問・Claude Code の質問）
    }

    /// 作業中の行（「✻ Pondering… (12s · ↓ 1.2k tokens)」「Working (5s • esc to interrupt)」など）
    private static let spinner = try? NSRegularExpression(
        pattern: "^\\s*[^\\s\\w]?\\s*[A-Za-z][\\w-]*(…|\\.\\.\\.)?\\s*\\(\\s*(\\d+m\\s*)?\\d+s\\b", options: [])

    /// 承認の選択肢の行（「❯ 1. Yes」「› 1. Yes, proceed (y)」）。行の頭にあるものだけ（文章の中の「1. Yes」は数えない）
    private static let yesOption = try? NSRegularExpression(
        pattern: "^[\\s│┃|]*[❯>›]?\\s*1[.)]\\s*(yes|allow|approve|proceed)", options: [.caseInsensitive])

    /// いま選んでいる選択肢の行（「❯ 2. No」「› 1. Yes」「> 1. Yes, run command」）
    private static let pointed = try? NSRegularExpression(
        pattern: "^[\\s│┃|]*[❯>›]\\s*(\\d+)[.)]\\s", options: [])

    /// 選択肢の下に出る操作の案内（Claude Code「Esc to cancel」、Codex「Press enter to confirm or esc to cancel」、
    /// Antigravity「↑/↓ Navigate」、質問の「Enter to select」「enter to submit answer」など）
    private static func isKeyHint(_ l: String) -> Bool {
        l.contains("esc to cancel") || l.contains("enter to confirm") || l.contains("navigate")
            || l.contains("enter to select") || l.contains("enter to submit") || l.contains("submit answers")
            || (l.contains("question ") && l.contains("unanswered"))
    }

    /// 見るのは画面のいちばん下のあたりだけ（AI の入力欄・考え中の表示・承認のたずねはそこに出る）。
    /// 上のほうに残っている返事の文章に「esc to interrupt」や「permission」が書いてあっても、取り違えないように
    static let tailLines = 14

    /// 画面の下のほうから様子を読む。承認・質問は、AI が出す選択の画面の形がそろっているときだけ
    /// （たずね文・「1. Yes」・選んでいる印（❯ › >）・下の操作の案内）。返事の文章に「Press Enter to select」や
    /// 「1. Yes」が書いてあるだけでは、承認・質問にしない
    static func scan(_ lines: [String]) -> Info {
        var info = Info()
        let tail = Array(lines.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.suffix(tailLines))
        func has(_ re: NSRegularExpression?, _ raw: String) -> Bool {
            re?.firstMatch(in: raw, range: NSRange(raw.startIndex..., in: raw)) != nil
        }
        var asked = -1          // たずね文の行
        var yes = -1            // 「1. Yes」の行
        var pointer = -1        // 選んでいる印のついた選択肢の行
        var hint = -1           // 操作の案内の行
        var yn = false
        var subagents = false
        for (k, raw) in tail.enumerated() {
            let l = raw.lowercased()
            if l.contains("esc to interrupt") || l.contains("esc to cancel") || has(spinner, raw) {
                info.busy = true
                info.activity = activityText(raw)
            }
            if l.contains("esc interrupt") { info.busy = true }     // OpenCode：「⬝⬝■■ esc interrupt」
            // Antigravity：サブエージェントだけが動いているあいだは、下の行に「1 subagent(s)」と出る
            if l.contains("subagent(s)") { subagents = true }
            if l.contains("do you want") || l.contains("allow this") || l.contains("would you like to run")
                || l.contains("requires approval") || l.contains("permission") || l.contains("run this command") {
                if asked < 0 { info.question = raw.trimmingCharacters(in: CharacterSet(charactersIn: " │┃|")) }
                if asked < 0 { asked = k }
            }
            if asked >= 0 && yes < 0 && has(yesOption, raw) { yes = k }
            // OpenCode：選択肢が横に並ぶ（「Allow once   Always allow   Reject」）
            if asked >= 0 && l.contains("allow once") && l.contains("reject") { yn = true }
            if has(pointed, raw) { pointer = k }
            if isKeyHint(l) { hint = k }
            // 「(y/n)」で聞く形は、いちばん下の数行にあるときだけ
            let t = l.trimmingCharacters(in: CharacterSet(charactersIn: " │┃|"))
            if asked >= 0 && k >= tail.count - 3 && (t.hasSuffix("(y/n)") || t.hasSuffix("[y/n]")) { yn = true }
        }
        if subagents { info.busy = true }
        // 選ぶ画面：選んでいる印のついた選択肢があって、その下に操作の案内がある
        let menu = pointer >= 0 && hint > pointer
        if (asked >= 0 && yes > asked && menu) || yn { info.approval = true }
        // 選択肢から選ぶ質問（Codex の「Question 1/2」・Claude Code の質問と答えの確認）：質問の案内の行で見分ける
        if menu && !info.approval {
            func guide(_ raw: String) -> Bool {
                let l = raw.lowercased()
                return l.contains("enter to submit answer") || l.contains("enter to select") || l.contains("submit answers")
                    || (l.contains("question ") && l.contains("unanswered"))
            }
            if tail.contains(where: guide) {
                info.approval = true
                info.asking = true
                info.question = ""
                // Codex：「Question 1/1 (1 unanswered)」の次の行が質問
                if let k = tail.firstIndex(where: { $0.lowercased().contains("unanswered") }), k + 1 < tail.count {
                    info.question = tail[k + 1].trimmingCharacters(in: CharacterSet(charactersIn: " │┃|"))
                }
            }
        }
        return info
    }

    /// 「✻ Pondering… (esc to interrupt)」→「Pondering…」
    private static func activityText(_ s: String) -> String {
        var t = s
        if let r = t.range(of: "(") { t = String(t[..<r.lowerBound]) }
        if let r = t.range(of: "esc to", options: .caseInsensitive) { t = String(t[..<r.lowerBound]) }
        let start = t.firstIndex { $0.isLetter } ?? t.endIndex
        t = String(t[start...]).trimmingCharacters(in: .whitespaces)
        while let last = t.last, last == "·" || last == "•" || last == "-" {
            t.removeLast()
            t = t.trimmingCharacters(in: .whitespaces)
        }
        return String(t.prefix(60))
    }
}

// MARK: - hooks から届く知らせ

/// AI の hooks が `Terminail --hook <ai> <event>` を呼ぶと、その Terminail が動いているアプリにこれを送る
struct AgentHookEvent {
    static let name = Notification.Name("io.github.lay-kuw.terminail.hook")

    let pane: String
    let kind: AgentKind
    let event: String
    let tool: String
    let detail: String
    let prompt: String
    let message: String
    let type: String
    /// Antigravity の Stop：false なら、まだ続きがある
    let idle: String
    /// AI が作業しているフォルダ（宛て先の画面が見つからないとき、これで探す）
    let cwd: String
    /// 会話の ID（一度宛て先がわかったら、同じ会話の知らせは同じ画面へ）
    let session: String
    /// hooks を呼んだプロセスの端末（「ttys005」）。AI の画面から呼ばれていればその画面、裏のサーバーからなら空
    let tty: String
    /// SubagentStart：呼んだサブエージェントの種類
    let agentType: String
    /// PreCompact / PostCompact：manual（/compact）か auto か
    let trigger: String
    /// 止まった理由（Antigravity の Stop：NO_TOOL_CALL / ERROR / USER_CANCELED など）
    let reason: String
    /// エラーの中身（Claude Code の StopFailure、Antigravity の Stop）
    let error: String
    /// 道具の使いみちの説明（Claude Code の Bash の description など。承認のトーストに出す）
    let note: String
    /// AskUserQuestion の最初の質問の文
    let question: String
    /// 承認待ちのコマンドなどが長すぎて、途中までしか入っていない
    let detailCut: Bool
    /// ファイルの書き換えの中身
    let change: String
    /// コマンドを動かすフォルダ（承認で見せる）
    let place: String
    /// この要求に答える口（HookReply）の目印。答えられない要求なら空
    let reply: String

    init?(_ info: [AnyHashable: Any]) {
        func s(_ k: String) -> String { info[k] as? String ?? "" }
        guard !s("pane").isEmpty, let k = AgentKind(rawValue: s("agent")) else { return nil }
        pane = s("pane")
        kind = k
        event = s("event")
        tool = s("tool")
        detail = s("detail")
        prompt = s("prompt")
        message = s("message")
        type = s("type")
        idle = s("idle")
        cwd = s("cwd")
        session = s("session")
        tty = s("tty")
        agentType = s("agentType")
        trigger = s("trigger")
        reason = s("reason")
        note = s("note")
        question = s("question")
        error = s("error")
        detailCut = s("detailCut") == "1"
        change = s("change")
        place = s("place")
        reply = s("reply")
    }

    /// 道具と中身を短く（「Edit login.ts」など）
    var what: String {
        tool.isEmpty ? Self.short(detail) : (detail.isEmpty ? tool : tool + " " + Self.short(detail))
    }

    /// 「/Users/me/app/src/login.ts」→「login.ts」、長いコマンドは短く
    static func short(_ s: String) -> String {
        let one = s.prefix(HookCLI.brief).replacingOccurrences(of: "\n", with: " ")
        if !one.contains(" "), one.contains("/") { return (one as NSString).lastPathComponent }
        return String(one.prefix(80))
    }
}

/// コマンドラインとして呼ばれたとき（hooks から）。ふつうに起動したときは nil を返す
enum HookCLI {
    /// みんなに送る知らせに入れる長さ（文字）
    static let brief = 600
    /// 承認のカードで全部見せる長さ（バイト）。これより長ければ、タブで見てもらう
    static let most = 40_000

    static func run(_ args: [String]) -> Int32? {
        guard args.count >= 2 else { return nil }
        switch args[1] {
        case "--hook":
            if args.count >= 4, let kind = AgentKind(rawValue: args[2]) { forward(kind, args[3]) }
            return 0      // 何があっても AI の邪魔はしない（何も出力せず、成功で終わる）
        case "--uninstall-hooks":
            AgentHooks.uninstall()
            return 0
        default:
            return nil
        }
    }

    private static func forward(_ kind: AgentKind, _ event: String) {
        guard let pane = ProcessInfo.processInfo.environment["TERMINAIL_PANE"], !pane.isEmpty else { return }
        let json = (try? JSONSerialization.jsonObject(with: readInput())) as? [String: Any] ?? [:]
        func str(_ v: Any?) -> String { v as? String ?? "" }
        // Claude Code・Codex は tool_name / tool_input、Antigravity は toolCall の name / args
        let call = json["toolCall"] as? [String: Any] ?? [:]
        let input = json["tool_input"] as? [String: Any] ?? call["args"] as? [String: Any] ?? [:]
        var lower: [String: Any] = [:]
        for (k, v) in input { lower[k.lowercased()] = v }
        let keys = ["command", "commandline", "file_path", "filepath", "absolutepath", "targetfile", "path", "pattern", "url", "query"]
        let detail = keys.map { str(lower[$0]) }.first { !$0.isEmpty } ?? ""
        let tool = [json["tool_name"], json["tool"], call["name"]].map(str).first { !$0.isEmpty } ?? ""
        let prompt = str(json["prompt"]).isEmpty ? str(json["lastUserInput"]) : str(json["prompt"])
        // ファイルの書き換えは、前と後の中身も見せる
        func lines(_ k: String, _ mark: String) -> [String] {
            str(input[k]).isEmpty ? [] : str(input[k]).components(separatedBy: "\n").map { mark + $0 }
        }
        let change = (lines("old_string", "- ") + lines("new_string", "+ ") + lines("content", "+ ")).joined(separator: "\n")
        let cut = detail.count > brief || change.count > brief
        // コマンドや相対パスは、どのフォルダでの話かも見せる
        let file = str(input["file_path"])
        let place = !str(lower["command"]).isEmpty || (!file.isEmpty && !file.hasPrefix("/")) ? str(json["cwd"]) : ""
        let note = str(lower["description"]).isEmpty ? str(lower["explanation"]) : str(lower["description"])
        // 動かし方が変わる値も、フォルダのとなりに見せる
        let how = (truth(input["run_in_background"]) == true ? " · in background" : "") + (number(input["timeout"]).map { " · timeout \($0)ms" } ?? "")
        // Claude Code・Codex の承認：中身を全部見せられるなら、アプリのボタンからの返事を待つ
        let channel = event == "PermissionRequest" && (kind == .claude || (kind == .codex && asksUser(str(json["transcript_path"]))))
            && detail.utf8.count + change.utf8.count <= most && !detail.isEmpty && showsAll(kind, tool, input)
            && (!place.isEmpty || file.hasPrefix("/")) && plain(detail + change) && plain(place + note, lines: false) ? HookReply() : nil
        var idle = ""
        if let b = json["fullyIdle"] as? Bool { idle = b ? "true" : "false" }
        var info: [String: String] = [
            "pane": pane, "agent": kind.rawValue, "event": event,
            "tool": tool,
            "detail": String(detail.prefix(brief)),
            "detailCut": cut ? "1" : "",
            "change": String(change.prefix(brief)),
            "place": (place as NSString).abbreviatingWithTildeInPath + (place.isEmpty ? "" : how),
            "reply": channel?.id ?? "",
            "note": String(note.prefix(200)),
            "prompt": String(prompt.prefix(200)),
            "message": String(str(json["message"]).prefix(200)),
            "type": str(json["notification_type"]),
            "idle": idle,
            "cwd": str(json["cwd"]),
            "session": [json["session_id"], json["sessionId"], json["conversationId"]].map(str).first { !$0.isEmpty } ?? "",
            "tty": controllingTTY(),
            "agentType": str(json["agent_type"]),
            "trigger": str(json["trigger"]),
            "reason": str(json["terminationReason"]),
            "error": String(errorText(json["error"]).prefix(200)),
            "question": String(firstQuestion(input["questions"]).prefix(300))
        ]
        DistributedNotificationCenter.default().postNotificationName(AgentHookEvent.name, object: nil,
                                                                    userInfo: info, deliverImmediately: true)
        // 返事をもらう相手には、中身を全部送る
        info["detail"] = detail
        info["change"] = change
        info["detailCut"] = ""
        // 待っているあいだも、端末の承認画面はそのまま使える（端末で答えると、Claude Code がこのプロセスを終わらせる）
        switch channel.flatMap({ $0.wait(info, server: kind == .codex) }) {
        case true?: print(#"{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"allow"}}}"#)
        case false? where kind == .codex:       // Codex は interrupt を受けつけない
            print(#"{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"deny","message":"Denied by the user"}}}"#)
        case false?: print(#"{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"deny","message":"Denied by the user","interrupt":true}}}"#)
        case nil: break     // 何も返さない：承認は端末で
        }
    }

    /// 見えない文字や、並び順を変える文字が入っていないか（見た目と中身がちがうものは、ボタンでは答えない）
    private static func plain(_ s: String, lines: Bool = true) -> Bool {
        s.unicodeScalars.allSatisfy {
            (lines && ($0 == "\n" || $0 == "\t")) || ![.control, .format, .lineSeparator, .paragraphSeparator].contains($0.properties.generalCategory)
        }
    }

    /// 道具に渡す値を、知らせで全部見せられるか。道具ごとに決めた名前と型の値だけのとき
    /// （知らない道具・知らない値があれば、ボタンでは答えない）
    private static func showsAll(_ kind: AgentKind, _ tool: String, _ input: [String: Any]) -> Bool {
        if kind == .codex {
            return ["Bash", "apply_patch"].contains(tool)
                && input.allSatisfy { k, v in (k == "command" && v is String) || (k == "description" && (v is String || v is NSNull)) }
        }
        let texts: Set<String>
        switch tool {
        case "Bash": texts = ["command", "description"]
        case "Edit": texts = ["file_path", "old_string", "new_string"]
        case "Write": texts = ["file_path", "content"]
        default: return false
        }
        return input.allSatisfy { k, v in
            switch k {
            case "run_in_background" where tool == "Bash": return truth(v) != nil       // 見せる
            case "timeout" where tool == "Bash": return number(v) != nil                // 見せる
            case "dangerouslyDisableSandbox" where tool == "Bash", "replace_all" where tool == "Edit": return truth(v) == false
            default: return texts.contains(k) && v is String
            }
        }
    }

    /// Codex の承認を、人がするのか（自動レビューに任せる設定なら、横取りしない）。記録の最後の設定を見る
    private static func asksUser(_ transcript: String) -> Bool {
        guard let f = FileHandle(forReadingAtPath: transcript), let end = try? f.seekToEnd() else { return true }
        try? f.seek(toOffset: end > 4_000_000 ? end - 4_000_000 : 0)
        guard let d = try? f.readToEnd(), let r = d.range(of: Data(#""approvals_reviewer":""#.utf8), options: .backwards) else { return true }
        return d[r.upperBound...].starts(with: Data(#"user""#.utf8))
    }

    /// JSON の true / false（数字の 0 や 1 は入れない）
    private static func truth(_ v: Any?) -> Bool? {
        guard let n = v as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { return nil }
        return n.boolValue
    }

    /// JSON の数字（true / false は入れない）
    private static func number(_ v: Any?) -> NSNumber? {
        guard let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
        return n
    }

    /// AskUserQuestion の最初の質問の文（いくつかあれば「ほか N 問」を添える）
    private static func firstQuestion(_ v: Any?) -> String {
        guard let list = v as? [[String: Any]], let q = list.first?["question"] as? String else { return "" }
        return list.count > 1 ? q + " (+\(list.count - 1) more)" : q
    }

    /// エラーは文字のことも、{ "message": … } のような形のこともある
    private static func errorText(_ v: Any?) -> String {
        if let s = v as? String { return s }
        if let d = v as? [String: Any] {
            for k in ["message", "type", "error"] { if let s = d[k] as? String, !s.isEmpty { return s } }
        }
        return ""
    }

    /// このプロセスの端末の名前（「ttys005」）。端末を持たない（裏で動くサーバーから呼ばれた）なら空
    private static func controllingTTY() -> String {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(getpid(), PROC_PIDTBSDINFO, 0, &info, size) == size, info.e_tdev != UInt32.max,
              let n = devname(dev_t(bitPattern: info.e_tdev), S_IFCHR) else { return "" }
        let name = String(cString: n)
        return name.hasPrefix("tty") ? name : ""
    }

    /// hooks が渡してくる情報（標準入力の JSON）。1秒待っても来なければあきらめる（AI を止めないように）
    private static func readInput() -> Data {
        guard isatty(0) == 0 else { return Data() }
        var data = Data()
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            data = (try? FileHandle.standardInput.readToEnd()) ?? Data()
            done.signal()
        }
        return done.wait(timeout: .now() + 1) == .success ? data : Data()
    }
}

// MARK: - 承認の返事

/// 承認の要求1つごとの、返事の口。hook がソケットを開いて待ち、アプリがつないで答えを書く（y / n の1文字）。
/// 答えは必ずその要求に届き、ほかの要求や端末には届かない（場所は、このユーザしか入れないフォルダ）。
/// 見せる中身も、答えるのと同じつながりで送る（見せたものと、答える相手がずれない）。
/// つないでいるあいだだけ待つので、hook とアプリのどちらが終わっても、もう片方にすぐ伝わる
final class HookReply {
    let id = UUID().uuidString
    private let fd: Int32
    private static var file: UnsafeMutablePointer<CChar>?      // 急に止められたときに片付けるファイル

    // hook の側

    init?() {
        fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        guard Self.address(id, { bind(fd, $0, $1) }) == 0, listen(fd, 1) == 0 else { close(fd); return nil }
        Self.file = Self.path(id).flatMap { strdup($0) }
        for s in [SIGTERM, SIGINT, SIGHUP] {
            signal(s) { _ in
                if let f = HookReply.file { unlink(f) }
                _exit(0)
            }
        }
    }

    /// 中身を送って、答えを待つ（答えなければ nil）。アプリが 3 秒以内につないでこなければ（知らせる画面がないなど）、すぐあきらめる
    /// server：裏のサーバーから呼ばれた（Codex）。端末の承認画面が出ないまま待つので、短めにあきらめる
    func wait(_ info: [String: String], server: Bool = false) -> Bool? {
        var f = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        let c = poll(&f, 1, server ? 1000 : 3000) > 0 ? accept(fd, nil, nil) : -1
        close(fd)
        if let p = Self.path(id) { unlink(p) }      // つながったら、もうファイルはいらない
        guard c >= 0 else { return nil }
        defer { close(c) }
        Self.quiet(c)
        // つないできたのが、この AI の画面を開いているアプリのときだけ
        guard Self.descends(getpid(), from: Self.peer(c)) || (server && Self.twin(Self.peer(c))), var d = try? JSONSerialization.data(withJSONObject: info) else { return nil }
        d.append(10)
        while !d.isEmpty {
            let n = d.withUnsafeBytes { write(c, $0.baseAddress, $0.count) }
            guard n > 0 else { return nil }
            d = Data(d.dropFirst(n))
        }
        let limit = time(nil) + Self.patience
        while getppid() != 1 && !(server && time(nil) >= limit) {     // 呼んだ AI がいなくなったら終わる
            f = pollfd(fd: c, events: Int16(POLLIN), revents: 0)
            guard poll(&f, 1, 1000) > 0 else { continue }
            var b: UInt8 = 0
            guard read(c, &b, 1) == 1 else { return nil }      // アプリが離れた・終わった
            return b == UInt8(ascii: "y") ? true : b == UInt8(ascii: "n") ? false : nil
        }
        return nil
    }

    /// Codex を待たせておく長さ（秒）
    private static let patience = 120

    // アプリの側

    /// 待っている hook とのつながり。手放すと、hook は「もう待たなくてよい」とわかって終わる
    final class Line {
        private let fd: Int32
        private let source: DispatchSourceRead
        private var data = Data()
        private(set) var ready = false      // 中身が届いた

        /// shell：その画面のシェル。つないだ相手が、その中で動いているときだけ使う
        /// server：裏のサーバーから呼ばれる AI（Codex）。どの画面の中でもないことがあるので、相手が Terminail の hook かで確かめる
        /// update：中身が届いた。nil なら、答える前に hook が終わった（端末で答えたなど）
        init?(_ id: String, shell: pid_t, server: Bool = false, update: @escaping (Line, AgentHookEvent?) -> Void) {
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { return nil }
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)      // シェルに引き継がない（アプリが終わっても、つながったままにならないように）
            HookReply.quiet(fd)
            guard HookReply.address(id, { connect(fd, $0, $1) }) == 0,
                  HookReply.descends(HookReply.peer(fd), from: shell) || (server && HookReply.twin(HookReply.peer(fd))) else {
                close(fd)
                return nil
            }
            self.fd = fd
            source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
            source.setEventHandler { [weak self] in
                guard let self else { return }
                var buf = [UInt8](repeating: 0, count: 8192)
                let n = read(fd, &buf, buf.count)
                // 中身は1回だけ届く。そのあとに来るのは、終わったとき
                if n > 0 && !self.ready && self.data.count < 262_144 {
                    self.data.append(contentsOf: buf[..<n])
                    guard self.data.last == 10 else { return }
                    if let d = try? JSONSerialization.jsonObject(with: self.data) as? [String: String], let e = AgentHookEvent(d) {
                        self.ready = true
                        update(self, e)
                        return
                    }
                }
                self.source.cancel()
                update(self, nil)
            }
            source.setCancelHandler { close(fd) }
            source.resume()
        }

        deinit {
            if !source.isCancelled { shutdown(fd, SHUT_RDWR) }
            source.cancel()
        }

        /// hook がまだ待っているか
        var alive: Bool {
            var f = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            return ready && !source.isCancelled && poll(&f, 1, 0) == 0
        }

        func send(_ yes: Bool) -> Bool {
            var b = UInt8(ascii: yes ? "y" : "n")
            return alive && write(fd, &b, 1) == 1
        }
    }

    /// 知らせはほかのアプリからも送れるので、目印が UUID の形のときだけ使う
    private static func path(_ id: String) -> String? {
        var buf = [CChar](repeating: 0, count: 1024)
        guard UUID(uuidString: id) != nil, confstr(_CS_DARWIN_USER_TEMP_DIR, &buf, buf.count) > 0 else { return nil }
        return (String(cString: buf) as NSString).appendingPathComponent("terminail-" + id)
    }

    /// 急に止められた hook が残したファイルを片付ける（待つ口のファイルは数秒で消えるので、古いものは全部いらない）
    static func sweep() {
        guard let dir = path(UUID().uuidString).map({ ($0 as NSString).deletingLastPathComponent }) else { return }
        for name in (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? [] where name.hasPrefix("terminail-") {
            var st = stat()
            guard let p = path(String(name.dropFirst(10))), lstat(p, &st) == 0, [S_IFSOCK, S_IFIFO].contains(st.st_mode & S_IFMT),
                  time(nil) - st.st_mtimespec.tv_sec > 60 else { continue }
            unlink(p)
        }
    }

    /// 相手が先に閉じていても、書くときに止められないように
    private static func quiet(_ fd: Int32) {
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    }

    /// つながっている相手のプロセス
    private static func peer(_ fd: Int32) -> pid_t {
        var p: pid_t = 0
        var n = socklen_t(MemoryLayout<pid_t>.size)
        return getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &p, &n) == 0 ? p : 0
    }

    /// 相手が、このプログラムと同じ Terminail か
    private static func twin(_ pid: pid_t) -> Bool {
        func path(_ p: pid_t) -> String? {
            var b = [CChar](repeating: 0, count: 4096)
            return proc_pidpath(p, &b, UInt32(b.count)) > 0 ? String(cString: b) : nil
        }
        guard pid > 1, let a = path(pid) else { return false }
        return a == path(getpid())
    }

    /// pid が root の中で動いているか（親をたどる。AI は hooks を端末から切り離して呼ぶので、端末の名前では調べられない）
    private static func descends(_ pid: pid_t, from root: pid_t) -> Bool {
        var p = pid
        for _ in 0..<64 where p > 1 && root > 1 {
            if p == root { return true }
            var i = proc_bsdshortinfo()
            let size = Int32(MemoryLayout<proc_bsdshortinfo>.size)
            guard proc_pidinfo(p, PROC_PIDT_SHORTBSDINFO, 0, &i, size) == size else { return false }
            p = pid_t(i.pbsi_ppid)
        }
        return false
    }

    private static func address(_ id: String, _ body: (UnsafePointer<sockaddr>, socklen_t) -> Int32) -> Int32 {
        var a = sockaddr_un()
        guard let p = path(id)?.utf8CString, p.count <= MemoryLayout.size(ofValue: a.sun_path) else { return -1 }
        a.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &a.sun_path) { to in p.withUnsafeBytes { to.copyMemory(from: $0) } }
        return withUnsafePointer(to: &a) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
    }
}

// MARK: - hooks を AI の設定に足す・外す

enum AgentHooks {
    private enum Style { case wrapped, named }   // wrapped：{"hooks": {イベント: […]}}、named：{"terminail": {イベント: […]}}
    private struct Target {
        let kind: AgentKind
        let dir: String
        let file: String
        let events: [(String, String?)]          // イベントと、道具の絞り込み（nil なら書かない）
        let style: Style
    }

    private static var targets: [Target] {
        let h = NSHomeDirectory()
        return [
            Target(kind: .claude, dir: h + "/.claude", file: h + "/.claude/settings.json",
                   events: [("SessionStart", nil), ("UserPromptSubmit", nil), ("PreToolUse", "*"), ("PermissionRequest", "*"),
                            ("PostToolUse", "*"), ("SubagentStart", nil), ("PreCompact", nil), ("PostCompact", nil),
                            ("Notification", nil), ("Stop", nil), ("StopFailure", nil)],
                   style: .wrapped),
            Target(kind: .codex, dir: h + "/.codex", file: h + "/.codex/hooks.json",
                   events: [("SessionStart", nil), ("UserPromptSubmit", nil), ("PreToolUse", ".*"), ("PermissionRequest", ".*"),
                            ("PostToolUse", ".*"), ("SubagentStart", nil), ("PreCompact", nil), ("PostCompact", nil), ("Stop", nil)],
                   style: .wrapped),
            // Antigravity CLI：道具のイベントは matcher つき、ほかのイベントはコマンドをそのまま並べる
            Target(kind: .antigravity, dir: h + "/.gemini", file: h + "/.gemini/config/hooks.json",
                   events: [("SessionStart", nil), ("PreInvocation", nil), ("PreToolUse", "*"), ("PostToolUse", "*"), ("Stop", nil)],
                   style: .named),
        ]
    }

    /// 足すかどうかの答え（"on" / "off"）。まだ聞いていなければ nil
    static var consent: String? {
        get {
            let s = try? String(contentsOfFile: markerPath, encoding: .utf8)
            return s?.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        set {
            try? FileManager.default.createDirectory(atPath: Config.dir, withIntermediateDirectories: true)
            try? (newValue ?? "").write(toFile: markerPath, atomically: true, encoding: .utf8)
        }
    }
    private static var markerPath: String { (Config.dir as NSString).appendingPathComponent("agent-hooks") }

    /// Terminail が足した hooks か（コマンドの形で見分ける）
    private static func isOurs(_ h: [String: Any]) -> Bool {
        (h["command"] as? String)?.contains("/Terminail' --hook ") ?? false
    }

    /// 入っている AI にだけ hooks を足す（前に足したものは、いまのアプリの場所で入れ直す）。足した AI の名前を返す
    @discardableResult
    static func install() -> [String] {
        guard let exe = Bundle.main.executablePath else { return [] }
        let quoted = "'" + exe.replacingOccurrences(of: "'", with: "'\\''") + "'"
        var added: [String] = []
        for t in targets where FileManager.default.fileExists(atPath: t.dir) {
            guard var root = read(t.file) else { continue }   // JSON として読めないファイルには触らない
            let before = NSDictionary(dictionary: root)
            strip(&root, t)
            for (event, matcher) in t.events {
                // Claude Code はシェルで動かすので、Terminail の外では何も起動しない
                // （exec：答えが決まって Claude Code が hook を終わらせるとき、すぐ届くように）
                let guarded = t.kind == .claude ? "[ -z \"$TERMINAIL_PANE\" ] || exec " : ""
                var handler: [String: Any] = ["type": "command", "command": "\(guarded)\(quoted) --hook \(t.kind.rawValue) \(event)"]
                if t.kind == .claude && event == "PermissionRequest" { handler["timeout"] = 43200 }    // 返事を待つので長め（12時間）
                var group: [String: Any] = ["hooks": [handler]]
                if let m = matcher { group["matcher"] = m }
                if t.style == .named && matcher == nil { group = handler }
                let key = t.style == .wrapped ? "hooks" : "terminail"
                var events = root[key] as? [String: Any] ?? [:]
                var list = events[event] as? [[String: Any]] ?? []
                list.append(group)
                events[event] = list
                root[key] = events
            }
            if before.isEqual(to: root) { added.append(t.kind.title); continue }    // もう入っている：書き直さない
            backup(t.file)
            if write(root, t.file) { added.append(t.kind.title) }
        }
        if OpenCodePlugin.install(exe) { added.append(AgentKind.opencode.title) }
        return added
    }

    /// Terminail が足した hooks だけを外す（ほかの設定はそのまま）
    static func uninstall() {
        for t in targets where FileManager.default.fileExists(atPath: t.file) {
            guard var root = read(t.file) else { continue }
            let before = NSDictionary(dictionary: root)
            strip(&root, t)
            if !before.isEqual(to: root) { _ = write(root, t.file) }
        }
        OpenCodePlugin.remove()
    }

    private static func strip(_ root: inout [String: Any], _ t: Target) {
        if t.style == .named {
            root.removeValue(forKey: "terminail")
            return
        }
        guard var events = root["hooks"] as? [String: Any] else { return }
        for (event, value) in events {
            guard let groups = value as? [[String: Any]] else { continue }
            let kept: [[String: Any]] = groups.compactMap { g in
                guard let hs = g["hooks"] as? [[String: Any]] else { return g }
                let left = hs.filter { !isOurs($0) }
                if left.isEmpty { return nil }
                var g2 = g
                g2["hooks"] = left
                return g2
            }
            if kept.isEmpty { events.removeValue(forKey: event) } else { events[event] = kept }
        }
        if events.isEmpty { root.removeValue(forKey: "hooks") } else { root["hooks"] = events }
    }

    /// ない・空のファイルは空の設定として、JSON でないファイルは nil（触らない）
    private static func read(_ path: String) -> [String: Any]? {
        guard let data = FileManager.default.contents(atPath: path) else { return [:] }
        if data.allSatisfy({ $0 == 0x20 || $0 == 0x0A || $0 == 0x0D || $0 == 0x09 }) { return [:] }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private static func write(_ root: [String: Any], _ path: String) -> Bool {
        guard let data = try? JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .withoutEscapingSlashes]) else { return false }
        try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        return (try? data.write(to: URL(fileURLWithPath: path), options: .atomic)) != nil
    }

    /// 初めて書き換えるときだけ、元のファイルを横に残す
    private static func backup(_ path: String) {
        let b = path + ".terminail-backup"
        let fm = FileManager.default
        if fm.fileExists(atPath: path) && !fm.fileExists(atPath: b) { try? fm.copyItem(atPath: path, toPath: b) }
    }
}

// MARK: - OpenCode のプラグイン

/// OpenCode は、AI が裏の共有サーバーで動くので、サーバーの hooks からはどのタブの話かわからない。
/// そこで、タブの中で動く画面（TUI）の側にプラグインを置き、そのタブで開いている会話の知らせだけを
/// `Terminail --hook opencode …` に渡す（Claude Code の hooks と同じ形の JSON で）
enum OpenCodePlugin {
    static var config: String { NSHomeDirectory() + "/.config/opencode" }
    static var dir: String { config + "/plugins/terminail" }
    static var file: String { dir + "/tui.js" }
    /// Terminail が置いたファイルの目印
    static let mark = "// Placed by Terminail."

    /// OpenCode が入っていれば、プラグインを置く（いまのアプリの場所を指すように、ちがっていれば書き直す）。置いてあれば true
    static func install(_ exe: String) -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: config) else { return false }
        let text = source(exe)
        if (try? String(contentsOfFile: file, encoding: .utf8)) == text { return true }
        // 同じ名前で自分のものではないファイルがあれば、触らない
        if fm.fileExists(atPath: file), (try? String(contentsOfFile: file, encoding: .utf8))?.hasPrefix(mark) != true { return false }
        try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return (try? text.write(toFile: file, atomically: true, encoding: .utf8)) != nil
    }

    /// Terminail が置いたファイルのときだけ消す
    static func remove() {
        guard (try? String(contentsOfFile: file, encoding: .utf8))?.hasPrefix(mark) == true else { return }
        try? FileManager.default.removeItem(atPath: file)
        rmdir(dir)      // 空のときだけ消える（ほかのファイルがあれば残る）
    }

    static func source(_ exe: String) -> String {
        let quoted = (try? JSONSerialization.data(withJSONObject: [exe])).flatMap { String(data: $0, encoding: .utf8) }.map { String($0.dropFirst().dropLast()) } ?? "\"\""
        return mark + #"""
         Tells Terminail's AI mode what OpenCode is doing in this tab
        // (thinking, waiting for your OK, done). Turning hooks off in Terminail removes this file.
        import { Plugin } from "@opencode/plugin/tui"
        import { spawn } from "node:child_process"

        const app = \#(quoted)

        export default Plugin.define({
          id: "terminail",
          setup(context) {
            if (!process.env.TERMINAIL_PANE) return
            const names = new Map(), prompts = new Map(), dirs = new Map(), asked = new Map(), questions = new Set()
            const send = (event, body) => {
              try {
                const p = spawn(app, ["--hook", "opencode", event], { stdio: ["pipe", "ignore", "ignore"] })
                p.on("error", () => {})
                p.stdin.on("error", () => {})
                p.stdin.end(JSON.stringify(body))
              } catch {}
            }
            // The conversation open in this tab (events from other tabs come here too)
            const shown = () => { try { const r = context.ui.router.current(); return r?.type === "session" ? r.sessionID : "" } catch { return "" } }
            const root = (id) => { try { const r = context.data.session.root(id); return typeof r === "string" ? r : r?.id ?? id } catch { return id } }
            context.data.listen(({ details: e }) => {
              const d = e?.data ?? {}
              const id = d.sessionID ?? d.form?.sessionID
              if (!id) return
              if (e.location?.directory) dirs.set(id, e.location.directory)
              if (e.type === "session.inbox.enqueued" && d.item?.type === "user") prompts.set(id, d.item.payload?.text ?? "")
              if (e.type === "session.tool.input.started") names.set(d.id, d.name)
              const top = shown()
              if (!top || (id !== top && root(id) !== top)) return
              const base = { session_id: top, cwd: dirs.get(id) ?? dirs.get(top) ?? "" }
              const main = id === top
              switch (e.type) {
                case "session.execution.started":
                  if (main) send("UserPromptSubmit", { ...base, prompt: prompts.get(id) ?? "" })
                  break
                case "session.tool.called": {
                  // The question tool goes by Claude Code's name, so the card shows the question itself
                  const name = names.get(d.id) ?? ""
                  if (name === "question") questions.add(id)
                  send("PreToolUse", { ...base, tool_name: name === "question" ? "AskUserQuestion" : name, tool_input: d.input ?? {} })
                  break
                }
                case "permission.asked": {
                  const what = (d.resources ?? []).join(" ")
                  const ask = { ...base, tool_name: d.action ?? "", tool_input: ["shell", "bash"].includes(d.action) ? { command: what } : { pattern: what } }
                  asked.set(d.id, ask)
                  send("PermissionRequest", ask)
                  break
                }
                case "permission.replied": {
                  const ask = asked.get(d.requestID)
                  asked.delete(d.requestID)
                  if (ask) send("PostToolUse", ask)
                  break
                }
                case "form.created": {
                  if (questions.has(id)) break      // Already sent with the question itself
                  const f = d.form ?? {}
                  const q = f.title ?? f.message ?? f.questions?.[0]?.question ?? f.fields?.[0]?.label ?? ""
                  send("PermissionRequest", { ...base, tool_name: "AskUserQuestion", tool_input: { questions: [{ question: String(q) }] } })
                  break
                }
                case "form.replied":
                case "form.cancelled":
                  questions.delete(id)
                  send("PostToolUse", { ...base, tool_name: "AskUserQuestion", tool_input: {} })
                  break
                case "session.execution.succeeded":
                  if (main) send("Stop", base)
                  break
                case "session.execution.interrupted":
                  if (main) send("Stop", { ...base, terminationReason: "USER_CANCELED" })
                  break
                case "session.execution.failed":
                  if (main) send("StopFailure", { ...base, error: d.error ?? "" })
                  break
              }
            })
          },
        })

        """#
    }
}

// MARK: - AI のバッジ・アイコン

enum AgentBadge {
    private static var cache: [String: NSImage] = [:]
    private static let font = NSFont.systemFont(ofSize: 9, weight: .semibold)

    /// 設定（agent-icon-claude など）で指定した画像。なければ nil（文字のバッジを出す）
    static func image(_ k: AgentKind, _ config: Config) -> NSImage? {
        let raw = config.string("agent.icon_" + k.rawValue).trimmingCharacters(in: .whitespaces)
        guard !raw.isEmpty else { return nil }
        let path = (raw as NSString).expandingTildeInPath
        if let img = cache[path] { return img }
        guard let img = NSImage(contentsOfFile: path) else { return nil }
        cache[path] = img
        return img
    }

    /// バッジの幅（名前の長さで変わる）
    static func width(_ title: String) -> CGFloat {
        ceil(NSAttributedString(string: title, attributes: [.font: font]).size().width) + 10
    }

    /// バッジを置く欄の幅。どの AI・リモートでも同じ幅にして、その右の様子の位置をそろえる
    static let column: CGFloat = (AgentKind.allCases.map(\.title) + RemoteKind.allCases.map(\.title)).map(width).max() ?? 40

    /// 上下が反転したビューの中に描いて、使った幅を返す
    static func draw(_ k: AgentKind, image: NSImage?, x: CGFloat, midY: CGFloat) -> CGFloat {
        draw(title: k.title, color: k.badgeColor, image: image, x: x, midY: midY)
    }

    static func draw(title: String, color col: NSColor, image: NSImage?, x: CGFloat, midY: CGFloat) -> CGFloat {
        if let img = image {
            let s: CGFloat = 14
            let r = NSRect(x: x, y: midY - s / 2, width: s, height: s)
            NSGraphicsContext.saveGraphicsState()
            NSBezierPath(roundedRect: r, xRadius: 4, yRadius: 4).addClip()
            img.draw(in: r, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            NSGraphicsContext.restoreGraphicsState()
            return s
        }
        let str = NSAttributedString(string: title, attributes: [.font: font, .foregroundColor: col])
        let tw = ceil(str.size().width)
        let r = NSRect(x: x, y: midY - 7, width: tw + 10, height: 14)
        col.withAlphaComponent(0.18).setFill()
        NSBezierPath(roundedRect: r, xRadius: 7, yRadius: 7).fill()
        AgentText.draw(title, font: font, color: col, in: NSRect(x: r.minX + 5, y: r.minY, width: tw + 1, height: r.height))
        return r.width
    }
}

/// AI の一覧の文字。大文字の高さのまん中を行のまん中に合わせて描く。
/// 行の箱（ascender〜descender）のまん中に置くと、文字の見た目が点・バッジ・アイコンより少しずれるため、
/// ベースラインを自分で決めて Core Text で描く（上下が反転したビューの中で使う）
enum AgentText {
    /// 行のまん中 midY に、大文字の高さのまん中が来るベースライン（画面の点の境目にそろえる）
    static func baseline(_ font: NSFont, midY: CGFloat) -> CGFloat {
        let scale = NSGraphicsContext.current?.cgContext.userSpaceToDeviceSpaceTransform.d.magnitude ?? 2
        let s = max(1, scale)
        return ((midY + font.capHeight / 2) * s).rounded() / s
    }

    static func draw(_ s: String, font: NSFont, color: NSColor, in r: NSRect, center: Bool = false) {
        guard r.width > 0, !s.isEmpty, let ctx = NSGraphicsContext.current?.cgContext else { return }
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        var line = CTLineCreateWithAttributedString(NSAttributedString(string: s, attributes: attrs))
        if CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil)) > r.width {
            let dots = CTLineCreateWithAttributedString(NSAttributedString(string: "…", attributes: attrs))
            line = CTLineCreateTruncatedLine(line, Double(r.width), .end, dots) ?? line
        }
        let w = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        ctx.saveGState()
        ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)   // 上下が反転したビューの中なので、文字を正しい向きに
        ctx.textPosition = CGPoint(x: center ? r.midX - w / 2 : r.minX, y: baseline(font, midY: r.midY))
        CTLineDraw(line, ctx)
        ctx.restoreGState()
    }
}

/// 考え中の、波のように順番に弾む3つの点。動きは GPU に任せる（アプリは何も描き直さない）
final class WaveDots: CALayer {
    private let dots = (0..<3).map { _ in CALayer() }

    override init() {
        super.init()
        for (k, d) in dots.enumerated() {
            d.frame = CGRect(x: CGFloat(k) * 5, y: -1.5, width: 3, height: 3)
            d.cornerRadius = 1.5
            addSublayer(d)
        }
    }
    override init(layer: Any) { super.init(layer: layer) }
    required init?(coder: NSCoder) { fatalError("not supported") }

    /// 色を合わせて動かす（もう動いていればそのまま。ウィンドウをしまったときなどに止まっていたら、動かし直す）
    func run(_ color: CGColor) {
        let period = 1.2
        for (k, d) in dots.enumerated() {
            d.backgroundColor = color
            guard d.animation(forKey: "wave") == nil else { continue }
            let up = CAKeyframeAnimation(keyPath: "transform.translation.y")
            up.values = [1, -2.5, 1, 1]
            let glow = CAKeyframeAnimation(keyPath: "opacity")
            glow.values = [0.4, 1, 0.4, 0.4]
            for a in [up, glow] {
                a.keyTimes = [0, 0.25, 0.5, 1]
                a.timingFunctions = Array(repeating: CAMediaTimingFunction(name: .easeInEaseOut), count: 3)
                a.duration = period
            }
            let g = CAAnimationGroup()
            g.animations = [up, glow]
            g.duration = period
            g.repeatCount = .infinity
            g.timeOffset = period - Double(k) * 0.15      // 右の点ほど少し遅れて弾む
            g.preferredFrameRateRange = CAFrameRateRange(minimum: 15, maximum: 30, preferred: 30)   // ずっと動くので控えめに
            d.add(g, forKey: "wave")
        }
    }
}

// MARK: - カードの並び（AI モードの左の一覧・⌘L ののぞき見）

final class AgentListView: NSView {
    enum Style { case sidebar, peek }
    enum Action { case select(Int), icon(Int) }

    /// カードの中の1行
    struct Row: Equatable {
        var kind: AgentKind?
        var image: NSImage?
        var status: AgentStatus?
        var label: String
        var text: String
        var time: String
        var ask: Bool
        var labelFace = ""
        var remote: RemoteKind? = nil     // ssh などでつないでいる（AI がいないときだけ）
    }

    /// タブ1つぶんのカード（いつも2行：タブの名前と、AI の様子かコマンド）
    struct Card: Equatable {
        var icon: String
        var color: NSColor
        var name: String
        var active: Bool
        var split: TabBarView.Split
        var row: Row
        var remote = false      // 操作している画面が ssh などでつないでいる（名前の前に地球のしるし）
    }

    let style: Style
    var cards: [Card] = [] {
        didSet {
            updateTimer()
            scrollTarget = clampScroll(scrollTarget)
            scrollY = clampScroll(scrollY)
            if let c = cursor, c >= cards.count { cursor = cards.isEmpty ? nil : cards.count - 1 }
            // 左の一覧：選んでいるタブが見えるところまで、するっとスクロール
            if style == .sidebar, let a = cards.firstIndex(where: { $0.active }), a != shownActive {
                shownActive = a
                reveal(a)
            }
            needsDisplay = true
            needsLayout = true
        }
    }
    private var shownActive = -1
    /// のぞき見で、矢印キーで選んでいるカード
    var cursor: Int? { didSet { if let c = cursor { reveal(c) }; needsDisplay = true } }
    var palette: [NSColor] = []
    var fg: NSColor = .white
    /// 右端の仕切りの線の色（左の一覧だけ。画面分割の線と同じ）
    var divider: NSColor?
    var onAction: ((Action) -> Void)?
    /// 上にあけておく高さ（左の一覧では、信号ボタンの行）
    var topInset: CGFloat = 0

    private var hits: [(NSRect, Action)] = []
    private var timer: Timer?

    // 動く飾りは GPU のレイヤーで（カードを描き直さずに動かす）
    private let decor = CALayer()             // カードの出る範囲（はみ出した所は切る）
    private let glass = CAGradientLayer()     // マウスを乗せたカードの、薄いガラスの光
    private var waves: [Int: WaveDots] = [:]  // 考え中の点（カードの番号ごと）
    private var mouse: NSPoint?
    private var hovered: Int?

    static let rowH: CGFloat = 18
    static let pad: CGFloat = 4
    /// タブのアイコンの欄の幅（名前はいつもこの右から始まる）
    static let iconW: CGFloat = 18

    init(style: Style) {
        self.style = style
        super.init(frame: .zero)
        wantsLayer = true
        decor.masksToBounds = true
        glass.cornerRadius = 11
        glass.borderWidth = 1
        glass.shadowOffset = .zero
        glass.shadowRadius = 6
        glass.shadowOpacity = 0.35
        glass.opacity = 0
        decor.addSublayer(glass)
        layer?.addSublayer(decor)
        // 別のアプリを使っているあいだも、マウスが出ていったことがわかるように activeAlways
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }
    required init?(coder: NSCoder) { fatalError("not supported") }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // MARK: 配置

    private static func cardHeight(_ c: Card) -> CGFloat { pad * 2 + rowH * 2 }

    /// 横に並べる数。左の一覧は縦に1列、のぞき見は2列
    /// （のぞき見でもタブが1つなら1列。半分の幅のカードが左に寄らないように）
    var columns: Int { style == .peek ? min(2, max(1, cards.count)) : 1 }

    /// カードとカードのすき間
    private var gap: CGFloat { style == .peek ? 10 : 3 }

    /// カードの場所（スクロールする前の位置）
    private func cardRects(width: CGFloat) -> [NSRect] {
        let cols = columns
        let gap = self.gap
        let side: CGFloat = style == .peek ? 0 : 8
        let w = (width - side * 2 - gap * CGFloat(cols - 1)) / CGFloat(cols)
        var out: [NSRect] = []
        var y = topInset
        var i = 0
        while i < cards.count {
            let chunk = Array(cards[i..<min(cards.count, i + cols)])
            let h = chunk.map(Self.cardHeight).max() ?? 0
            for (j, _) in chunk.enumerated() {
                out.append(NSRect(x: side + CGFloat(j) * (w + gap), y: y, width: w, height: h))
            }
            y += h + gap
            i += cols
        }
        return out
    }

    /// 全部のカードを並べたときの高さ
    func contentHeight(width: CGFloat) -> CGFloat {
        (cardRects(width: width).last?.maxY ?? topInset) - topInset
    }

    /// カードのいまの場所（スクロールし終わったときの位置。キラキラはそこから出す）
    func cardRect(_ i: Int) -> NSRect? {
        let rs = cardRects(width: bounds.width)
        return rs.indices.contains(i) ? rs[i].offsetBy(dx: 0, dy: -scrollTarget) : nil
    }

    // MARK: スクロール（カードが入りきらないとき。マウスのホイールでもトラックパッドでも、なめらかに）

    private var scrollY: CGFloat = 0 {        // いま描いている位置
        didSet { if scrollY != oldValue { needsLayout = true } }
    }
    private var scrollTarget: CGFloat = 0     // 向かっている位置
    private var scrollTicker: Ticker?
    private var scrollClock = FrameClock()

    /// 下にあけておく高さ（左の一覧だけ。のぞき見はパネルがカードの高さぴったりなので、あけるとずれる）
    private var bottomInset: CGFloat { style == .sidebar ? 8 : 0 }

    private var maxScroll: CGFloat {
        max(0, contentHeight(width: bounds.width) + topInset + bottomInset - bounds.height)
    }

    private func clampScroll(_ v: CGFloat) -> CGFloat { min(max(0, v), maxScroll) }

    override func scrollWheel(with e: NSEvent) {
        guard maxScroll > 0 else { return }
        if e.hasPreciseScrollingDeltas {
            // トラックパッド・Magic Mouse：指の動きにそのままついていく（慣性もそのまま）
            scrollTicker?.stop()
            scrollTicker = nil
            scrollTarget = clampScroll(scrollTarget - e.scrollingDeltaY)
            scrollY = scrollTarget
            needsDisplay = true
        } else {
            // ホイールのマウス：1目盛りぶん先へ、するっと動かす
            scrollTarget = clampScroll(scrollTarget - e.scrollingDeltaY * 24)
            animateScroll()
        }
    }

    /// カード i が見えるところまでスクロールする
    func reveal(_ i: Int) {
        let rs = cardRects(width: bounds.width)
        guard rs.indices.contains(i), bounds.height > 0 else { return }
        let r = rs[i]
        var t = scrollTarget
        if r.minY - t < topInset { t = r.minY - topInset }
        if r.maxY - t > bounds.height - bottomInset { t = r.maxY - bounds.height + bottomInset }
        t = clampScroll(t)
        guard t != scrollTarget else { return }
        scrollTarget = t
        animateScroll()
    }

    private func animateScroll() {
        guard scrollTicker == nil else { return }
        scrollClock.reset()
        scrollTicker = Ticker.start(screen: window?.screen) { [weak self] in
            guard let self else { return false }
            let d = self.scrollTarget - self.scrollY
            self.needsDisplay = true
            if abs(d) < 0.5 {
                self.scrollY = self.scrollTarget
                self.scrollTicker = nil
                return false
            }
            self.scrollY += d * approach(0.22, frames: self.scrollClock.frames())
            return true
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        scrollTarget = clampScroll(scrollTarget)
        scrollY = clampScroll(scrollY)
    }

    // MARK: のぞき見の矢印キー

    /// 矢印キーで選ぶカードを動かす（左右は端で反対側へ回る、上下は端で止まる）
    func moveCursor(_ d: Int) {
        let n = cards.count
        guard n > 0 else { return }
        let c = cursor ?? cards.firstIndex(where: { $0.active }) ?? 0
        var next = c + d
        if !(0..<n).contains(next) {
            guard abs(d) == 1 else { return }
            next = (next + n) % n
        }
        cursor = next
    }

    /// エンター：選んでいるカードのタブを表示
    func activateCursor() {
        guard let c = cursor, cards.indices.contains(c) else { return }
        onAction?(.select(c))
    }

    // MARK: マウスを乗せたカードの光・考え中の点

    override func mouseEntered(with e: NSEvent) { hover(convert(e.locationInWindow, from: nil)) }
    override func mouseMoved(with e: NSEvent) { hover(convert(e.locationInWindow, from: nil)) }
    override func mouseExited(with e: NSEvent) { hover(nil) }

    private func hover(_ p: NSPoint?) {
        mouse = p
        placeGlass()
    }

    /// 光をマウスの下のカードへ。ふわっと現れて、となりのカードへはするっと移り、離れるとふわっと消える
    private func placeGlass() {
        let rects = cardRects(width: bounds.width)
        // カードのすき間は、近いほうのカードに乗っていることにする（ゆっくり移るときに、光が一度消えないように）
        let now = mouse.flatMap { p in
            p.y < topInset ? nil : rects.firstIndex {
                $0.insetBy(dx: -gap / 2, dy: -gap / 2).offsetBy(dx: 0, dy: -scrollY).contains(p)
            }
        }
        let before = hovered
        hovered = now
        guard let i = now else {
            if before != nil { fade { glass.opacity = 0 } }
            return
        }
        let r = rects[i].offsetBy(dx: 0, dy: -scrollY - topInset)
        func tint() {
            let c = cards[i].color
            glass.colors = [fg.withAlphaComponent(0.08).cgColor, fg.withAlphaComponent(0.025).cgColor]
            glass.borderColor = c.withAlphaComponent(0.18).cgColor
            glass.shadowColor = c.cgColor
        }
        if before == i {
            // 乗ったまま：スクロールしたら、カードにぴったりついていく（動いていなければ触らず、すべっている途中の光を止めない）
            still { if glass.frame != r { glass.frame = r }; tint() }
        } else if before != nil || (glass.presentation()?.opacity ?? 0) > 0.05 {
            fade { glass.frame = r; tint(); glass.opacity = 1 }      // まだ光が見えている：いまの場所からすべって移る
        } else {
            still { glass.frame = r; tint() }
            fade { glass.opacity = 1 }
        }
    }

    private func fade(_ body: () -> Void) {
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.18)
        CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
        body()
        CATransaction.commit()
    }

    private func still(_ body: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        body()
        CATransaction.commit()
    }

    override func layout() {
        super.layout()
        still {
            decor.frame = NSRect(x: 0, y: topInset, width: bounds.width, height: max(0, bounds.height - topInset))
            let rects = cardRects(width: bounds.width)
            for (i, w) in waves where !cards.indices.contains(i) || cards[i].row.status != .thinking {
                w.removeFromSuperlayer()
                waves[i] = nil
            }
            for (i, c) in cards.enumerated() where c.row.status == .thinking {
                let w = waves[i] ?? WaveDots()
                if waves[i] == nil { waves[i] = w; decor.addSublayer(w) }
                let r = rects[i]
                w.position = CGPoint(x: r.minX + 10 + AgentBadge.column + 6,
                                     y: r.minY + Self.pad + Self.rowH * 1.5 - scrollY - topInset)
                w.run(AgentStatus.thinking.color(palette).cgColor)
            }
        }
        placeGlass()
    }

    // MARK: 動き（承認待ちの点滅）

    private func pulses(_ c: Card) -> Bool { c.row.status == .approval || c.remote }

    /// 明滅しているカードの所だけ描き直す
    private func pulseTick() {
        for (c, r) in zip(cards, cardRects(width: bounds.width)) where pulses(c) { setNeedsDisplay(r.offsetBy(dx: 0, dy: -scrollY)) }
    }

    /// ウィンドウが隠れた・また見えた（見えたら、止まっていた考え中の点も動かし直す）
    func visibilityChanged() {
        updateTimer()
        needsLayout = true
    }

    private func updateTimer() {
        let need = window?.occlusionState.contains(.visible) == true && !isHiddenOrHasHiddenAncestor
            && cards.contains(where: pulses)
        if need && timer == nil {
            let t = Timer(timeInterval: 1.0 / 15.0, repeats: true) { [weak self] _ in self?.pulseTick() }
            RunLoop.main.add(t, forMode: .common)
            timer = t
        } else if !need {
            timer?.invalidate()
            timer = nil
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        scrollTicker?.stop()
        scrollTicker = nil
    }

    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); updateTimer() }
    override func viewDidHide() { super.viewDidHide(); updateTimer(); hover(nil) }
    override func viewDidUnhide() { super.viewDidUnhide(); updateTimer() }

    private var pulse: CGFloat { CGFloat(0.5 + 0.5 * sin(CACurrentMediaTime() * 4.5)) }

    // MARK: 描画

    override func draw(_ dirtyRect: NSRect) {
        hits.removeAll()
        let rects = cardRects(width: bounds.width)
        // スクロールしたカードは、上の余白（信号ボタンの行）や外にはみ出さないように切る
        let area = NSRect(x: 0, y: topInset, width: bounds.width, height: max(0, bounds.height - topInset))
        NSGraphicsContext.saveGraphicsState()
        area.clip()
        for (i, (c, r)) in zip(cards, rects).enumerated() {
            let sr = r.offsetBy(dx: 0, dy: -scrollY)
            if sr.maxY < area.minY || sr.minY > area.maxY { continue }
            hits.append((sr, .select(i)))
            hits.append((NSRect(x: sr.minX + 6, y: sr.minY + Self.pad - 2, width: Self.iconW + 8, height: Self.rowH + 4), .icon(i)))
            if sr.insetBy(dx: -2, dy: -2).intersects(dirtyRect) { drawCard(c, i, sr) }
        }
        NSGraphicsContext.restoreGraphicsState()
        if style == .sidebar, let col = divider {
            PaneContainer.drawDivider(NSRect(x: bounds.maxX - 1, y: 10, width: 1, height: max(0, bounds.height - 20)),
                                      color: col, vertical: false)
        }
    }

    private func text(_ s: String, _ font: NSFont, _ color: NSColor, _ r: NSRect, center: Bool = false) {
        AgentText.draw(s, font: font, color: color, in: r, center: center)
    }

    private func width(_ s: String, _ font: NSFont) -> CGFloat {
        ceil(NSAttributedString(string: s, attributes: [.font: font]).size().width)
    }

    private func drawCard(_ c: Card, _ i: Int, _ r: NSRect) {
        let shape = NSBezierPath(roundedRect: r, xRadius: 11, yRadius: 11)
        if c.active {
            fg.withAlphaComponent(0.10).setFill()
            shape.fill()
            let ring = NSBezierPath(roundedRect: r.insetBy(dx: 0.5, dy: 0.5), xRadius: 10.5, yRadius: 10.5)
            ring.lineWidth = 1
            c.color.withAlphaComponent(0.4).setStroke()
            ring.stroke()
        } else if style == .peek {
            fg.withAlphaComponent(0.05).setFill()
            shape.fill()
        }
        if style == .peek && cursor == i {     // 矢印キーで選んでいるカード
            let ring = NSBezierPath(roundedRect: r.insetBy(dx: 1, dy: 1), xRadius: 10, yRadius: 10)
            ring.lineWidth = 2
            fg.withAlphaComponent(0.7).setStroke()
            ring.stroke()
        }
        // 1行目：タブのアイコンと名前（分割していれば分割のしるし）
        let nameRow = NSRect(x: r.minX + 10, y: r.minY + Self.pad, width: r.width - 20, height: Self.rowH)
        // 承認待ちのタブは、アイコンと名前を薄い紫で点滅させる
        let asking = c.row.status == .approval
        let askCol = AgentStatus.approval.color(palette).withAlphaComponent(0.45 + 0.55 * pulse)
        let iconCol = asking ? askCol : c.color
        let nameFont = NSFont.systemFont(ofSize: 11, weight: c.active ? .semibold : .medium)   // 様子の行（Done など）と同じ大きさ
        var iconRight = nameRow.minX + Self.iconW / 2      // アイコンの見えている形の右端
        if !c.icon.isEmpty, let ctx = NSGraphicsContext.current?.cgContext {
            // アイコンの記号は形も大きさもまちまちなので、見えている形のまん中を、名前の文字の高さのまん中に合わせる。
            // 文字の並びの基準線（ベースライン）を自分で決めて描く（フォントが替わっても、位置がずれないように）
            let key = NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String)
            let str = NSAttributedString(string: c.icon, attributes: [.font: NSFont.systemFont(ofSize: 12), key: true])
            let line = CTLineCreateWithAttributedString(str)
            let ink = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
            // 名前の文字も、大文字の高さのまん中が行のまん中に来るように描いている（AgentText）
            let center = NSPoint(x: nameRow.minX + Self.iconW / 2, y: AgentText.baseline(nameFont, midY: nameRow.midY) - nameFont.capHeight / 2)
            ctx.saveGState()
            if c.active || asking { ctx.setShadow(offset: .zero, blur: 6, color: iconCol.withAlphaComponent(0.9).cgColor) }
            ctx.setFillColor(iconCol.cgColor)
            ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)   // 上下が反転したビューの中なので、文字を正しい向きに
            ctx.textPosition = CGPoint(x: center.x - ink.midX, y: center.y + ink.midY)
            CTLineDraw(line, ctx)
            ctx.restoreGState()
            iconRight = center.x + ink.width / 2
        }
        var nameRight = nameRow.maxX
        if c.split != .none, let img = Self.splitImage(c.split, color: fg.withAlphaComponent(0.55)) {
            let s = img.size
            let ir = NSRect(x: nameRow.maxX - s.width, y: nameRow.midY - s.height / 2, width: s.width, height: s.height)
            img.draw(in: ir, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            nameRight = ir.minX - 6
        }
        // 考えている時間（考え中のときだけ）
        if !c.row.time.isEmpty {
            let tf = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
            let w = width(c.row.time, tf)
            let col = c.row.status?.color(palette) ?? fg
            text(c.row.time, tf, col.withAlphaComponent(0.85), NSRect(x: nameRight - w, y: nameRow.minY, width: w + 1, height: Self.rowH))
            nameRight -= w + 8
        }
        var nameX = nameRow.minX + Self.iconW + 6
        let nameCol = asking ? askCol : (c.active ? fg : fg.withAlphaComponent(0.75))
        // 地球のしるしは、薄い名前の文字に合わせず明るく（承認待ちで点滅しているときは、その色）
        let globeCol = asking ? askCol : fg.withAlphaComponent(c.active ? 1 : 0.9)
        if c.remote, let img = Self.globeImage(color: globeCol.withAlphaComponent(globeCol.alphaComponent * RemoteGlow.alpha)) {
            // 地球のしるし：名前の文字（大文字の高さ）のまん中にそろえる。
            // アイコンとの空き・名前との空きを、見えている形どうしで同じ幅にする（絵の左右の余白は引いて測る）
            let s = img.size
            let inset = RemoteGlow.inset(s.width)
            let gap: CGFloat = 6.5
            let gx = iconRight + gap - inset
            let cy = AgentText.baseline(nameFont, midY: nameRow.midY) - nameFont.capHeight / 2
            img.draw(in: NSRect(x: gx, y: cy - s.height / 2, width: s.width, height: s.height),
                     from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            nameX = gx + s.width - inset + gap
        }
        text(c.name, nameFont, nameCol, NSRect(x: nameX, y: nameRow.minY, width: nameRight - nameX, height: Self.rowH))

        // 2行目：AI の様子（AI がいなければ、動いているコマンドかフォルダ）
        drawRow(c.row, NSRect(x: nameRow.minX, y: nameRow.maxY, width: nameRow.width, height: Self.rowH))
    }

    private func drawRow(_ row: Row, _ r: NSRect) {
        let font = NSFont.systemFont(ofSize: 11)
        let mid = r.midY
        var x = r.minX
        let right = r.maxX

        // AI のバッジ（欄の幅はどの AI でも同じ。様子の位置がそろう）
        if let k = row.kind {
            _ = AgentBadge.draw(k, image: row.image, x: x, midY: mid)
            x += AgentBadge.column + 6
        } else if let rk = row.remote {
            _ = AgentBadge.draw(title: rk.title, color: rk.badgeColor, image: nil, x: x, midY: mid)
            x += AgentBadge.column + 6
        }
        // 状態（考え中は波打つ点：WaveDots、ほかは色の点）と名前。点の欄も同じ幅にする
        if let s = row.status {
            let col = s.color(palette)
            if s != .thinking {
                let a: CGFloat = s == .approval ? 0.45 + 0.55 * pulse : 1
                col.withAlphaComponent(a).setFill()
                NSBezierPath(ovalIn: NSRect(x: x + 4.5, y: mid - 3, width: 6, height: 6)).fill()
            }
            x += 19
            if !row.label.isEmpty {
                let lf = NSFont.systemFont(ofSize: 11, weight: .semibold)
                let w = width(row.label, lf)
                text(row.label, lf, col, NSRect(x: x, y: r.minY, width: w + 1, height: r.height))
                x += w + 6
            }
            if !row.labelFace.isEmpty {     // 顔文字は少しあけて、ほんの少し上げる（記号のフォントは下がって見えるので）
                let ff = NSFont.systemFont(ofSize: 11)
                let w = width(row.labelFace, ff)
                x += 3
                text(row.labelFace, ff, col, NSRect(x: x, y: r.minY - 1.5, width: w + 1, height: r.height))
                x += w + 6
            }
        }
        // 一言（やっていること・承認の中身・コマンド）
        if x < right {
            let col = row.ask ? (AgentStatus.approval.color(palette)) : fg.withAlphaComponent(0.6)
            text(row.text, font, col, NSRect(x: x, y: r.minY, width: right - x, height: r.height))
        }
    }

    static func globeImage(color: NSColor) -> NSImage? {
        let cfg = NSImage.SymbolConfiguration(pointSize: 10.5, weight: .medium)
            .applying(NSImage.SymbolConfiguration(paletteColors: [color]))
        return NSImage(systemSymbolName: "globe", accessibilityDescription: "remote")?.withSymbolConfiguration(cfg)
    }

    static func splitImage(_ kind: TabBarView.Split, color: NSColor) -> NSImage? {
        let name: String
        switch kind {
        case .none: return nil
        case .sideBySide: name = "rectangle.split.2x1"
        case .stacked: name = "rectangle.split.1x2"
        }
        let cfg = NSImage.SymbolConfiguration(pointSize: 11, weight: .medium)
            .applying(NSImage.SymbolConfiguration(paletteColors: [color]))
        return NSImage(systemSymbolName: name, accessibilityDescription: "split")?.withSymbolConfiguration(cfg)
    }

    // MARK: クリック

    override func mouseDown(with e: NSEvent) {
        let p = convert(e.locationInWindow, from: nil)
        if style == .sidebar && p.y < topInset - 2 {      // 信号ボタンの行はウィンドウ移動
            window?.performDrag(with: e)
            return
        }
        guard p.y >= topInset else { return }
        for (r, a) in hits.reversed() where r.contains(p) {
            // アイコンは、ダブルクリックのときだけアイコンを替える（1回目はふつうにタブを選ぶ）
            if case .icon(let i) = a, e.clickCount != 2 {
                onAction?(.select(i))
            } else {
                onAction?(a)
            }
            return
        }
    }
}

// MARK: - ⌘L ののぞき見

final class AgentPeekView: NSView {
    let list = AgentListView(style: .peek)
    var onClose: (() -> Void)?
    var bg: NSColor = .black
    var fg: NSColor = .white
    var header = ""

    override init(frame: NSRect) {
        super.init(frame: frame)
        addSubview(list)
    }
    required init?(coder: NSCoder) { fatalError("not supported") }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// まん中のパネル。カードが1列ならパネルも細くして、カードがまん中に来るように
    private var panel: NSRect {
        let w = max(200, min(list.columns == 1 ? 400 : 760, bounds.width - 48))
        let h = max(100, min(bounds.height - 48, list.contentHeight(width: w - 32) + 68))
        return NSRect(x: (bounds.width - w) / 2, y: (bounds.height - h) / 2, width: w, height: h)
    }

    /// カードの数や大きさが変わったら、並べ直す
    func place() {
        let p = panel
        list.frame = NSRect(x: p.minX + 16, y: p.minY + 50, width: p.width - 32, height: p.height - 68)
        needsDisplay = true
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        place()
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(0.35).setFill()
        bounds.fill()
        let p = panel
        let shape = NSBezierPath(roundedRect: p, xRadius: 18, yRadius: 18)
        bg.withAlphaComponent(0.96).setFill()
        shape.fill()
        shape.lineWidth = 1
        fg.withAlphaComponent(0.14).setStroke()
        shape.stroke()
        let title = NSMutableAttributedString(string: "✦ Agents", attributes: [
            .font: NSFont.systemFont(ofSize: 14, weight: .bold), .foregroundColor: fg])
        title.append(NSAttributedString(string: "   " + header, attributes: [
            .font: NSFont.systemFont(ofSize: 12), .foregroundColor: fg.withAlphaComponent(0.6)]))
        title.draw(with: NSRect(x: p.minX + 20, y: p.minY + 18, width: p.width - 40, height: 20), options: [.usesLineFragmentOrigin])
    }

    override func mouseDown(with e: NSEvent) {
        if !panel.contains(convert(e.locationInWindow, from: nil)) { onClose?() }
    }

    override func keyDown(with e: NSEvent) {
        switch e.keyCode {
        case 53: onClose?()                                  // Esc
        case 123: list.moveCursor(-1)                        // ←
        case 124: list.moveCursor(1)                         // →
        case 125: list.moveCursor(list.columns)              // ↓
        case 126: list.moveCursor(-list.columns)             // ↑
        case 36, 76: list.activateCursor()                   // Return・テンキーの Enter
        default: super.keyDown(with: e)
        }
    }
}
