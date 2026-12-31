import Cocoa

func now() -> Double { ProcessInfo.processInfo.systemUptime }

/// 豆包语音浮窗是否在屏幕上。
func overlayVisible(_ pid: pid_t) -> Bool {
    (panels(pid) ?? []).contains { $0.level > 1_000_000 && (70...850).contains($0.width) && (20...170).contains($0.height) }
}
struct Voice {
    let mic, overlay: Bool
    static func read() -> Voice {
        guard let p = micPID() else { return Voice(mic: false, overlay: false) }
        return Voice(mic: recording(p) == true, overlay: overlayVisible(p))
    }
}

/// 只记录步骤和字数，绝不记录说了什么。
final class Log {
    static let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/DoubaoChatSender.log")
    private static let q = DispatchQueue(label: "log")
    private static let f: DateFormatter = { let f = DateFormatter(); f.dateFormat = "MM-dd HH:mm:ss.SSS"; return f }()
    static func write(_ s: String) {
        let line = f.string(from: Date()) + "  " + s + "\n"
        q.async {
            if let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? Int, size > 1_000_000 { try? FileManager.default.removeItem(at: url) }
            if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); try? h.close() }
            else { try? line.write(to: url, atomically: true, encoding: .utf8) }
        }
    }
}

/// 判断用户是不是真的切走了：连续两次确认才算，读不到则最多等 3 秒。
final class Watch {
    enum Result { case ok, again, stop(String) }
    private let t: Target
    private var changes = 0, blind: Double?
    init(_ t: Target) { self.t = t }
    func check() -> Result {
        switch t.front() {
        case .same: changes = 0; blind = nil; return .ok
        case .changed(let why): changes += 1; return changes >= 2 ? .stop(why) : .again
        case .unknown:
            blind = blind ?? now()
            return now() - blind! < 3 ? .again : .stop("读不到当前窗口")
        }
    }
}

/// 系统里所有的按键监听，后注册的排在前面，先拿到按键。
func eventTaps() -> [CGEventTapInformation] {
    var n: UInt32 = 0
    guard CGGetEventTapList(0, nil, &n) == .success, n > 0 else { return [] }
    var list = [CGEventTapInformation](repeating: CGEventTapInformation(), count: Int(n))
    guard CGGetEventTapList(n, &list, &n) == .success else { return [] }
    return Array(list.prefix(Int(n)))
}
/// 豆包有时会重新注册监听，排到我们前面，把右 Option 先收走，我们就再也收不到了。
func overtaken(_ taps: [CGEventTapInformation], me: pid_t, rival: pid_t) -> Bool {
    for t in taps where t.enabled && t.tapPoint == .cghidEventTap && t.eventsOfInterest & (1 << CGEventType.flagsChanged.rawValue) != 0 {
        if t.tappingProcess == me { return false }
        if t.tappingProcess == rival && t.options == .defaultTap { return true }
    }
    return false
}

/// 核心思路：不要求“第一次按键必须看到什么”。每次按下右 Option 的瞬间只看豆包是否正在录音：
/// 没在录音 = 这次是开始；正在录音 = 这次是结束，等文字写完就发送。
final class Engine {
    enum Phase: String { case idle, listening, finishing, waiting }
    static let marker: Int64 = 0x44424F
    let dry: Bool
    var changed: (Phase, String) -> Void = { _, _ in }
    private let q = DispatchQueue(label: "engine", qos: .userInteractive)
    private var phase = Phase.idle
    private var round = 0                       // 每次取消或重新开始都加一，旧的等待自动作废
    private var before: (pid: pid_t, draft: String?)?
    private var press: (at: Double, voice: Voice, clean: Bool)?   // 只在按键线程上使用
    private var tap: CFMachPort?
    private var loop: CFRunLoop?
    var rival: () -> pid_t? = micPID            // 豆包的进程号
    init(dry: Bool) { self.dry = dry }

    // MARK: 按键监听，单独一条线程，不会被其他工作拖慢
    var running: Bool { tap.map { CGEvent.tapIsEnabled(tap: $0) } ?? false }
    func start() -> Bool {
        if running { return true }
        stop()
        return attach()
    }
    private func attach() -> Bool {
        guard AXIsProcessTrusted() else { return false }
        let mask: CGEventMask = (1 << CGEventType.flagsChanged.rawValue) | (1 << CGEventType.keyDown.rawValue)
        guard let port = CGEvent.tapCreate(tap: .cghidEventTap, place: .headInsertEventTap, options: .listenOnly, eventsOfInterest: mask, callback: { _, type, e, ref in
            Unmanaged<Engine>.fromOpaque(ref!).takeUnretainedValue().event(type, e)
            return Unmanaged.passUnretained(e)
        }, userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return false }
        tap = port
        let t = Thread { [weak self] in
            self?.loop = CFRunLoopGetCurrent()
            CFRunLoopAddSource(CFRunLoopGetCurrent(), CFMachPortCreateRunLoopSource(nil, port, 0), .commonModes)
            CGEvent.tapEnable(tap: port, enable: true)
            CFRunLoopRun()
        }
        t.qualityOfService = .userInteractive
        t.start()
        usleep(50_000)
        return running
    }
    /// 被豆包排到后面时，重新排到最前。只换监听，不打断正在进行的这一轮。
    func keepFirst() {
        guard running, let p = rival(), overtaken(eventTaps(), me: getpid(), rival: p) else { return }
        // 右 Option 正按着时先不换，免得只收到半次按键。
        guard !CGEventSource.flagsState(.combinedSessionState).contains(.maskAlternate) else { return }
        detach()
        Log.write(attach() ? "豆包排到了前面，已重新排到最前" : "重新排到最前失败，稍后再试")
    }
    func stop() { cancel("已停止"); detach() }
    private func detach() {
        if let p = tap { CGEvent.tapEnable(tap: p, enable: false); CFMachPortInvalidate(p) }
        if let l = loop { CFRunLoopStop(l) }
        tap = nil; loop = nil
    }

