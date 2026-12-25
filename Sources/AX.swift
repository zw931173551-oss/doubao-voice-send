import Cocoa
import ApplicationServices

typealias AX = AXUIElement
func attr(_ e: AX, _ k: String) -> CFTypeRef? {
    var x: CFTypeRef?
    return AXUIElementCopyAttributeValue(e, k as CFString, &x) == .success ? x : nil
}
func elem(_ e: AX, _ k: String) -> AX? {
    guard let x = attr(e, k), CFGetTypeID(x) == AXUIElementGetTypeID() else { return nil }
    return (x as! AX)
}
func text(_ e: AX, _ k: String) -> String { attr(e, k) as? String ?? "" }
func kids(_ e: AX) -> [AX] { attr(e, "AXChildren") as? [AX] ?? [] }
func bool(_ e: AX, _ k: String) -> Bool? { (attr(e, k) as? NSNumber)?.boolValue }
func label(_ e: AX) -> String {
    let t = text(e, "AXTitle")
    return (t.isEmpty ? text(e, "AXDescription") : t).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
}

/// 允许自动发送的软件。微信、QQ、飞书、邮件等不在这里，永远不会触发。
struct Client {
    let name: String
    let waitsForReply: Bool   // 对方还在回复时，是否等它回复完再发
    static let apps: [String: Client] = [
        "com.openai.codex": Client(name: "Codex", waitsForReply: true),
        "com.anthropic.claudefordesktop": Client(name: "Claude", waitsForReply: false), // Claude 自己会排队
        "com.google.GeminiMacOS": Client(name: "Gemini", waitsForReply: true),
        "com.google.antigravity": Client(name: "Antigravity", waitsForReply: true),
        "com.meta.endo": Client(name: "Muse", waitsForReply: true),
        "com.anysphere.sand": Client(name: "Grok Bot", waitsForReply: true),
        "com.tencent.workbuddy.mac": Client(name: "WorkBuddy", waitsForReply: true),
    ]
    static let browser = "com.google.Chrome"
    static var hosts: [String: String] = [
        "chatgpt.com": "ChatGPT 网页", "gemini.google.com": "Gemini 网页", "grok.com": "Grok 网页",
        "muse.ai": "Muse 网页", "antigravity.google.com": "Antigravity 网页",
    ]
}

