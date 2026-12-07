import SwiftUI
import AppKit

// OpenCodeCat — 桌面浮标猫咪，用量监控
// 可拖动、悬停展开指标、点击查看详情

// MARK: - Data

/// 不同中转 API 字段不一定齐（有的缺 status/resetsAt、percent 给整数），解码时全部容错
struct UsageWindow: Codable, Equatable {
    var status: String = ""
    var percent: Double = 0
    var resetsAt: String = ""
    /// 额外说明（如 Command Code 的 "$0.59 / $14.00"），不参与解码
    var detail: String = ""

    enum CodingKeys: String, CodingKey { case status, percent, resetsAt }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        status = (try? c.decode(String.self, forKey: .status)) ?? ""
        if let d = try? c.decode(Double.self, forKey: .percent) {
            percent = d
        } else if let i = try? c.decode(Int.self, forKey: .percent) {
            percent = Double(i)
        } else if let s = try? c.decode(String.self, forKey: .percent) {
            let cleaned = s.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "%", with: "")
            if let d = Double(cleaned) { percent = d }
        }
        // 有些中转返回 0-1 小数（如 0.96 表示 96%），统一归一到 0-100
        // 注意：官方 /zen/go/v1/usage 返回的是 0-100 整数，1 表示 1%，必须保留
        if percent > 0, percent < 1 { percent *= 100 }
        resetsAt = (try? c.decode(String.self, forKey: .resetsAt)) ?? ""
    }
}

struct UsageResponse: Codable {
    let usage: [String: UsageWindow]
}

/// 兼容多种回包形状：{"usage":{...}} / {"data":{"usage":{...}}} / 顶层直接就是各窗口
func parseUsage(_ data: Data) -> [String: UsageWindow]? {
    guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
    let dec = JSONDecoder()
    func windows(_ obj: Any?) -> [String: UsageWindow]? {
        guard let obj, JSONSerialization.isValidJSONObject(obj),
              let d = try? JSONSerialization.data(withJSONObject: obj),
              let m = try? dec.decode([String: UsageWindow].self, from: d),
              !m.isEmpty else { return nil }
        return m
    }
    if let u = windows(json["usage"]) { return u }
    if let dataObj = json["data"] as? [String: Any], let u = windows(dataObj["usage"]) { return u }
    let keys = Set(json.keys)
    if keys.contains("rolling") || keys.contains("weekly") || keys.contains("monthly") {
        return windows(json)
    }
    return nil
}

// MARK: - Language

/// 界面语言：T("中文", "English")。存在偏好设置 opencodecat.lang；没设过就跟系统语言
enum Lang {
    nonisolated(unsafe) static var en: Bool = {
        if let v = UserDefaults.standard.string(forKey: "opencodecat.lang") { return v == "en" }
        return !(Locale.preferredLanguages.first ?? "en").hasPrefix("zh")
    }()
}

func T(_ zh: String, _ en: String) -> String { Lang.en ? en : zh }

// MARK: - Command Code

/// 渠道类型：OpenCode（含任意兼容的中转）/ Command Code / Claude Code / Codex
enum ProviderKind: String, CaseIterable {
    case openCode = "opencode"
    case commandCode = "commandcode"
    case claude = "claude"
    case codex = "codex"

    var title: String {
        switch self {
        case .openCode: return "OpenCode"
        case .commandCode: return "Command Code"
        case .claude: return "Claude"
        case .codex: return "Codex"
        }
    }
    var defaultName: String {
        switch self {
        case .openCode: return "OpenCode Go"
        case .commandCode: return "Command Code"
        case .claude: return "Claude Code"
        case .codex: return "Codex"
        }
    }
    var defaultEndpoint: String {
        switch self {
        case .openCode: return "https://opencode.ai/zen/go/v1/usage"
        case .commandCode: return "https://api.commandcode.ai"
        case .claude: return "https://api.anthropic.com/api/oauth/usage"
        case .codex: return "https://chatgpt.com/backend-api/wham/usage"
        }
    }
    /// Claude / Codex 用命令行自己的登录，不填 key；也没有月度额度
    var usesLogin: Bool { self == .claude || self == .codex }
    /// 面板保存的 key 写在这个文件里（600 权限）；登录类没有
    var keyFile: String {
        switch self {
        case .openCode: return NSHomeDirectory() + "/.opencode-usage-key"
        case .commandCode: return NSHomeDirectory() + "/.opencodecat-commandcode-key"
        default: return ""
        }
    }
    var envName: String {
        switch self {
        case .openCode: return "OPENCODE_GO_API_KEY"
        case .commandCode: return "COMMANDCODE_API_KEY"
        case .claude: return "CLAUDE_CODE_OAUTH_TOKEN"
        case .codex: return ""
        }
    }
}

/// Command Code 各套餐的月额度（美元）。官方接口只给剩余额度，没有上限，
/// 这张表来自社区工具 cmd-usage（cmduse-core）；不在表里的套餐不显示月度。
let commandCodePlanCaps: [String: Double] = [
    "individual-go": 10, "individual-goat": 70, "individual-pro": 80,
    "individual-max-10": 150, "individual-max-20": 300, "teams-pro": 40,
]

/// 毫秒时间戳 → ISO 字符串；0 / 过小的值是"没有重置时间"，返回空
func isoFromEpochMs(_ any: Any?) -> String {
    let ms: Double?
    if let d = any as? Double { ms = d } else if let n = any as? NSNumber { ms = n.doubleValue }
    else if let s = any as? String { ms = Double(s) } else { ms = nil }
    guard let ms, ms >= 1_000_000_000_000 else { return "" }
    return ResetsFormat.isoPlain.string(from: Date(timeIntervalSince1970: ms / 1000))
}

func money(_ v: Double) -> String { String(format: "$%.2f", v) }

/// 解析 Command Code 的 /alpha/billing/credits（必需）和 /alpha/billing/subscriptions（可选）
/// credits: {"credits":{"monthlyCredits":63.03,...},"windowLimits":{"fiveHour":{"used":0.59,"cap":14,"resetAt":<ms>},"weekly":{...}}}
/// subscriptions: {"data":{"status":"active","planId":"individual-goat","currentPeriodEnd":"…"}}
func parseCommandCode(credits: Data, subscriptions: Data?) -> [String: UsageWindow]? {
    guard let c = try? JSONSerialization.jsonObject(with: credits) as? [String: Any],
          let cr = c["credits"] as? [String: Any] else { return nil }
    var out: [String: UsageWindow] = [:]
    let limits = c["windowLimits"] as? [String: Any] ?? [:]
    for (src, dst) in [("fiveHour", "rolling"), ("weekly", "weekly")] {
        guard let w = limits[src] as? [String: Any],
              let used = (w["used"] as? NSNumber)?.doubleValue,
              let cap = (w["cap"] as? NSNumber)?.doubleValue, cap > 0 else { continue }
        var u = UsageWindow()
        u.percent = used / cap * 100
        if (w["exceeded"] as? Bool) == true { u.percent = max(u.percent, 100) }
        u.resetsAt = isoFromEpochMs(w["resetAt"])
        u.detail = "\(money(used)) / \(money(cap))"
        out[dst] = u
    }
    if let subs = subscriptions,
       let s = try? JSONSerialization.jsonObject(with: subs) as? [String: Any],
       let d = s["data"] as? [String: Any],
       let plan = d["planId"] as? String, let cap = commandCodePlanCaps[plan],
       let remaining = (cr["monthlyCredits"] as? NSNumber)?.doubleValue {
        let used = min(max(cap - remaining, 0), cap)
        var u = UsageWindow()
        u.percent = used / cap * 100
        u.resetsAt = d["currentPeriodEnd"] as? String ?? ""
        u.detail = "\(money(used)) / \(money(cap))"
        out["monthly"] = u
    }
    return out.isEmpty ? nil : out
}

/// 非 200 回包里的错误说明：{"error":{"message"}} / {"message"} / {"error":"…"}
func errorDetail(_ data: Data?) -> String? {
    guard let data, let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
    if let e = j["error"] as? [String: Any], let m = e["message"] as? String { return m }
    if let m = j["message"] as? String { return m }
    return j["error"] as? String
}