    private func event(_ type: CGEventType, _ e: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let p = tap { CGEvent.tapEnable(tap: p, enable: true) }
            return
        }
        if e.getIntegerValueField(.eventSourceUserData) == Engine.marker { return }
        let key = e.getIntegerValueField(.keyboardEventKeycode)
        if type == .flagsChanged && key == 61 {
            if e.flags.contains(.maskAlternate) {
                let others = e.flags.intersection([.maskCommand, .maskControl, .maskShift])
                press = (now(), Voice.read(), others.isEmpty)
            } else if let p = press {
                press = nil
                guard p.clean, now() - p.at < 0.8 else { Log.write("右 ⌥ 未处理：\(p.clean ? "按住太久" : "和其他键一起按")"); return }
                q.async { self.tapped(p.voice) }
            }
            return
        }
        press?.clean = false                    // Option 组合键，不算单击
        if type == .keyDown {
            let esc = key == 53, typing = e.flags.intersection([.maskCommand, .maskControl]).isEmpty
            q.async {
                if esc { if self.phase != .idle { self.reset("Esc 已取消") } }
                // 等文字写完的一两秒里又打字，说明还想改。等对方回复时碰键盘不取消，文字真被改了才取消。
                else if typing && self.phase == .finishing { self.reset("你又在打字，保留文字不发送") }
            }
        }
    }

    // MARK: 流程，全部在 q 上执行
    private func set(_ p: Phase, _ s: String) {
        phase = p; Log.write("[\(p.rawValue)] \(s)")
        if dry { print(String(format: "%.3f", now()), p.rawValue, s); fflush(stdout) }
        DispatchQueue.main.async { self.changed(p, s) }
    }
    private func reset(_ why: String) { round += 1; before = nil; set(.idle, why) }
    func cancel(_ why: String) { q.async { if self.phase != .idle { self.reset(why) } } }

    private func tapped(_ v: Voice) {
        let ending = v.mic || (v.overlay && phase == .listening)
        Log.write("右 ⌥ 单击 · 录音中=\(v.mic) 浮窗=\(v.overlay) · 判断为\(ending ? "结束" : "开始") · 前台 \(NSWorkspace.shared.frontmostApplication?.localizedName ?? "未知")")
        round += 1
        if ending { finish() } else { begin() }
    }

    private func begin() {
        guard Target.frontIsAllowed() else { phase = .idle; before = nil; return }
        do {
            let t = try Target.current()
            t.wakeAccessibility()
            let d = t.editor().flatMap(t.draft)
            before = (t.pid, d)
            set(.listening, "开始说话 · \(t.client.name) · 原有 \(d.map { String($0.count) } ?? "未知") 字")
        } catch Target.Failure.notAllowed(let s) { reset("不处理：\(s)") }
        catch { before = nil; set(.listening, "开始说话，暂时读不到输入框") }
    }

    private func finish() {
        let t: Target
        do { t = try Target.current() }
        catch Target.Failure.notAllowed(let s) { reset("不发送：\(s)"); return }
        catch { reset("不发送：读不到当前窗口"); return }
        t.wakeAccessibility()
        set(.finishing, "结束说话，等文字写完 · \(t.client.name)")
        let id = round, began = now()
        var gone: Double?, last: String?, steady = now()
        let watch = Watch(t)
        func poll() {
            guard round == id else { return }
            switch watch.check() {
            case .stop(let why): reset("不发送：\(why)"); return
            case .again: q.asyncAfter(deadline: .now() + 0.08, execute: poll); return
            case .ok: break
            }
            let v = Voice.read(), n = now(), e = t.editor()
            let d = e.flatMap(t.draft)
            if d != last { last = d; steady = n }
            if v.mic {
                gone = nil
                // 豆包仍在录音，说明刚才那下其实是开始。改记为正在听，下一次按键照常结束并发送。
                if n - began > 1.5 { before = nil; set(.listening, "豆包仍在录音，继续听"); return }
            } else if !v.overlay || n - began > 8 { gone = gone ?? n }
            if let g = gone, n - g >= 0.3, n - steady >= (d == nil ? 1.0 : 0.6) { submit(t, id, d); return }
            guard n - began < 20 else { reset("等待超时，保留文字"); return }
            q.asyncAfter(deadline: .now() + 0.08, execute: poll)
        }
        poll()
    }

    private func submit(_ t: Target, _ id: Int, _ draft: String?, queue: Bool = true) {
        if let d = draft, d.isEmpty || (before?.pid == t.pid && before?.draft == d) { reset("没有新文字，不发送"); return }
        if let e = t.editor(), let why = t.forbidden(e) { reset("不发送：焦点在\(why)"); return }
        let began = now()
        var free = 0, blank: Double?
        let watch = Watch(t)
        func poll() {
            guard round == id else { return }
            switch watch.check() {
            case .stop(let why): reset("不发送：\(why)"); return
            case .again: q.asyncAfter(deadline: .now() + 0.08, execute: poll); return
            case .ok: break
            }
            let e = t.editor()
            if let d = draft {
                if let cur = e.flatMap(t.draft) {
                    blank = nil
                    guard cur == d else { reset("文字被改动，保留不发送"); return }
                } else {                         // 焦点离开输入框，或软件一时没应答
                    blank = blank ?? now()
                    guard now() - blank! < 3 else { reset("不发送：光标不在输入框里了"); return }
                    q.asyncAfter(deadline: .now() + 0.15, execute: poll); return
                }
            }
            if Voice.read().mic { reset("又开始录音，等下一次结束"); return }
            if let e = e, t.replying(e) {
                free = 0
                if queue && t.host == nil && t.client.name == "Codex" { fire(t, id, draft, queue: true); return }
                if phase != .waiting { set(.waiting, "对方还在回复，等它说完再发") }
                guard now() - began < 1800 else { reset("等了 30 分钟，保留文字"); return }
                q.asyncAfter(deadline: .now() + 0.5, execute: poll); return
            }
            free += 1
            // 等过回复的，要连续两次确认已经停下，避免中途切换按钮时误发。
            if phase == .waiting && free < 3 { q.asyncAfter(deadline: .now() + 0.4, execute: poll); return }
            if !CGEventSource.flagsState(.combinedSessionState).intersection([.maskAlternate, .maskCommand, .maskControl, .maskShift]).isEmpty {
                guard now() - began < 1800 else { return }
                q.asyncAfter(deadline: .now() + 0.05, execute: poll); return
            }
            fire(t, id, draft)
        }
        poll()
    }

    private func fire(_ t: Target, _ id: Int, _ draft: String?, queue: Bool = false) {
        let size = draft.map { "\($0.count) 字" } ?? "字数未知"
        if dry {
            let e = t.editor()
            Log.write("测试核对 · 输入框=\(e != nil) 发送按钮=\(e.flatMap(t.sendButton).map(label) ?? "没找到")")
            reset("【测试】已拦截\(queue ? "排队" : "发送") 1 次 · \(t.client.name) · \(size)"); return
        }
        let src = CGEventSource(stateID: .hidSystemState), keys: CGEventFlags = queue ? codexQueueKeys() : []
        for down in [true, false] {
            let k = CGEvent(keyboardEventSource: src, virtualKey: 36, keyDown: down)!
            k.flags = keys; k.setIntegerValueField(.eventSourceUserData, value: Engine.marker)
            k.post(tap: .cghidEventTap); usleep(25_000)
        }
        Log.write("\(queue ? "对方在回复，已交给 Codex 排队" : "已按回车") · \(t.client.name) · \(size)")
        guard let d = draft else { reset("已按回车发送（无法核对）"); return }
        let began = now(); var clicked = false
        func check() {
            guard round == id else { return }
            if case .changed = t.front() { reset("已按回车发送"); return }
            let e = t.editor(), left = e.flatMap(t.draft)
            // 输入框里原来的文字没了，就是发出去了。
            if e != nil, left != d { reset("\(queue ? "已排队，对方回复完自动发出" : "已发送") · \(t.client.name) · \(size)"); return }
            if queue {
                // 排队没生效就退回老办法：等对方回复完再按回车。
                if now() - began > 1.5 { Log.write("排队没生效，改为等待"); submit(t, id, draft, queue: false); return }
                q.asyncAfter(deadline: .now() + 0.15, execute: check); return
            }
            if now() - began > 1.3 && !clicked, let e = e, let b = t.sendButton(e) {
                clicked = true
                let r = AXUIElementPerformAction(b, kAXPressAction as CFString)
                Log.write("回车没生效，改点发送按钮 · \(r == .success ? "已点击" : "点击失败")")
            }
            guard now() - began < 3.5 else { reset("没有发出去，文字还在输入框里"); return }
            q.asyncAfter(deadline: .now() + 0.15, execute: check)
        }
        q.asyncAfter(deadline: .now() + 0.2, execute: check)
    }
}