/// Codex 自带“排队”：对方正在回复时，这句话立刻离开输入框，等回复完由 Codex 自己发出。
/// 快捷键取决于用户在 Codex 里的设置，每次现读，不写死。
func codexQueueKeys() -> CGEventFlags {
    let conf = (try? String(contentsOf: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex/config.toml"), encoding: .utf8)) ?? ""
    func has(_ r: String) -> Bool { conf.range(of: r, options: .regularExpression) != nil }
    if has(#"(?m)^\s*followUpQueueMode\s*=\s*"queue""#) { return [] }                              // 默认就排队，直接回车
    if has(#"(?m)^\s*composerEnterBehavior\s*=\s*"cmd"#) { return [.maskCommand, .maskShift] }
    return .maskCommand
}

/// 按下右 Option 那一刻的输入位置。
struct Target {
    let pid: pid_t
    let client: Client
    let host: String?
    let app: AX
    let window: AX

    enum Failure: Error { case notAllowed(String), noFocus(String) }

    static func frontIsAllowed() -> Bool {
        guard let id = NSWorkspace.shared.frontmostApplication?.bundleIdentifier else { return false }
        return Client.apps[id] != nil || id == Client.browser
    }

    static func current() throws -> Target {
        guard let ra = NSWorkspace.shared.frontmostApplication, let id = ra.bundleIdentifier else { throw Failure.notAllowed("没有前台软件") }
        let app = AXUIElementCreateApplication(ra.processIdentifier)
        AXUIElementSetMessagingTimeout(app, 0.4)
        if let c = Client.apps[id] {
            guard let w = elem(app, "AXFocusedWindow") else { throw Failure.noFocus("读不到窗口") }
            return Target(pid: ra.processIdentifier, client: c, host: nil, app: app, window: w)
        }
        guard id == Client.browser else { throw Failure.notAllowed("不在名单内的软件") }
        guard let w = elem(app, "AXFocusedWindow") else { throw Failure.noFocus("读不到窗口") }
        guard let h = pageHost(app, w) else { throw Failure.noFocus("读不到网页地址") }
        guard let name = Client.hosts[h] else { throw Failure.notAllowed("不在名单内的网页（\(h)）") }
        return Target(pid: ra.processIdentifier, client: Client(name: name, waitsForReply: true), host: h, app: app, window: w)
    }

    static func pageHost(_ app: AX, _ w: AX) -> String? {
        if let h = URL(string: text(w, "AXDocument"))?.host { return h }
        var node = elem(app, "AXFocusedUIElement")
        for _ in 0..<60 {
            guard let n = node else { return nil }
            if text(n, "AXRole") == "AXWebArea" { return (attr(n, "AXURL") as? URL)?.host }
            node = elem(n, "AXParent")
        }
        return nil
    }

    /// Chromium 类软件默认不公开网页内容，提前打开，第二次按键时就能读到输入框。
    func wakeAccessibility() {
        if bool(app, "AXEnhancedUserInterface") != true { AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue) }
        if host == nil { AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue) }
    }

    enum Front { case same, unknown, changed(String) }
    /// 软件忙的时候会一时读不到，这不等于用户切走了，要分开处理。
    func front() -> Front {
        let f = NSWorkspace.shared.frontmostApplication
        guard f?.processIdentifier == pid else { return .changed("前台换成了 \(f?.localizedName ?? "其他软件")") }
        guard let w = elem(app, "AXFocusedWindow") else { return .unknown }
        guard CFEqual(w, window) else { return .changed("换了另一个窗口") }
        guard let host = host else { return .same }
        guard let h = Target.pageHost(app, w) else { return .unknown }
        return h == host ? .same : .changed("换了网页")
    }

    func editor() -> AX? {
        guard let f = elem(app, "AXFocusedUIElement") else { return nil }
        return ["AXTextArea", "AXTextField", "AXComboBox"].contains(text(f, "AXRole")) ? f : nil
    }

    /// 终端、代码编辑器、密码框、搜索框里绝不按回车。
    func forbidden(_ e: AX) -> String? {
        if text(e, "AXSubrole") == "AXSecureTextField" { return "密码框" }
        if text(e, "AXSubrole") == "AXSearchField" { return "搜索框" }
        let c = (attr(e, "AXDOMClassList") as? [String] ?? []).joined(separator: " ").lowercased()
        if c.contains("xterm") || label(e).contains("terminal") || label(e).contains("终端") { return "终端" }
        if c.contains("monaco") || c.contains("inputarea") || c.contains("native-edit-context") || c.contains("cm-content") { return "代码编辑器" }
        return nil
    }

    /// 只在内存里比较，不记录、不保存。
    func draft(_ e: AX) -> String? {
        guard var v = attr(e, "AXValue") as? String else { return nil }
        // 有些网页输入框的 AXValue 会暂时只剩换行，再按字数范围读一次。
        if v.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, let n = attr(e, "AXNumberOfCharacters") as? Int, n > 1, n < 200_000 {
            var r = CFRange(location: 0, length: n); var out: CFTypeRef?
            if let p = AXValueCreate(.cfRange, &r), AXUIElementCopyParameterizedAttributeValue(e, "AXStringForRange" as CFString, p, &out) == .success, let s = out as? String { v = s }
        }
        v = v.replacingOccurrences(of: "\u{feff}", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        let hint = text(e, "AXPlaceholderValue").trimmingCharacters(in: .whitespacesAndNewlines)
        return !hint.isEmpty && v == hint ? "" : v
    }

    private static let sendNames: Set<String> = ["send", "send message", "send prompt", "submit", "发送", "发送消息", "发送提示", "发送提示词", "提交", "發送", "傳送", "送出"]
    private static let busyNames: Set<String> = ["stop", "stop generating", "stop streaming", "stop response", "停止", "停止生成", "停止回答", "停止回复", "停止响应", "停止流式传输", "queue", "steer", "排队", "引导", "引導", "加入佇列"]

    /// 从输入框往外逐层找按钮，不依赖具体的页面结构。
    private func nearby(_ e: AX, _ names: Set<String>) -> AX? {
        var node = e, budget = 350
        func search(_ x: AX, _ skip: AX, _ depth: Int) -> AX? {
            budget -= 1
            guard budget > 0, depth < 9, !CFEqual(x, skip) else { return nil }
            if text(x, "AXRole") == "AXButton" { return names.contains(label(x)) && bool(x, "AXEnabled") != false ? x : nil }
            for k in kids(x) { if let hit = search(k, skip, depth + 1) { return hit } }
            return nil
        }
        for _ in 0..<6 {
            guard budget > 0, let up = elem(node, "AXParent"), text(up, "AXRole") != "AXWindow" else { return nil }
            for k in kids(up) { if let hit = search(k, node, 0) { return hit } }
            if text(up, "AXRole") == "AXWebArea" { return nil }   // 查完网页这一层就停
            node = up
        }
        return nil
    }
    func sendButton(_ e: AX) -> AX? { nearby(e, Target.sendNames) }
    func replying(_ e: AX) -> Bool { client.waitsForReply && nearby(e, Target.busyNames) != nil }
}
