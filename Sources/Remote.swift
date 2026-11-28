import AppKit

// MARK: - リモートの接続（ssh・mosh・telnet・et）
//
// 前面で ssh などが動いていたら、つないでいる先（ユーザー・ホスト・ポート）を引数から読み取って、タブに出す。

enum RemoteKind: String, CaseIterable {
    case ssh, mosh, telnet, et

    var title: String {
        switch self {
        case .ssh: return "SSH"
        case .mosh: return "Mosh"
        case .telnet: return "Telnet"
        case .et: return "ET"
        }
    }

    /// バッジの色（AI のバッジと見分けやすいミント）
    var badgeColor: NSColor { NSColor(srgbRed: 0.62, green: 0.94, blue: 0.80, alpha: 1) }
}

/// つないでいるあいだの地球のしるしの明滅（ふわんふわん、ゆっくり）。タブバーと AI モードの一覧で同じ速さ
enum RemoteGlow {
    /// 0.7〜1 の明るさ（暗くなりすぎないように）
    static var alpha: CGFloat { CGFloat(0.7 + 0.3 * (0.5 + 0.5 * sin(CACurrentMediaTime() * 2.2))) }

    /// アイコン・地球・名前のあいだに足す空き（ふつうの空白より少しだけ広く）
    static let extraGap: CGFloat = 1.5

    /// SF Symbols の地球の絵は、左右に絵の幅の 1 割ほど余白がある（見た目の幅をそろえるときに引く）
    static func inset(_ width: CGFloat) -> CGFloat { width * 0.096 }
}

struct RemoteSession: Equatable {
    let kind: RemoteKind
    let host: String
    var user = ""
    var port = ""

    /// 前面のプロセスの名前と引数から読み取る。リモートの接続でなければ nil
    static func detect(name: String, args: [String]) -> RemoteSession? {
        func base(_ s: String) -> String { (s as NSString).lastPathComponent.lowercased() }
        let n = base(name)
        let rest = Array(args.dropFirst())       // 先頭は実行ファイル
        switch n {
        case "ssh", "autossh":
            return ssh(rest, kind: .ssh)
        case "telnet":
            return telnet(rest)
        case "et":
            return ssh(rest, kind: .et, valueOpts: "cjlprtx")
        case "mosh-client":
            // mosh-client -# 'もとの引数' | IP ポート
            if let i = rest.firstIndex(of: "-#"), i + 1 < rest.count {
                return mosh(rest[i + 1].split(separator: " ").map(String.init))
            }
            return nil
        default:
            // mosh は perl のスクリプトなので、引数の中のスクリプトの名前で見分ける（mosh-client に替わるまでのあいだ）
            if let i = rest.firstIndex(where: { base($0) == "mosh" }) { return mosh(Array(rest[(i + 1)...])) }
            return nil
        }
    }

    /// 値をとるオプション（ssh の man ページから）
    private static let sshValueOpts = "BbcDEeFIiJLlmOoPpQRSWw"

    private static func ssh(_ args: [String], kind: RemoteKind, valueOpts: String = sshValueOpts) -> RemoteSession? {
        var user = "", port = "", dest = ""
        var i = 0
        while i < args.count {
            let a = args[i]
            if a == "--" { if i + 1 < args.count { dest = args[i + 1] }; break }
            guard a.hasPrefix("-"), a.count > 1 else { dest = a; break }
            // -v -p 22 / -p22 / -vp 22 のようにまとめて書かれていても読む
            let flags = Array(a.dropFirst())
            for (j, c) in flags.enumerated() where valueOpts.contains(c) {
                let inline = String(flags[(j + 1)...])
                var v = inline
                if inline.isEmpty { i += 1; v = i < args.count ? args[i] : "" }
                if c == "p" { port = v }
                if c == "l" { user = v }
                if c == "o" {      // -o Port=2222 / -o User=me
                    let kv = v.split(whereSeparator: { $0 == "=" || $0 == " " }).map(String.init)
                    if kv.count == 2 {
                        if kv[0].lowercased() == "port" { port = kv[1] }
                        if kv[0].lowercased() == "user" { user = kv[1] }
                    }
                }
                break
            }
            i += 1
        }
        guard var d = Optional(dest), !d.isEmpty else { return nil }
        if d.lowercased().hasPrefix("ssh://") { d = String(d.dropFirst(6)) }
        if let at = d.lastIndex(of: "@") {
            user = String(d[..<at])
            d = String(d[d.index(after: at)...])
        }
        // ssh://host:2222 や et の host:8080（IPv6 の [::1] はそのまま）
        if !d.hasPrefix("["), d.filter({ $0 == ":" }).count == 1, let c = d.firstIndex(of: ":") {
            let p = String(d[d.index(after: c)...])
            if !p.isEmpty, p.allSatisfy(\.isNumber) { port = p }
            d = String(d[..<c])
        }
        d = d.trimmingCharacters(in: CharacterSet(charactersIn: "[]/"))
        guard !d.isEmpty else { return nil }
        return RemoteSession(kind: kind, host: d, user: user, port: port)
    }

    private static func telnet(_ args: [String]) -> RemoteSession? {
        var user = ""
        var plain: [String] = []
        var i = 0
        while i < args.count {
            let a = args[i]
            if a.hasPrefix("-"), a.count > 1 {
                let c = a.dropFirst().first!
                if "beklnSsX".contains(c) {
                    var v = String(a.dropFirst(2))
                    if v.isEmpty { i += 1; v = i < args.count ? args[i] : "" }
                    if c == "l" { user = v }
                }
            } else {
                plain.append(a)
            }
            i += 1
        }
        guard let host = plain.first else { return nil }
        return RemoteSession(kind: .telnet, host: host, user: user, port: plain.count > 1 ? plain[1] : "")
    }

    private static func mosh(_ args: [String]) -> RemoteSession? {
        // --ssh="ssh -p 2222" のような値つきのオプションは読み飛ばして、最初の宛て先だけ見る
        var i = 0
        var port = ""
        while i < args.count {
            let a = args[i]
            if a == "--" { i += 1; break }
            if a.hasPrefix("-") {
                if !a.contains("="), ["-p", "--port", "--ssh", "--server", "--predict", "--family", "--bind-server", "--experimental-remote-ip"].contains(a) {
                    i += 1
                    if a == "-p" || a == "--port", i < args.count { port = args[i] }
                }
                i += 1
                continue
            }
            break
        }
        guard i < args.count, var r = ssh([args[i]], kind: .mosh) else { return nil }
        if r.port.isEmpty { r.port = port }
        return r
    }
}
