import Cocoa

let bundleID = "io.github.zw931173551-oss.DoubaoVoiceSend"
let appName = "豆包语音发送"
let installed = "/Applications/\(appName).app"
let agent = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents/\(bundleID).plist")
#if TESTING
Client.hosts["localhost"] = "本地测试页"
#endif

final class App: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let dry = CommandLine.arguments.contains("--dry-run")
    lazy var engine = Engine(dry: dry)
    var item: NSStatusItem!
    let menu = NSMenu()
    var phase = Engine.Phase.idle, last = "就绪", asked = false, locked = false
    var paused = UserDefaults.standard.bool(forKey: "paused")

    func applicationDidFinishLaunching(_ n: Notification) {
        if NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).count > 1 { NSApp.terminate(nil); return }
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.font = .systemFont(ofSize: 13, weight: .medium)
        item.menu = menu; menu.delegate = self
        engine.changed = { [weak self] p, s in self?.phase = p; self?.last = s; self?.draw() }
        let d = DistributedNotificationCenter.default()
        d.addObserver(self, selector: #selector(lock), name: .init("com.apple.screenIsLocked"), object: nil)
        d.addObserver(self, selector: #selector(unlock), name: .init("com.apple.screenIsUnlocked"), object: nil)
        Log.write("启动 \(dry ? "（测试，不发送）" : "")辅助功能权限=\(AXIsProcessTrusted())")
        check()
        Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.check() }
    }
    func applicationWillTerminate(_ n: Notification) { engine.stop() }
    func applicationShouldHandleReopen(_ s: NSApplication, hasVisibleWindows f: Bool) -> Bool { asked = false; check(); return false }
    @objc func lock() { locked = true; engine.stop(); draw() }
    @objc func unlock() { locked = false; check() }

    func check() {
        if paused || locked { if engine.running { engine.stop() } }
        else if !AXIsProcessTrusted() {
            if !asked { asked = true; _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary) }
        } else if !engine.running { Log.write(engine.start() ? "按键监听已启动" : "按键监听启动失败") }
        else { engine.keepFirst() }
        draw()
    }
    func draw() {
        guard item != nil else { return }
        let icon: String
        if paused || locked { icon = "⌥停" } else if !engine.running { icon = "⌥?" }
        else { switch phase { case .idle: icon = dry ? "⌥测" : "⌥发"; case .listening: icon = "⌥听"; case .finishing: icon = "⌥等"; case .waiting: icon = "⌥候" } }
        if item.button?.title != icon { item.button?.title = icon }
        item.button?.toolTip = "\(appName) · \(last)"
    }
    func row(_ s: String, _ a: Selector? = nil, on: Bool = false) {
        let i = NSMenuItem(title: s, action: a, keyEquivalent: ""); i.target = self; i.state = on ? .on : .off; menu.addItem(i)
    }
    func menuWillOpen(_ m: NSMenu) {
        menu.removeAllItems()
        row(paused ? "已暂停" : engine.running ? "正常运行" : "需要打开辅助功能权限")
        row("上次：\(last)")
        menu.addItem(.separator())
        row("右 ⌥ 按一次开始说话，再按一次结束并发送")
        row("软件：Codex、Claude、Gemini、Antigravity、Muse、Grok Bot、WorkBuddy")
        row("网页（Chrome）：ChatGPT、Gemini、Grok、Muse、Antigravity")
        menu.addItem(.separator())
        if !engine.running && !paused { row("打开权限设置…", #selector(openPrivacy)) }
        row(paused ? "恢复自动发送" : "暂停自动发送", #selector(toggle))
        row("登录时自动运行", #selector(toggleLogin), on: FileManager.default.fileExists(atPath: agent.path))
        row("查看运行记录", #selector(openLog))
        menu.addItem(.separator())
        row("退出", #selector(quit))
    }
    @objc func openPrivacy() { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!) }
    @objc func openLog() { NSWorkspace.shared.open(Log.url) }
    @objc func toggle() { paused.toggle(); UserDefaults.standard.set(paused, forKey: "paused"); last = paused ? "已暂停" : "就绪"; check() }
    @objc func toggleLogin() {
        if FileManager.default.fileExists(atPath: agent.path) { try? FileManager.default.removeItem(at: agent) }
        else {
            let d: [String: Any] = ["Label": bundleID, "RunAtLoad": true, "ProgramArguments": ["/usr/bin/open", "-g", installed]]
            try? PropertyListSerialization.data(fromPropertyList: d, format: .xml, options: 0).write(to: agent)
        }
    }
    @objc func quit() { NSApp.terminate(nil) }
}
let app = NSApplication.shared
let delegate = App()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