/// 读 Command Code 命令行登录后写的 ~/.commandcode/auth.json（{"apiKey": "…"}）
func commandCodeCliKey() -> String {
    let p = NSHomeDirectory() + "/.commandcode/auth.json"
    guard let d = FileManager.default.contents(atPath: p),
          let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
          let k = j["apiKey"] as? String else { return "" }
    return k.trimmingCharacters(in: .whitespacesAndNewlines)
}

// MARK: - Claude / Codex（只读命令行的登录；不保存、不上传、也不替它刷新）

struct CliLogin {
    var token: String
    var accountId: String = ""
    var expired = false
}

/// {"claudeAiOauth":{"accessToken":"…","expiresAt":<ms>}}（文件和钥匙串里是同一个形状）
func claudeLoginFromJson(_ data: Data, now: Date = Date()) -> CliLogin? {
    guard let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let o = j["claudeAiOauth"] as? [String: Any],
          let t = (o["accessToken"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
    var l = CliLogin(token: t)
    if let ms = (o["expiresAt"] as? NSNumber)?.doubleValue {
        l.expired = Date(timeIntervalSince1970: ms / 1000) < now
    }
    return l
}

/// macOS 上 Claude Code 把登录放在钥匙串（服务名 "Claude Code-credentials"），
/// 旧版本 / Linux 放在 ~/.claude/.credentials.json；都没有再看环境变量
func claudeLogin() -> CliLogin? {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/security")
    p.arguments = ["find-generic-password", "-s", "Claude Code-credentials", "-w"]
    let out = Pipe()
    p.standardOutput = out
    p.standardError = FileHandle.nullDevice
    if (try? p.run()) != nil {
        let d = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        if p.terminationStatus == 0, let l = claudeLoginFromJson(d) { return l }
    }
    if let d = FileManager.default.contents(atPath: NSHomeDirectory() + "/.claude/.credentials.json"),
       let l = claudeLoginFromJson(d) { return l }
    if let e = ProcessInfo.processInfo.environment["CLAUDE_CODE_OAUTH_TOKEN"], !e.isEmpty {
        return CliLogin(token: e.trimmingCharacters(in: .whitespacesAndNewlines))
    }
    return nil
}

/// {"tokens":{"access_token":"…","account_id":"…"}}；只用 API key 登录的没有 tokens，也就没有用量窗口
func codexLoginFromJson(_ data: Data) -> CliLogin? {
    guard let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let t = j["tokens"] as? [String: Any],
          let a = (t["access_token"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !a.isEmpty else { return nil }
    return CliLogin(token: a, accountId: (t["account_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
}

func codexLogin() -> CliLogin? {
    let env = ProcessInfo.processInfo.environment["CODEX_HOME"] ?? ""
    let dir = env.isEmpty ? NSHomeDirectory() + "/.codex" : env
    guard let d = FileManager.default.contents(atPath: dir + "/auth.json") else { return nil }
    return codexLoginFromJson(d)
}

func cliLogin(_ k: ProviderKind) -> CliLogin? {
    switch k {
    case .claude: return claudeLogin()
    case .codex: return codexLogin()
    default: return nil
    }
}

/// /api/oauth/usage：{"five_hour":{"utilization":0-100,"resets_at":"ISO"|null},"seven_day":{…}}
func parseClaude(_ data: Data) -> [String: UsageWindow]? {
    guard let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
    var out: [String: UsageWindow] = [:]
    for (src, dst) in [("five_hour", "rolling"), ("seven_day", "weekly")] {
        guard let w = j[src] as? [String: Any], let p = (w["utilization"] as? NSNumber)?.doubleValue else { continue }
        var u = UsageWindow()
        u.percent = p
        u.resetsAt = w["resets_at"] as? String ?? ""
        out[dst] = u
    }
    return out.isEmpty ? nil : out
}

/// /backend-api/wham/usage：{"rate_limit":{"primary_window":{"used_percent","limit_window_seconds","reset_at":<秒>},"secondary_window":{…}}}
/// 不超过 6 小时的窗口算 5 小时条，更长的算每周
func parseCodex(_ data: Data) -> [String: UsageWindow]? {
    guard let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let rl = (j["rate_limit"] ?? j["rateLimit"]) as? [String: Any] else { return nil }
    var out: [String: UsageWindow] = [:]
    for name in ["primary_window", "secondary_window"] {
        guard let w = rl[name] as? [String: Any], let p = (w["used_percent"] as? NSNumber)?.doubleValue else { continue }
        var u = UsageWindow()
        u.percent = p
        if let s = (w["reset_at"] as? NSNumber)?.doubleValue { u.resetsAt = isoFromEpochMs(s * 1000) }
        let short = (w["limit_window_seconds"] as? NSNumber).map { $0.doubleValue <= 6 * 3600 } ?? (name == "primary_window")
        if short && out["rolling"] == nil { out["rolling"] = u } else if out["weekly"] == nil { out["weekly"] = u }
    }
    return out.isEmpty ? nil : out
}

func readKeyFile(_ path: String) -> String {
    if path.isEmpty { return "" }
    return (try? String(contentsOfFile: path, encoding: .utf8))?
        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
}

func writeKeyFile(_ path: String, _ key: String) {
    FileManager.default.createFile(atPath: path, contents: Data(key.utf8),
                                   attributes: [.posixPermissions: 0o600])
    try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
}

@MainActor
final class UsageFetcher: ObservableObject, @unchecked Sendable {
    @Published var rolling: UsageWindow?
    @Published var weekly: UsageWindow?
    @Published var monthly: UsageWindow?
    @Published var error: String?
    @Published var lastUpdated: Date?
    /// 渠道类型 / 名称 / 用量接口地址：详情面板 ⚙ 里可改
    @Published var kind: ProviderKind = .openCode
    @Published var providerName: String = ProviderKind.openCode.defaultName
    @Published var endpoint: String = ProviderKind.openCode.defaultEndpoint

    private var timer: Timer?
    /// 每次请求编号：换渠道 / 连点刷新时，晚到的旧回包直接丢掉
    private var fetchSeq = 0
    /// 整个程序共用一个会话（以前每 60 秒新建一个且不释放，内存会慢慢涨）
    private let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        cfg.urlCache = nil
        cfg.timeoutIntervalForRequest = 15
        return URLSession(configuration: cfg)
    }()
    private let kindKey = "opencodecat.provider.kind"
    func nameKey(_ k: ProviderKind) -> String {
        switch k {
        case .openCode: return "opencodecat.provider.name"
        case .commandCode: return "opencodecat.cc.name"
        default: return "opencodecat.\(k.rawValue).name"
        }
    }
    func endpointKey(_ k: ProviderKind) -> String {
        switch k {
        case .openCode: return "opencodecat.provider.endpoint"
        case .commandCode: return "opencodecat.cc.endpoint"
        default: return "opencodecat.\(k.rawValue).endpoint"
        }
    }

    init() {
        migrateOldKeys()
        let ud = UserDefaults.standard
        if let k = ud.string(forKey: kindKey).flatMap(ProviderKind.init(rawValue:)) { kind = k }
        loadProvider(kind)
        fetch()
        let t = Timer(timeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.fetch() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    /// 旧版本把 key 明文放在偏好设置（plist）里；搬进 600 权限的文件后从偏好设置删掉
    private func migrateOldKeys() {
        let ud = UserDefaults.standard
        for old in ["opencodecat.provider.apikey", "opencode-usage.apikey"] {
            if let k = ud.string(forKey: old)?.trimmingCharacters(in: .whitespacesAndNewlines), !k.isEmpty,
               readKeyFile(ProviderKind.openCode.keyFile).isEmpty {
                writeKeyFile(ProviderKind.openCode.keyFile, k)
            }
            ud.removeObject(forKey: old)
        }
    }

    private func loadProvider(_ k: ProviderKind) {
        let ud = UserDefaults.standard
        providerName = ud.string(forKey: nameKey(k)).flatMap { $0.isEmpty ? nil : $0 } ?? k.defaultName
        endpoint = ud.string(forKey: endpointKey(k)).flatMap { $0.isEmpty ? nil : $0 } ?? k.defaultEndpoint
    }

    /// 面板里保存过的 key（只读文件，不含环境变量）
    func savedKey(for k: ProviderKind) -> String { readKeyFile(k.keyFile) }

    /// key 优先级：面板保存的文件 > 环境变量 >（Command Code）命令行登录文件
    func apiKey(for k: ProviderKind) -> String {
        if k.usesLogin { return cliLogin(k)?.token ?? "" }
        let f = readKeyFile(k.keyFile)
        if !f.isEmpty { return f }
        if let e = ProcessInfo.processInfo.environment[k.envName], !e.isEmpty { return e }
        return k == .commandCode ? commandCodeCliKey() : ""
    }
    var apiKey: String { apiKey(for: kind) }

    var endpointHost: String { URL(string: endpoint)?.host ?? T("地址无效", "invalid address") }

    private func request(_ url: URL, key: String, kind: ProviderKind = .openCode, accountId: String = "") -> URLRequest {
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 15)
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        if kind == .claude { req.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta") }
        if kind == .codex {
            req.setValue("codex-cli", forHTTPHeaderField: "User-Agent")
            req.setValue("codex", forHTTPHeaderField: "OAI-Product-Sku")
            if !accountId.isEmpty { req.setValue(accountId, forHTTPHeaderField: "ChatGPT-Account-ID") }
        }
        req.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        req.setValue("no-cache", forHTTPHeaderField: "Pragma")
        req.setValue(UUID().uuidString, forHTTPHeaderField: "X-Request-Nonce")
        return req
    }

    /// 在 URL 后加随机 query 击穿 URLCache / CDN 缓存（旧 96% 不更新多为命中缓存）
    private func bust(_ s: String) -> URL? {
        guard var comps = URLComponents(string: s),
              let scheme = comps.scheme?.lowercased(), ["http", "https"].contains(scheme) else { return nil }
        var q = comps.queryItems ?? []
        q.append(URLQueryItem(name: "_t", value: String(Int(Date().timeIntervalSince1970 * 1000))))
        comps.queryItems = q
        return comps.url
    }

    private func fail(_ msg: String) {
        error = msg
        lastUpdated = Date()
    }

    private func httpError(_ data: Data?, _ resp: URLResponse?, _ err: Error?) -> String {
        let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
        if code == 401 && kind == .claude {
            return T("Claude 登录已失效：在终端运行一次 claude 即可刷新", "Claude login expired: run claude once in a terminal to refresh it")
        }
        if code == 401 && kind == .codex {
            return T("Codex 登录已失效：在终端运行一次 codex 即可刷新", "Codex login expired: run codex once in a terminal to refresh it")
        }
        let base = err?.localizedDescription ?? "HTTP \(code)" + T("（\(endpointHost)）", " (\(endpointHost))")
        if let d = errorDetail(data) { return "\(base): \(d)" }
        return base
    }

    private func apply(_ usage: [String: UsageWindow]) {
        rolling = usage["rolling"]
        weekly = usage["weekly"]
        monthly = usage["monthly"]
        error = nil
        lastUpdated = Date()
    }

    func fetch() {
        fetchSeq += 1
        let seq = fetchSeq
        if kind.usesLogin { fetchLogin(seq); return }
        let key = apiKey
        guard !key.isEmpty else {
            fail(kind == .openCode
                 ? T("未找到 key（点详情面板 ⚙ 填写，或写入 ~/.opencode-usage-key）", "No key found (click ⚙ in the panel, or write it to ~/.opencode-usage-key)")
                 : T("未找到 key（点详情面板 ⚙ 填写，或先在终端运行 cmd login）", "No key found (click ⚙ in the panel, or run cmd login in a terminal first)"))
            return
        }
        let base = endpoint.hasSuffix("/") ? String(endpoint.dropLast()) : endpoint
        let first = kind == .openCode ? bust(endpoint) : bust(base + "/alpha/billing/credits")
        guard let url = first else {
            fail(T("接口地址无效：", "Invalid address: ") + endpoint)
            return
        }
        let kindNow = kind
        session.dataTask(with: request(url, key: key)) { [weak self] data, resp, err in
            Task { @MainActor in
                guard let self, seq == self.fetchSeq else { return }
                guard let http = resp as? HTTPURLResponse, http.statusCode == 200, let data else {
                    self.fail(self.httpError(data, resp, err))
                    return
                }
                if kindNow == .openCode {
                    if let usage = parseUsage(data) {
                        self.apply(usage)
                    } else {
                        // 200 但结构对不上，露出原始片段便于排查新回包形状
                        let snippet = String(data: data.prefix(300), encoding: .utf8) ?? ""
                        self.fail(T("用量解析失败（\(self.endpointHost)）：", "Could not read usage (\(self.endpointHost)): ") + snippet)
                    }
                    return
                }
                // Command Code：再拿一次订阅信息算月度；失败不影响 5 小时 / 周
                guard let subsURL = self.bust(base + "/alpha/billing/subscriptions") else { return }
                self.session.dataTask(with: self.request(subsURL, key: key)) { [weak self] sdata, sresp, _ in
                    let ok = (sresp as? HTTPURLResponse)?.statusCode == 200
                    Task { @MainActor in
                        guard let self, seq == self.fetchSeq else { return }
                        if let usage = parseCommandCode(credits: data, subscriptions: ok ? sdata : nil) {
                            self.apply(usage)
                        } else {
                            let snippet = String(data: data.prefix(300), encoding: .utf8) ?? ""
                            self.fail(T("用量解析失败（\(self.endpointHost)）：", "Could not read usage (\(self.endpointHost)): ") + snippet)
                        }
                    }
                }.resume()
            }
        }.resume()
    }

    /// Claude / Codex：读命令行登录，带上各自要求的请求头。登录过期只提示，不替它刷新
    /// （刷新会换掉命令行自己的登录，让它掉线）
    private func fetchLogin(_ seq: Int) {
        let k = kind
        guard let login = cliLogin(k) else {
            fail(k == .claude
                 ? T("没找到 Claude Code 登录：先在终端运行 claude 并登录", "No Claude Code login found: run claude in a terminal and sign in")
                 : T("没找到 Codex 登录：先在终端运行 codex 并用 ChatGPT 账号登录", "No Codex login found: run codex in a terminal and sign in with ChatGPT"))
            return
        }
        if login.expired {
            fail(T("Claude 登录已过期：在终端运行一次 claude 即可刷新", "Claude login expired: run claude once in a terminal to refresh it"))
            return
        }
        guard let url = URL(string: endpoint), ["http", "https"].contains(url.scheme?.lowercased() ?? "") else {
            fail(T("接口地址无效：", "Invalid address: ") + endpoint)
            return
        }
        session.dataTask(with: request(url, key: login.token, kind: k, accountId: login.accountId)) { [weak self] data, resp, err in
            Task { @MainActor in
                guard let self, seq == self.fetchSeq else { return }
                guard let http = resp as? HTTPURLResponse, http.statusCode == 200, let data else {
                    self.fail(self.httpError(data, resp, err))
                    return
                }
                if let usage = k == .claude ? parseClaude(data) : parseCodex(data) {
                    self.apply(usage)
                } else {
                    self.fail(k == .claude
                              ? T("Claude 没有返回用量（企业 / API 账号没有这些额度）", "Claude returned no usage (Enterprise / API accounts have no such limits)")
                              : T("Codex 没有返回用量（用 API key 登录的没有这些额度）", "Codex returned no usage (API-key logins have no such limits)"))
                }
            }
        }.resume()
    }

    /// 面板保存：类型/名称/地址存偏好设置；key 非空则写进该类型的 600 文件，
    /// 为空表示"不更换"（不会把环境变量里的 key 复制进文件）
    func saveProvider(kind k: ProviderKind, name: String, endpoint: String, key: String) {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let e = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        if !e.isEmpty {
            guard let u = URL(string: e), ["http", "https"].contains(u.scheme?.lowercased()) else {
                self.error = T("接口地址无效：", "Invalid address: ") + e
                return
            }
        }
        let ud = UserDefaults.standard
        ud.set(k.rawValue, forKey: kindKey)
        if !n.isEmpty { ud.set(n, forKey: nameKey(k)) }
        if !e.isEmpty { ud.set(e, forKey: endpointKey(k)) }
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if !key.isEmpty && !k.usesLogin { writeKeyFile(k.keyFile, key) }
        kind = k
        loadProvider(k)
        // 换地址/key 后清旧数据重拉
        rolling = nil; weekly = nil; monthly = nil
        fetch()
    }

    /// 恢复默认：当前类型的名称 / 地址回到默认，并删掉面板保存的 key 文件
    func resetProvider() {
        let ud = UserDefaults.standard
        ud.removeObject(forKey: nameKey(kind))
        ud.removeObject(forKey: endpointKey(kind))
        if !kind.usesLogin { try? FileManager.default.removeItem(atPath: kind.keyFile) }
        loadProvider(kind)
        rolling = nil; weekly = nil; monthly = nil
        fetch()
    }

    /// 语言切换：改 Lang.en 并发布一次变化，让浮标和面板重画
    @Published var english: Bool = Lang.en
    func toggleLanguage() {
        Lang.en.toggle()
        UserDefaults.standard.set(Lang.en ? "en" : "zh", forKey: "opencodecat.lang")
        english = Lang.en
    }

    /// 浮标上那个大数字：有月度看月度，没有就看周 / 5 小时
    var headline: UsageWindow? { monthly ?? weekly ?? rolling }
}

func levelColor(_ p: Double) -> Color {
    p >= 90 ? .red : (p >= 70 ? .orange : (p >= 40 ? .yellow : .green))
}

/// 复用 formatter 实例，避免频繁创建
enum ResetsFormat {
    nonisolated(unsafe) static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    nonisolated(unsafe) static let isoPlain = ISO8601DateFormatter()
    nonisolated(unsafe) static let rel: RelativeDateTimeFormatter = {
        let r = RelativeDateTimeFormatter()
        r.unitsStyle = .abbreviated
        r.locale = Locale(identifier: "zh_CN")
        return r
    }()
    nonisolated(unsafe) static let day: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm"
        return f
    }()
}

func resetsText(_ w: UsageWindow?) -> String {
    guard let w else { return "?" }
    guard let d = ResetsFormat.iso.date(from: w.resetsAt)
        ?? ResetsFormat.isoPlain.date(from: w.resetsAt) else { return "?" }
    let abs = ResetsFormat.day.string(from: d)
    let days = Int(d.timeIntervalSinceNow / 86400)
    if days > 0 { return abs + T(" · 剩\(days)天", " · \(days)d left") }
    return abs
}

/// 月度剩余整天数（外层浮标用）：无数据/解析失败返回 nil
func resetsDays(_ w: UsageWindow?) -> Int? {
    guard let w,
          let d = ResetsFormat.iso.date(from: w.resetsAt)
              ?? ResetsFormat.isoPlain.date(from: w.resetsAt) else { return nil }
    let days = Int(d.timeIntervalSinceNow / 86400)
    return days >= 0 ? days : nil
}

/// 剩余天数颜色：>10天绿 / 4–10天橙 / ≤3天红
func resetsDaysColor(_ days: Int?) -> Color {
    guard let days else { return .secondary }
    if days <= 3 { return .red }
    if days <= 10 { return .orange }
    return .green
}

// MARK: - Cat frames

func loadCatFrames() -> [NSImage] {
    var out: [NSImage] = []
    for i in 0...4 {
        let exe = CommandLine.arguments.first ?? ""
        let dir = (exe as NSString).deletingLastPathComponent
        // .app 里在 Contents/Resources；swift run / swift build 时在 SwiftPM 生成的资源包里
        var paths = ["\(dir)/frame\(i).png", "\(dir)/CatFrames/frame\(i).png",
                     "\(dir)/../Resources/frame\(i).png"]
        let bundles = ((try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []).filter { $0.hasSuffix(".bundle") }
        for b in bundles {
            paths.append("\(dir)/\(b)/CatFrames/frame\(i).png")
            paths.append("\(dir)/\(b)/Contents/Resources/CatFrames/frame\(i).png")
        }
        if let r = Bundle.main.resourcePath { paths.append("\(r)/frame\(i).png") }
        for path in paths {
            if let img = NSImage(contentsOfFile: path) { out.append(img); break }
        }
    }
    return out
}

// MARK: - Floating capsule widget (桌面浮标)

struct CatWidget: View {
    @ObservedObject var fetcher: UsageFetcher
    var frames: [NSImage]
    var onTap: () -> Void
    var onRefresh: () -> Void
    var onResetPosition: () -> Void
    var onHide: () -> Void
    var onQuit: () -> Void
    /// hover 状态变化时通知 Controller 做窗口展开/收起（避免内容被固定窗口裁掉）
    var onHoverSize: (Bool) -> Void
    /// 拖动总位移（SwiftUI global 坐标，y 向下为正）；Controller 按鼠标抓取偏移做绝对定位
    var onDragStarted: () -> Void
    var onDragChanged: (CGSize) -> Void
    var onDragEnded: (Bool) -> Void

    @State private var hover = false
    @State private var frameIndex = 0
    /// 拖拽中标记：锁 hover 内容切换（避免窗口尺寸跳变吃位移），并用于区分点击/拖拽
    @State private var dragging = false
    @State private var dragMoved: CGFloat = 0
    /// 拖拽中强制按常态显示，hover 展开只在静止时生效
    private var effectiveHover: Bool { hover && !dragging }
    private let animTick = Timer.publish(every: 0.28, on: .main, in: .common).autoconnect()

    var body: some View {
        ZStack(alignment: .topTrailing) {
            HStack(spacing: 8) {
                // 像素猫跑步动画
                Image(nsImage: currentFrame)
                    .resizable()
                    .interpolation(.none)
                    .antialiased(false)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 56, height: 36)
                // hover 展开全部指标，平时只显示月度（拖拽中锁常态，避免尺寸跳变）
                if effectiveHover {
                    VStack(alignment: .leading, spacing: 3) {
                        meterRow("5h", fetcher.rolling?.percent)
                        meterRow(T("周", "Wk"), fetcher.weekly?.percent)
                        if !fetcher.kind.usesLogin {
                            meterRow(T("月", "Mo"), fetcher.monthly?.percent)
                        }
                    }
                    .transition(.move(edge: .trailing).combined(with: .opacity))
                } else {
                    // 常态两行：上为剩余天数（区间色），下为月度百分比（用量色）
                    VStack(alignment: .trailing, spacing: 1) {
                        if let days = resetsDays(fetcher.headline) {
                            Text(T("剩\(days)天", "\(days)d left"))
                                .font(.system(size: 11, weight: .medium, design: .rounded))
                                .foregroundColor(resetsDaysColor(days))
                        } else if fetcher.error != nil || fetcher.headline != nil {
                            Text(T("?天", "? d"))
                                .font(.system(size: 11, weight: .medium, design: .rounded))
                                .foregroundStyle(.secondary)
                        }
                        if let m = fetcher.headline?.percent {
                            Text((m >= 90 ? "⚠ " : "") + "\(Int(m))%")
                                .font(.system(size: 13, weight: .bold, design: .rounded))
                                .foregroundColor(levelColor(m))
                                .transition(.opacity)
                        } else if fetcher.error != nil {
                            Text("⚠").font(.system(size: 13, weight: .bold))
                        } else {
                            Text("…").font(.system(size: 13, weight: .bold))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            // 无底色无边框：猫 + 文字直接浮在桌面上（投影保证可读）
            // hover 右上角 ×：关闭浮标（退出程序，拖拽中不显示避免布局跳变抢手势）
            if effectiveHover {
                Button(action: { onQuit() }) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .offset(x: -2, y: 2)
                .help(T("关闭浮标（退出程序）", "Close the cat (quit)"))
                .transition(.opacity)
            }
        }
        .onHover { h in
            // 轻量动画，避免卡顿
            withAnimation(.easeOut(duration: 0.15)) { hover = h }
            onHoverSize(h)
        }
        .onTapGesture {
            // 刚拖完（位移超阈值）不算点击，避免拖完误弹详情面板
            if dragMoved < 4 { onTap() }
            dragMoved = 0
        }
        // 拖动手势：绝对定位，保证跟手
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 4, coordinateSpace: .global)
                .onChanged { v in
                    if !dragging {
                        dragging = true
                        onDragStarted()
                    }
                    dragMoved = max(dragMoved, abs(v.translation.width) + abs(v.translation.height))
                    onDragChanged(v.translation)
                }
                .onEnded { _ in
                    dragging = false
                    // 鼠标还停在猫上就保持展开尺寸，否则展开内容会被小窗口切掉
                    onDragEnded(hover)
                    // 拖完清掉位移记录：否则下一次真正的单击会被当成"刚拖完"吞掉
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { dragMoved = 0 }
                }
        )
        .onReceive(animTick) { _ in
            if !frames.isEmpty { frameIndex = (frameIndex + 1) % frames.count }
        }
        .contextMenu {
            Button(T("显示 / 隐藏详情面板", "Show / hide details")) { onTap() }
            Button(T("立即刷新", "Refresh now")) { onRefresh() }
            Button(T("放回右上角", "Move back to top right")) { onResetPosition() }
            Button(T("English", "中文")) { fetcher.toggleLanguage() }
            Button(T("隐藏浮标（可再开启）", "Hide the cat")) { onHide() }
            Divider()
            Button(T("关闭浮标（退出）", "Close the cat (quit)")) { onQuit() }
        }
    }

    var currentFrame: NSImage {
        if frames.isEmpty { return NSImage() }
        return frames[frameIndex % frames.count]
    }

    @ViewBuilder
    private func meterRow(_ label: String, _ p: Double?) -> some View {
        HStack(spacing: 4) {
            Text(label).font(.caption2).foregroundStyle(.secondary)
            if let p {
                ZStack(alignment: .leading) {
                    Capsule().fill(.black.opacity(0.08))
                        .frame(width: 44, height: 6)
                    Capsule().fill(levelColor(p))
                        .frame(width: max(3, 44 * min(p, 100) / 100), height: 6)
                }
                Text("\(Int(p))%").font(.caption2.bold()).foregroundColor(levelColor(p))
            } else {
                Text("?").font(.caption2).foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - Detail panel (点击浮标展开)

struct UsageDetailPanel: View {
    @ObservedObject var fetcher: UsageFetcher
    var onRefresh: () -> Void
    var onQuit: () -> Void

    /// ⚙ 设置态：可改名称 / key / 用量接口地址（换中转时改这里）
    @State private var editing = false
    @State private var editKind: ProviderKind = .openCode
    @State private var editName = ""
    @State private var editEndpoint = ""
    @State private var editKey = ""
    @State private var showKey = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // 标题栏
            HStack(spacing: 8) {
                Text("🐱").font(.system(size: 20))
                    .frame(width: 32, height: 32)
                    .background(Circle().fill(.white.opacity(0.5)))
                VStack(alignment: .leading, spacing: 1) {
                    Text(fetcher.providerName).font(.headline)
                    Text(fetcher.endpointHost + T(" · 每 60 秒刷新", " · every 60 s")).font(.caption2).foregroundStyle(.secondary)
                }
                Spacer()
                Button(action: { editing = false; fetcher.toggleLanguage() }) {
                    Text(T("EN", "中文")).font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help(T("Switch to English", "切换到中文"))
                Button(action: {
                    if !editing {
                        editKind = fetcher.kind
                        editName = fetcher.providerName
                        editEndpoint = fetcher.endpoint
                        // 只预填面板保存过的 key（脱敏显示）；环境变量 / 命令行登录的 key 不预填，
                        // 否则一点保存就会被复制进文件。留空 = 不更换
                        editKey = fetcher.savedKey(for: fetcher.kind)
                        showKey = false
                    }
                    editing.toggle()
                }) {
                    Image(systemName: "gearshape")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help(T("设置：类型 / 名称 / key / 接口地址", "Settings: type / name / key / address"))
                Circle()
                    .fill(fetcher.error != nil ? .red : .green)
                    .frame(width: 8, height: 8)
            }
            if editing {
                settingsCard
            } else {
                // 有错误时先露出横幅（有旧数据时也展示，避免“卡 96%”无提示）
                if let e = fetcher.error {
                    banner(icon: "wifi.exclamationmark", text: e, tint: .red)
                }
                card(icon: "timer", label: T("5 小时窗口", "5-hour window"), w: fetcher.rolling)
                card(icon: "calendar", label: T("本周", "This week"), w: fetcher.weekly)
                // Claude / Codex 没有月度额度
                if !fetcher.kind.usesLogin {
                    card(icon: "chart.bar.fill", label: T("本月", "This month"), w: fetcher.monthly, highlight: true)
                }
                if let m = fetcher.monthly?.percent, m >= 90 {
                    banner(icon: "exclamationmark.triangle.fill",
                           text: T("月额度将用尽，请留意重置时间", "Monthly allowance almost used up — check the reset time"),
                           tint: .red)
                }
            }
            HStack {
                Text(T("更新于 ", "Updated ") + "\(fetcher.lastUpdated.map { DateFormatter.localizedString(from: $0, dateStyle: .none, timeStyle: .short) } ?? "-")")
                    .font(.caption2).foregroundStyle(.secondary)
                Spacer()
            }
            HStack {
                Button(T("立即刷新", "Refresh now")) { onRefresh() }
                    .buttonStyle(.bordered).controlSize(.small)
                Spacer()
                Button(T("退出", "Quit")) { onQuit() }
                    .buttonStyle(.borderless).foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .frame(width: 250)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(.ultraThinMaterial)
                .shadow(color: .black.opacity(0.25), radius: 10, y: 4)
        )
        // 外层留出投影边距，避免阴影被窗口边缘裁出硬角
        .padding(14)
    }

    /// 设置卡：名称 / key / 接口地址；保存后清旧数据重拉并收起
    @ViewBuilder
    private var settingsCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(T("渠道设置", "Provider settings")).font(.subheadline.weight(.semibold))
            Picker("", selection: $editKind) {
                ForEach(ProviderKind.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            // 四个选项放分段控件太挤，用下拉菜单
            .pickerStyle(.menu)
            .labelsHidden()
            .onChange(of: editKind) { k in
                // 切类型：换成该类型已存的名称 / 地址 / key
                let ud = UserDefaults.standard
                editName = ud.string(forKey: fetcher.nameKey(k)).flatMap { $0.isEmpty ? nil : $0 } ?? k.defaultName
                editEndpoint = ud.string(forKey: fetcher.endpointKey(k)).flatMap { $0.isEmpty ? nil : $0 } ?? k.defaultEndpoint
                editKey = fetcher.savedKey(for: k)
            }
            settingsField(icon: "tag", title: T("名称", "Name"), placeholder: T("如 OpenCode Go / 某某中转", "e.g. OpenCode Go / my relay"),
                          text: $editName, secure: false)
            if editKind.usesLogin {
                loginStatus(editKind)
            } else {
                keyAndEndpointFields
            }
            HStack(spacing: 8) {
                Button(T("恢复默认", "Reset to default")) { fetcher.resetProvider(); editing = false }
                    .buttonStyle(.borderless).foregroundStyle(.secondary).controlSize(.small)
                Spacer()
                Button(T("取消", "Cancel")) { editing = false }
                    .buttonStyle(.borderless).controlSize(.small)
                Button(T("保存", "Save")) {
                    fetcher.saveProvider(kind: editKind, name: editName, endpoint: editEndpoint, key: editKey)
                    editing = false
                }
                .buttonStyle(.borderedProminent).controlSize(.small)
                .disabled(editKind == fetcher.kind
                          && editName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                          && editEndpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                          && editKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.primary.opacity(0.05))
        )
    }

    /// Claude / Codex：不填 key，只显示有没有找到命令行的登录
    @ViewBuilder
    private func loginStatus(_ k: ProviderKind) -> some View {
        let l = cliLogin(k)
        let name = k == .claude ? "Claude Code" : "Codex"
        let tool = k == .claude ? "claude" : "codex"
        let ok = l != nil && l?.expired != true
        VStack(alignment: .leading, spacing: 3) {
            Text(l == nil
                 ? T("没找到 \(name) 的登录：先在终端运行 \(tool) 并登录", "No \(name) login found: run \(tool) in a terminal and sign in")
                 : (l?.expired == true
                    ? T("\(name) 登录已过期：在终端运行一次 \(tool) 即可刷新", "\(name) login expired: run \(tool) once in a terminal")
                    : T("已找到 \(name) 的登录，不用填 key", "Found the \(name) login; no key needed")))
                .font(.caption.weight(.semibold))
                .foregroundColor(ok ? .green : .red)
            Text(T("用的是 \(tool) 命令行自己的登录信息，只读取、不保存、不上传；本程序不会替你刷新登录。",
                   "Uses the \(tool) CLI's own login: read only, never saved or uploaded. This app never refreshes the login for you."))
                .font(.caption2).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// OpenCode / Command Code：key + 地址
    @ViewBuilder
    private var keyAndEndpointFields: some View {
            // 默认 SecureField（• 脱敏可直接编辑），点眼睛切明文查看全文
            settingsField(icon: "key.fill", title: "Key",
                          placeholder: editKind == .commandCode && !commandCodeCliKey().isEmpty
                              ? T("留空 = 用 cmd login 的 key", "empty = use the cmd login key") : T("粘贴 key（留空 = 不更换）", "paste key (empty = keep current)"),
                          text: $editKey, secure: !showKey, trailingInset: 26)
            .overlay(alignment: .trailing) {
                Button(action: { showKey.toggle() }) {
                    Image(systemName: showKey ? "eye.slash" : "eye")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .padding(.trailing, 8)
            }
            settingsField(icon: "link", title: editKind == .openCode ? T("用量接口", "Usage endpoint") : T("API 地址", "API address"),
                          placeholder: editKind == .openCode ? "https://…/v1/usage" : "https://api.commandcode.ai",
                          text: $editEndpoint, secure: false)
                .help(editKind == .openCode
                      ? T("换中转 API 时把它的用量接口地址填这里，须返回 rolling/weekly/monthly 各自的 percent", "For a relay, put its usage URL here; it must return percent for rolling / weekly / monthly")
                      : T("一般不用改；月度额度按套餐估算（Go/GOAT/Pro/Max/Teams）", "Usually leave as is; monthly allowance is estimated from your plan (Go/GOAT/Pro/Max/Teams)"))
    }

    @ViewBuilder
    private func settingsField(icon: String, title: String, placeholder: String,
                               text: Binding<String>, secure: Bool,
                               trailingInset: CGFloat = 0) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Image(systemName: icon).font(.caption2).foregroundStyle(.secondary)
                Text(title).font(.caption2).foregroundStyle(.secondary)
            }
            Group {
                if secure {
                    SecureField(placeholder, text: text)
                } else {
                    TextField(placeholder, text: text)
                }
            }
            .textFieldStyle(.roundedBorder)
            .font(.caption)
            .padding(.trailing, trailingInset)
        }
    }

    @ViewBuilder
    private func card(icon: String, label: String, w: UsageWindow?, highlight: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 5) {
                Image(systemName: icon).font(.caption).foregroundStyle(.secondary)
                Text(label).font(.subheadline.weight(.semibold))
                if let d = w?.detail, !d.isEmpty {
                    Text(d).font(.caption2).foregroundStyle(.secondary)
                }
                Spacer()
                Text(resetsText(w)).font(.caption2).foregroundStyle(.secondary)
                Text(w.map { "\(Int($0.percent))%" } ?? "?")
                    .font(.system(size: 15, weight: .bold, design: .monospaced))
                    .foregroundColor(w.map { levelColor($0.percent) } ?? .secondary)
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(.black.opacity(0.08))
                    if let p = w?.percent {
                        Capsule()
                            .fill(LinearGradient(
                                colors: [levelColor(p), levelColor(p).opacity(0.6)],
                                startPoint: .leading, endPoint: .trailing))
                            .frame(width: max(8, geo.size.width * min(p, 100) / 100))
                    }
                }
            }
            .frame(height: 8)
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.primary.opacity(0.05))
        )
        .overlay {
            if highlight, let p = w?.percent {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(levelColor(p).opacity(0.4), lineWidth: 1)
            }
        }
    }

    @ViewBuilder
    private func banner(icon: String, text: String, tint: Color) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon).font(.caption)
            Text(text).font(.caption.weight(.medium))
        }
        .foregroundColor(tint)
        .padding(.horizontal, 10).padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(tint.opacity(0.12))
        )
    }
}

// 可获焦且可拖的详情面板：LSUIElement + borderless 的 NSWindow 既抢不到 key 也默认不可拖
final class KeyableFloatWindow: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
    override func mouseDown(with event: NSEvent) {
        // 点在输入框/按钮上时让子视图先处理，避免点一下输入框就开始拖窗
        let loc = contentView?.convert(event.locationInWindow, from: nil) ?? .zero
        if let hit = contentView?.hitTest(loc), hit is NSTextView || hit is NSTextField || hit is NSButton {
            super.mouseDown(with: event)
            return
        }
        performDrag(with: event)
    }
}

// MARK: - Floating window controller

@MainActor
final class FloatController: NSObject {
    private var widgetWin: NSWindow!
    private var panelWin: NSWindow?
    private var fetcher: UsageFetcher!
    private var panelShown = false
    private var sigSrc: DispatchSourceSignal?

    private let posKey = "opencodecat.floatpos"
    /// 常态 / hover 展开两种窗口尺寸（hover 用真实窗口放大，保证指标不被裁掉）
    private let normalSize = NSSize(width: 150, height: 68)
    private let hoverSize = NSSize(width: 224, height: 84)
    /// 拖拽起始窗口原点 + 拖拽中标记（拖拽时锁 hover 缩放，避免窗口尺寸跳变吃掉位移）
    private var dragStartOrigin: NSPoint?
    private var dragging = false
    /// 悬停展开前的窗口原点；展开期间不把临时位置存下来
    private var restoreOrigin: NSPoint?

    func setup(fetcher: UsageFetcher) {
        self.fetcher = fetcher
        let frames = loadCatFrames()

        let root = CatWidget(
            fetcher: fetcher,
            frames: frames,
            onTap: { [weak self] in Task { @MainActor in self?.togglePanel() } },
            onRefresh: { fetcher.fetch() },
            onResetPosition: { [weak self] in Task { @MainActor in self?.resetPosition() } },
            onHide: { [weak self] in Task { @MainActor in self?.hideWidget() } },
            onQuit: { NSApp.terminate(nil) },
            onHoverSize: { [weak self] h in self?.setHover(h) },
            onDragStarted: { [weak self] in self?.dragStarted() },
            onDragChanged: { [weak self] t in self?.dragChanged(translation: t) },
            onDragEnded: { [weak self] h in self?.dragEnded(hovering: h) }
        )
        let hosting = NSHostingView(rootView: root)
        hosting.setFrameSize(normalSize)

        let win = NSWindow(contentRect: NSRect(origin: .zero, size: normalSize),
                           styleMask: [.borderless], backing: .buffered, defer: false)
        win.contentView = hosting
        win.isOpaque = false
        win.backgroundColor = .clear
        win.level = .floating
        win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        // 只走 SwiftUI DragGesture 一条拖拽通道，避免系统背景拖拽和手势抢窗口
        win.isMovable = false
        win.isMovableByWindowBackground = false
        win.hasShadow = false
        self.widgetWin = win

        // 恢复上次位置，否则默认右上角（保存的坐标可能来自已拔掉的外接屏）
        if let saved = UserDefaults.standard.string(forKey: posKey),
           let origin = savedOrigin(saved, size: normalSize) {
            win.setFrameOrigin(origin)
        } else {
            placeTopRight(win)
        }
        NotificationCenter.default.addObserver(
            self, selector: #selector(savePos), name: NSWindow.didMoveNotification, object: win)
        // 运行中拔插外接屏 / 改分辨率，原坐标可能落到屏幕外，重新校验一次
        NotificationCenter.default.addObserver(
            self, selector: #selector(screenParamsChanged),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)

        // SIGUSR1 翻转显示/隐藏（toggle-cat.sh 用，不杀进程）
        signal(SIGUSR1, SIG_IGN)
        let src = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
        src.setEventHandler { [weak self] in
            Task { @MainActor in self?.toggleWidget() }
        }
        src.resume()
        sigSrc = src

        win.orderFrontRegardless()
    }

    private func placeTopRight(_ win: NSWindow) {
        if let screen = NSScreen.main {
            let v = screen.visibleFrame
            // 菜单栏下方一点
            win.setFrameTopLeftPoint(NSPoint(x: v.maxX - win.frame.width - 12, y: v.maxY - 8))
        }
    }

    /// 窗口是否还有大半落在某个屏幕的可见区内
    private func isMostlyVisible(_ frame: NSRect) -> Bool {
        NSScreen.screens.contains { screen in
            let inter = screen.visibleFrame.intersection(frame)
            return inter.width * inter.height >= frame.width * frame.height * 0.5
        }
    }

    /// 解析保存的窗口原点；不在任何屏幕可见区内（例如外接屏已拔掉）返回 nil，调用方走默认位置
    private func savedOrigin(_ saved: String, size: NSSize) -> NSPoint? {
        let parts = saved.split(separator: ",").compactMap { Double($0) }
        guard parts.count == 2 else { return nil }
        let frame = NSRect(origin: NSPoint(x: parts[0], y: parts[1]), size: size)
        return isMostlyVisible(frame) ? frame.origin : nil
    }

    /// 屏幕布局变化后，若窗口已经跑到屏幕外，拉回右上角
    @objc private func screenParamsChanged() {
        guard !dragging, widgetWin != nil, !isMostlyVisible(widgetWin.frame) else { return }
        resetPosition()
    }

    @objc private func savePos(_ note: Notification) {
        if restoreOrigin != nil || dragging { return }
        let o = widgetWin.frame.origin
        UserDefaults.standard.set("\(o.x),\(o.y)", forKey: posKey)
    }

    /// 鼠标抓取偏移：按下瞬间鼠标在窗口内的相对位置（Cocoa 坐标），之后全程用它做绝对定位
    private var grabOffset: NSPoint = .zero

    /// hover 时真实放大窗口（猫的位置锚定不动，向右/向下展开并收进屏幕）；离开时缩回
    private func setHover(_ h: Bool) {
        // 拖拽中窗口尺寸冻结在常态
        if dragging { return }
        // 同尺寸重复调用直接跳过
        let want = h ? hoverSize : normalSize
        if widgetWin.frame.size == want { return }
        // 缩回：回到展开前的原位（展开时为了不出屏可能被往左/往上推过）
        if !h, let o = restoreOrigin {
            restoreOrigin = nil
            widgetWin.setFrame(NSRect(origin: o, size: want), display: true, animate: false)
            return
        }
        if h { restoreOrigin = widgetWin.frame.origin }
        var f = widgetWin.frame
        let topLeft = NSPoint(x: f.minX, y: f.maxY)
        f.size = NSSize(width: want.width, height: want.height)
        f.origin = NSPoint(x: topLeft.x, y: topLeft.y - want.height)
        if let screen = widgetWin.screen ?? NSScreen.main {
            let v = screen.visibleFrame
            if f.maxX > v.maxX { f.origin.x = v.maxX - f.width }
            if f.minX < v.minX { f.origin.x = v.minX }
            if f.minY < v.minY { f.origin.y = v.minY }
            if f.maxY > v.maxY { f.origin.y = v.maxY - f.height }
        }
        // 非动画直接设帧
        widgetWin.setFrame(f, display: true, animate: false)
    }

    /// 拖拽开始：按当前鼠标位置重新抓取偏移
    private func dragStarted() {
        dragging = true
        restoreOrigin = nil
        let mouse = NSEvent.mouseLocation
        let f = widgetWin.frame
        grabOffset = NSPoint(x: mouse.x - f.minX, y: mouse.y - f.minY)
        dragStartOrigin = nil
    }

    /// 拖拽：鼠标屏坐标 - 抓取偏移 = 窗口原点
    private func dragChanged(translation t: CGSize) {
        dragging = true
        // 兜底：万一 started 没接到（如极快点击拖），用起始原点 + 总位移
        if NSEvent.pressedMouseButtons == 0 { return }
        let mouse = NSEvent.mouseLocation
        var o: NSPoint
        if dragStartOrigin == nil && (grabOffset == .zero) {
            dragStartOrigin = widgetWin.frame.origin
        }
        if grabOffset != .zero {
            o = NSPoint(x: mouse.x - grabOffset.x, y: mouse.y - grabOffset.y)
        } else {
            guard let start = dragStartOrigin else { return }
            // SwiftUI global 坐标 y 向下为正，Cocoa 窗口 y 向上为正，需取反
            o = NSPoint(x: start.x + t.width, y: start.y - t.height)
        }
        if let screen = widgetWin.screen ?? NSScreen.main {
            let v = screen.visibleFrame
            let f = widgetWin.frame
            o.x = min(max(o.x, v.minX), v.maxX - f.width)
            o.y = min(max(o.y, v.minY), v.maxY - f.height)
        }
        widgetWin.setFrameOrigin(o)
    }

    private func dragEnded(hovering: Bool) {
        dragging = false
        dragStartOrigin = nil
        grabOffset = .zero
        // 先按常态尺寸记住位置，再按鼠标是否还在猫上决定展开与否
        restoreOrigin = nil
        setHover(false)
        persistPos()
        if hovering { setHover(true) }
    }

    private func persistPos() {
        let o = widgetWin.frame.origin
        UserDefaults.standard.set("\(o.x),\(o.y)", forKey: posKey)
    }

    private func resetPosition() {
        restoreOrigin = nil
        UserDefaults.standard.removeObject(forKey: posKey)
        placeTopRight(widgetWin)
    }

    /// 隐藏浮标（进程保留，可用 toggle-cat.sh 或重跑 run-cat.sh 再开启）
    private func hideWidget() {
        hidePanel()
        widgetWin.orderOut(nil)
    }

    private func toggleWidget() {
        if widgetWin.isVisible { hideWidget() } else { widgetWin.orderFrontRegardless() }
    }

    private func togglePanel() {
        if panelShown { hidePanel() } else { showPanel() }
    }

    private func showPanel() {
        let panelHost = NSHostingView(rootView: UsageDetailPanel(
            fetcher: fetcher,
            onRefresh: { [weak self] in self?.fetcher.fetch() },
            onQuit: { NSApp.terminate(nil) }
        ))
        panelHost.setFrameSize(NSSize(width: 278, height: 420))
        let panel = KeyableFloatWindow(contentRect: NSRect(origin: .zero, size: NSSize(width: 278, height: 420)),
                                       styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.contentView = panelHost
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.hasShadow = false
        panel.becomesKeyOnlyIfNeeded = false
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = true

        // 贴在浮标下方，超出屏幕则翻到上方
        var origin = widgetWin.frame.origin
        origin.y -= 428
        if let screen = widgetWin.screen, origin.y < screen.visibleFrame.minY {
            origin.y = widgetWin.frame.maxY + 8
        }
        // 水平方向收进屏幕
        if let screen = widgetWin.screen {
            let v = screen.visibleFrame
            origin.x = min(max(origin.x, v.minX + 8), v.maxX - 286)
        }
        panel.setFrameOrigin(origin)
        // 获焦并置前，保证可输入（accessory + NSPanel 需显式 orderFront + makeKey）
        NSApp.activate(ignoringOtherApps: true)
        panel.orderFront(nil)
        panel.makeKey()
        panel.makeFirstResponder(panel.contentView)
        panelWin = panel
        panelShown = true
    }

    private func hidePanel() {
        panelWin?.orderOut(nil)
        panelWin = nil
        panelShown = false
    }
}

// MARK: - AppDelegate

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var controller: FloatController?
    private var fetcher: UsageFetcher?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        installMainMenu()
        let f = UsageFetcher()
        let c = FloatController()
        MainActor.assumeIsolated {
            self.fetcher = f
            self.controller = c
            c.setup(fetcher: f)
        }
    }

    /// LSUIElement 的 App 默认没有主菜单，⌘C/⌘V 等快捷键无响应；补一个最小 Edit 菜单
    private func installMainMenu() {
        if NSApp.mainMenu != nil { return }
        let main = NSMenu()
        let appItem = NSMenuItem()
        main.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(NSMenuItem(title: "About OpenCodeCat", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: ""))
        appMenu.addItem(.separator())
        let services = NSMenu()
        NSApp.servicesMenu = services
        appMenu.addItem(NSMenuItem(title: "Services", action: nil, keyEquivalent: ""))
        appMenu.items.last?.submenu = services
        appMenu.addItem(.separator())
        appMenu.addItem(NSMenuItem(title: "Hide OpenCodeCat", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h"))
        appMenu.addItem(NSMenuItem(title: "Quit OpenCodeCat", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        appItem.submenu = appMenu

        let editItem = NSMenuItem()
        main.addItem(editItem)
        let edit = NSMenu(title: "Edit")
        edit.addItem(NSMenuItem(title: "Undo", action: Selector(("undo:")), keyEquivalent: "z"))
        edit.addItem(NSMenuItem(title: "Redo", action: Selector(("redo:")), keyEquivalent: "Z"))
        edit.addItem(.separator())
        edit.addItem(NSMenuItem(title: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x"))
        edit.addItem(NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c"))
        edit.addItem(NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v"))
        edit.addItem(NSMenuItem(title: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a"))
        editItem.submenu = edit

        NSApp.mainMenu = main
    }
}

// MARK: - Self-test（CI 跑：OpenCodeCat --selftest，不开窗口）

func runSelfTest() -> Int32 {
    var fails = 0
    func check(_ ok: Bool, _ name: String) {
        print((ok ? "ok   " : "FAIL ") + name)
        if !ok { fails += 1 }
    }
    let j = { (s: String) in Data(s.utf8) }
    // OpenCode / 中转回包形状
    let a = parseUsage(j(#"{"usage":{"rolling":{"percent":12},"weekly":{"percent":"45%"},"monthly":{"percent":0.96,"resetsAt":"2026-12-31T00:00:00Z"}}}"#))
    check(a?["rolling"]?.percent == 12, "opencode: integer percent")
    check(a?["weekly"]?.percent == 45, "opencode: string percent")
    check(abs((a?["monthly"]?.percent ?? 0) - 96) < 0.001, "opencode: 0-1 fraction becomes 0-100")
    check(parseUsage(j(#"{"data":{"usage":{"monthly":{"percent":1}}}}"#))?["monthly"]?.percent == 1, "opencode: data.usage, 1 stays 1%")
    check(parseUsage(j(#"{"weekly":{"percent":5}}"#))?["weekly"]?.percent == 5, "opencode: top-level windows")
    check(parseUsage(j(#"{"hello":1}"#)) == nil, "opencode: unknown shape -> nil")
    // Command Code
    let credits = j(#"{"credits":{"monthlyCredits":63.03,"purchasedCredits":0,"freeCredits":0},"windowLimits":{"fiveHour":{"used":0.59,"cap":14,"exceeded":false,"resetAt":1796600000000},"weekly":{"used":35,"cap":35,"exceeded":true,"resetAt":0}}}"#)
    let subs = j(#"{"data":{"status":"active","planId":"individual-goat","currentPeriodStart":"2026-11-27T00:00:00.000Z","currentPeriodEnd":"2026-12-27T00:00:00.000Z"}}"#)
    let c = parseCommandCode(credits: credits, subscriptions: subs)
    check(abs((c?["rolling"]?.percent ?? 0) - 0.59 / 14 * 100) < 0.001, "commandcode: 5h percent = used / cap")
    check(c?["rolling"]?.detail == "$0.59 / $14.00", "commandcode: 5h dollars")
    check(c?["rolling"]?.resetsAt.hasPrefix("2026-") == true, "commandcode: epoch ms -> ISO")
    check(c?["weekly"]?.percent == 100 && c?["weekly"]?.resetsAt == "", "commandcode: exceeded = 100%, resetAt 0 = none")
    check(abs((c?["monthly"]?.percent ?? 0) - (70 - 63.03) / 70 * 100) < 0.001, "commandcode: monthly from GOAT cap $70")
    check(resetsDays(c?["monthly"]) != nil || Date() > ResetsFormat.iso.date(from: "2026-12-27T00:00:00.000Z")!, "commandcode: period end parses")
    let noPlan = parseCommandCode(credits: credits, subscriptions: j(#"{"data":{"planId":"individual-provider"}}"#))
    check(noPlan?["monthly"] == nil && noPlan?["rolling"] != nil, "commandcode: unknown plan -> no monthly, windows kept")
    check(parseCommandCode(credits: credits, subscriptions: nil)?["weekly"] != nil, "commandcode: subscriptions optional")
    check(parseCommandCode(credits: j(#"{"error":"x"}"#), subscriptions: nil) == nil, "commandcode: bad body -> nil")
    check(errorDetail(j(#"{"error":{"message":"bad key"}}"#)) == "bad key", "error message extracted")
    // Claude
    let cl = parseClaude(j(#"{"five_hour":{"utilization":62.0,"resets_at":"2026-12-07T08:07:00Z"},"seven_day":{"utilization":27,"resets_at":null},"seven_day_sonnet":null}"#))
    check(cl?["rolling"]?.percent == 62 && cl?["rolling"]?.resetsAt == "2026-12-07T08:07:00Z", "claude: five_hour -> 5h")
    check(cl?["weekly"]?.percent == 27 && cl?["weekly"]?.resetsAt == "", "claude: seven_day -> weekly, null reset ok")
    check(cl?["monthly"] == nil, "claude: no monthly")
    check(parseClaude(j(#"{"five_hour":null,"seven_day":null}"#)) == nil, "claude: enterprise (no windows) -> nil")
    let cred = j(#"{"claudeAiOauth":{"accessToken":" tok ","expiresAt":1700000000000}}"#)
    check(claudeLoginFromJson(cred, now: Date(timeIntervalSince1970: 1_600_000_000))?.token == "tok", "claude: login token read")
    check(claudeLoginFromJson(cred, now: Date(timeIntervalSince1970: 1_600_000_000))?.expired == false, "claude: not expired yet")
    check(claudeLoginFromJson(cred, now: Date(timeIntervalSince1970: 1_800_000_000))?.expired == true, "claude: expired detected")
    check(claudeLoginFromJson(j(#"{"other":1}"#)) == nil, "claude: no login -> nil")
    // Codex
    let cx = parseCodex(j(#"{"plan_type":"plus","rate_limit":{"primary_window":{"used_percent":91,"limit_window_seconds":18000,"reset_at":1796600000},"secondary_window":{"used_percent":45,"limit_window_seconds":604800,"reset_at":1796900000}}}"#))
    check(cx?["rolling"]?.percent == 91 && cx?["weekly"]?.percent == 45, "codex: primary 5h, secondary weekly")
    check(cx?["rolling"]?.resetsAt.hasPrefix("2026-") == true, "codex: reset_at seconds -> ISO")
    let cxw = parseCodex(j(#"{"rate_limit":{"primary_window":{"used_percent":30,"limit_window_seconds":604800,"reset_at":1796900000}}}"#))
    check(cxw?["weekly"]?.percent == 30 && cxw?["rolling"] == nil, "codex: lone weekly window stays weekly")
    check(parseCodex(j(#"{"rate_limit":null}"#)) == nil, "codex: no rate_limit -> nil")
    check(codexLoginFromJson(j(#"{"tokens":{"access_token":"a","account_id":"acc-1"}}"#))?.accountId == "acc-1", "codex: login + account id")
    check(codexLoginFromJson(j(#"{"OPENAI_API_KEY":"sk-x","tokens":null}"#)) == nil, "codex: API-key login -> nil")
    check(ProviderKind.claude.keyFile == "" && readKeyFile("") == "", "login kinds have no key file")
    // 猫的图片：swift build 产物旁的资源包里要能找到 5 帧
    check(loadCatFrames().count == 5, "cat frames found next to the binary")
    print(fails == 0 ? "selftest passed" : "selftest: \(fails) failed")
    return fails == 0 ? 0 : 1
}

@main
@MainActor
struct OpenCodeCatApp {
    static func main() {
        if CommandLine.arguments.contains("--selftest") { exit(runSelfTest()) }
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
}

// RunCat 像素猫贴图 © Kyome22 / menubar_runcat (MIT License)
// https://github.com/Kyome22/menubar_runcat
