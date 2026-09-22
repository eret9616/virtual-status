import AppKit
import Cocoa
import CoreGraphics
import Foundation

// MARK: - CGEventField 常量
//
// 这些字段号没有公开常量,来自 CGEventTypes.h 的 CGEventField 枚举。
private let fSrcPID        = CGEventField(rawValue: 41)!
private let fDelta1        = CGEventField(rawValue: 11)!
private let fDelta2        = CGEventField(rawValue: 12)!
private let fPointDelta1   = CGEventField(rawValue: 96)!
private let fPointDelta2   = CGEventField(rawValue: 97)!
private let fFixedPtDelta1 = CGEventField(rawValue: 93)!
private let fFixedPtDelta2 = CGEventField(rawValue: 94)!

/// 拦下 UU 注入的滚动事件按比例缩小。
///
/// 远程用 UU 控这台 Mac 时,滚动条一滚就飞出去。2026-08-27 探测结果:
///
/// | | 正常鼠标滚轮 | UU 注入的 |
/// |---|---|---|
/// | line delta | ±1 | **±12** |
/// | pixel delta | ±10 | **±120** |
/// | 事件来源 | pid 0(内核 HID) | UURemoteServer |
/// | continuous 标记 | 否 | 是(伪装成触控板) |
/// | phase / momentum | began→changed→ended | 全是 none |
///
/// 387 个采样里 378 个是整齐的 ±12,没有任何中间值 —— 不是加速曲线,
/// 是 UU 把远端每一格滚动直接换算成固定 12 行,放大了 12 倍。UU 的 plist
/// 里没有任何滚动灵敏度键,本机这侧改不了;系统的 `com.apple.scrollwheel.scaling`
/// 已是 0,且对标记为 continuous 的事件无效。
///
/// UU 用 `CGEventPost(kCGHIDEventTap)` 从最上游的 HID 层注入(同一时刻在 HID
/// 层和 session 层各挂探针,两者读数完全一致,若 UU 直接 post 到 session 层
/// HID 层探针会是 0),所以只能在 session 层拦。
@MainActor
final class ScrollSlower: ObservableObject {
    /// 减速倍数。100 = 原速,17 ≈ UU 的 12 行压到 2 行。
    ///
    /// 这个值和 perApp 是 `@Published` 的 —— 它们只在用户调节时变,
    /// 不是每个滚动事件都变。参见 [UUControlMonitor] 里关于 MenuBarExtra
    /// 重算的注释。
    @Published var speedPercent: Double {
        didSet { defaults.set(speedPercent, forKey: Keys.speed) }
    }

    /// bundleID → 速度百分比。未列入的用全局 speedPercent。
    ///
    /// 存在的原因:macOS 只负责送事件,**怎么解释完全由 App 决定**。
    /// 一个 scrollWheel 事件同时带三套数据:pixel delta(Chrome/Safari/
    /// 原生 scroll view 用)、line delta(Ghostty/多数编辑器用)、
    /// 事件个数(Terminal.app 等老式 App 用,每事件固定滚 N 行)。
    /// 所以同一百分比下 Terminal 比 Ghostty 快 —— Ghostty 被减速两层
    /// (事件数÷N 再叠加每事件位移×scale),Terminal 只有一层。
    @Published var perApp: [String: Double] {
        didSet { defaults.set(perApp, forKey: Keys.perApp) }
    }

    /// bundleID → App 显示名,仅用于界面展示(App 没在跑时也能显示名字)。
    @Published var appNames: [String: String] {
        didSet { defaults.set(appNames, forKey: Keys.appNames) }
    }

    /// 用户手动关掉了减速(即使正被控也不减速)。
    @Published var userDisabled: Bool {
        didSet {
            defaults.set(userDisabled, forKey: Keys.userDisabled)
            syncTap()
        }
    }

    /// tap 是否真的建起来了。缺辅助功能权限时会是 false。
    @Published private(set) var tapAlive = false

    /// 上次建 tap 时是不是因为缺权限失败的。
    @Published private(set) var permissionOK = true

    /// 系统当前是否真的给了辅助功能授权。
    ///
    /// 菜单打开时读这个而不是 `permissionOK` —— 后者只在尝试建 tap 后才有意义,
    /// 而 tap 只在被控期间才建。若只看它,用户得先被控、先失败一次才看得到
    /// 授权提示,那时候人在远端反而最不方便处理。
    var isTrusted: Bool { AXIsProcessTrusted() }

    // 诊断数据,菜单打开时才读,不 publish
    private(set) var scaledCount = 0
    private(set) var droppedCount = 0
    private(set) var lastInLine = 0
    private(set) var lastOutLine = 0

    private enum Keys {
        static let speed = "scrollSpeedPercent"
        static let perApp = "scrollPerApp"
        static let appNames = "scrollAppNames"
        static let userDisabled = "scrollUserDisabled"
    }

    private let defaults = UserDefaults.standard

    /// 当前是否正被 UU 控制。由 UUControlMonitor 推进来。
    private var isControlled = false

    /// UU 的进程 pid 集合,用于只处理 UU 注入的事件。
    private var uuPIDs: Set<Int64> = []

    private var tap: CFMachPort?
    private var runLoopSrc: CFRunLoopSource?
    private var retryTimer: Timer?

    static let shared = ScrollSlower()

    private init() {
        if defaults.object(forKey: Keys.speed) == nil {
            defaults.set(17.0, forKey: Keys.speed)
        }
        speedPercent = defaults.double(forKey: Keys.speed)
        perApp = defaults.dictionary(forKey: Keys.perApp) as? [String: Double] ?? [:]
        appNames = defaults.dictionary(forKey: Keys.appNames) as? [String: String] ?? [:]
        userDisabled = defaults.bool(forKey: Keys.userDisabled)
    }

    // MARK: 外部驱动

    /// 由 UUControlMonitor 在被控状态翻转时调用。
    ///
    /// 减速器只在被控期间存在 —— 不被控时把 tap 彻底拆掉而不是留着空转,
    /// 这样系统上不残留 event tap,你本机的触控板/鼠标完全不经过我们。
    func setControlled(_ controlled: Bool, uuPIDs pids: Set<Int64>) {
        uuPIDs = pids
        guard controlled != isControlled else { return }
        isControlled = controlled
        syncTap()
    }

    /// 被控且用户没手动关 → tap 应该活着。
    private var shouldRun: Bool { isControlled && !userDisabled }

    private func syncTap() {
        if shouldRun {
            if !tapAlive { startTap() }
            startRetryTimerIfNeeded()
        } else {
            stopTap()
            retryTimer?.invalidate()
            retryTimer = nil
        }
    }

    /// 缺权限时反复重试 —— 用户在被控期间授权后能自动恢复,不用重启 App。
    private func startRetryTimerIfNeeded() {
        guard retryTimer == nil, !tapAlive else { return }
        let t = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                guard self.shouldRun, !self.tapAlive else {
                    self.retryTimer?.invalidate()
                    self.retryTimer = nil
                    return
                }
                self.startTap()
            }
        }
        RunLoop.main.add(t, forMode: .common)
        retryTimer = t
    }

    // MARK: Tap 生命周期

    private func startTap() {
        stopTap()
        let trusted = AXIsProcessTrusted()

        let mask: CGEventMask = (1 << CGEventType.scrollWheel.rawValue)
        guard let t = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            // 挂链尾。原本是为了跟 LinearMouse 共存(它在链头会把我们改过的
            // 事件重新加工回去);现在被控时 LinearMouse 会被退掉,两者不会
            // 同时在,但挂链尾依然更安全 —— 万一用户手动开了 LinearMouse。
            place: .tailAppendEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: { _, type, event, _ in
                if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                    DispatchQueue.main.async { ScrollSlower.shared.reEnable() }
                    return Unmanaged.passUnretained(event)
                }
                // tap 回调是 C 函数指针,只能走单例。
                let keep = ScrollSlower.shared.handleFromTap(event)
                return keep ? Unmanaged.passUnretained(event) : nil
            },
            userInfo: nil
        ) else {
            // 有权限却建不了 tap 是另一类问题,别误报成缺权限。
            permissionOK = trusted
            tapAlive = false
            return
        }

        tap = t
        permissionOK = true
        let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, t, 0)
        runLoopSrc = src
        CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
        CGEvent.tapEnable(tap: t, enable: true)
        tapAlive = true

        retryTimer?.invalidate()
        retryTimer = nil
    }

    private func stopTap() {
        if let t = tap { CGEvent.tapEnable(tap: t, enable: false) }
        if let s = runLoopSrc { CFRunLoopRemoveSource(CFRunLoopGetMain(), s, .commonModes) }
        tap = nil
        runLoopSrc = nil
        tapAlive = false
    }

    private func reEnable() {
        if let t = tap { CGEvent.tapEnable(tap: t, enable: true) }
    }

    /// 主动请求辅助功能授权(会弹系统对话框)。
    func promptForPermission() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as NSString
        AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }

    // MARK: 事件处理

    // 小数累加器:缩放后不足 1 行的余量攒起来,攒够才放行。
    //
    // 这是关键 —— 上游会把大 delta 拆成一堆 ±1(实测 LinearMouse 在链头
    // 把一个 ±12 拆成 636 个事件里 618 个 ±1)。若对每个 ±1 单独算
    // 1×0.17=0.17 → 四舍五入 0 → 再加个"保底 ±1 否则滚不动"的逻辑,
    // 结果是原样放过,缩放完全失效。
    private var accLine1 = 0.0, accLine2 = 0.0
    private var accPix1 = 0.0, accPix2 = 0.0
    private var lastEventTime = 0.0
    private var lastTargetBID = ""

    /// tap 回调进来的入口。返回 false 表示丢弃这个事件。
    ///
    /// nonisolated 因为 tap 回调不在 MainActor 上。内部只碰
    /// 累加器和 uuPIDs 这些不跨线程共享的状态。
    nonisolated func handleFromTap(_ event: CGEvent) -> Bool {
        MainActor.assumeIsolated { handle(event) }
    }

    private func handle(_ event: CGEvent) -> Bool {
        let pid = event.getIntegerValueField(fSrcPID)

        // 只处理 UU 注入的。你本机的触控板/鼠标原速通过 ——
        // 被控期间你自己也可能在机器前面操作。
        guard uuPIDs.contains(pid) else { return true }

        let l1 = Double(event.getIntegerValueField(fDelta1))
        let l2 = Double(event.getIntegerValueField(fDelta2))
        let p1 = Double(event.getIntegerValueField(fPointDelta1))
        let p2 = Double(event.getIntegerValueField(fPointDelta2))
        let x1 = event.getDoubleValueField(fFixedPtDelta1)
        let x2 = event.getDoubleValueField(fFixedPtDelta2)

        let now = CFAbsoluteTimeGetCurrent()

        // 按事件坐标(不是前台 App)识别目标 App 取它的专属比例。
        // macOS 把 scrollWheel 送给**鼠标指针下的窗口**,不一定是前台 App
        // —— 这也是能滚后台窗口的原因。
        let targetBID = appAt(event.location, now: now) ?? ""
        if targetBID != lastTargetBID {
            lastTargetBID = targetBID
            // 换 App 时清零余量,避免把上个 App 的欠账带过来
            accLine1 = 0; accLine2 = 0; accPix1 = 0; accPix2 = 0
        }
        let s = (perApp[targetBID] ?? speedPercent) / 100.0

        // 停止滚动超过 300ms 清空累加器,避免下次滚动"欠债"或"预支"
        if now - lastEventTime > 0.3 {
            accLine1 = 0; accLine2 = 0; accPix1 = 0; accPix2 = 0
        }
        lastEventTime = now

        // 换方向立即清零对应轴,否则反向滚动会先抵消旧余量、手感发粘
        if l1 != 0 && (l1 > 0) != (accLine1 >= 0) { accLine1 = 0; accPix1 = 0 }
        if l2 != 0 && (l2 > 0) != (accLine2 >= 0) { accLine2 = 0; accPix2 = 0 }

        func take(_ acc: inout Double, _ input: Double) -> Int64 {
            acc += input * s
            let whole = acc < 0 ? acc.rounded(.up) : acc.rounded(.down)  // 向零取整
            acc -= whole
            return Int64(whole)
        }

        let nl1 = take(&accLine1, l1)
        let nl2 = take(&accLine2, l2)
        let np1 = take(&accPix1, p1)
        let np2 = take(&accPix2, p2)

        // 有输入但缩放后整数部分全是 0 → 丢弃整个事件。
        //
        // 必须真丢弃(回调返回 nil)而不是传 delta=0:像 Terminal.app 这类
        // "按事件个数滚固定行数"的 App 根本不看 delta,传 0 它照样滚一格。
        let hadInput = (l1 != 0 || l2 != 0 || p1 != 0 || p2 != 0)
        if hadInput && nl1 == 0 && nl2 == 0 && np1 == 0 && np2 == 0 {
            droppedCount += 1
            lastInLine = Int(l1)
            lastOutLine = 0
            return false
        }

        event.setIntegerValueField(fDelta1, value: nl1)
        event.setIntegerValueField(fDelta2, value: nl2)
        event.setIntegerValueField(fPointDelta1, value: np1)
        event.setIntegerValueField(fPointDelta2, value: np2)
        event.setDoubleValueField(fFixedPtDelta1, value: x1 * s)
        event.setDoubleValueField(fFixedPtDelta2, value: x2 * s)

        scaledCount += 1
        lastInLine = Int(l1)
        lastOutLine = Int(nl1)
        return true
    }

    // MARK: 窗口归属查询

    private var winCache: [(pid: Int64, rect: CGRect)] = []
    private var winCacheTime = 0.0

    private func refreshWindowCache(_ now: Double) {
        guard now - winCacheTime > 0.5 else { return }   // 0.5s 内复用,别每个事件都查
        winCacheTime = now
        guard let list = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        else { return }

        let myPID = Int64(ProcessInfo.processInfo.processIdentifier)
        var out: [(pid: Int64, rect: CGRect)] = []
        for w in list {
            // 只看普通窗口层(0),跳过菜单栏/Dock/浮层
            guard let layer = w[kCGWindowLayer as String] as? Int, layer == 0,
                  let pid = w[kCGWindowOwnerPID as String] as? Int64,
                  let b = w[kCGWindowBounds as String] as? [String: CGFloat],
                  let x = b["X"], let y = b["Y"],
                  let ww = b["Width"], let hh = b["Height"]
            else { continue }
            if pid == myPID { continue }
            out.append((pid, CGRect(x: x, y: y, width: ww, height: hh)))
        }
        winCache = out   // CGWindowList 已按前后顺序返回,前面的在上层
    }

    /// 返回指针下窗口所属 App 的 bundleID。
    private func appAt(_ loc: CGPoint, now: Double) -> String? {
        refreshWindowCache(now)
        for w in winCache where w.rect.contains(loc) {
            if let app = NSRunningApplication(processIdentifier: pid_t(w.pid)) {
                return app.bundleIdentifier ?? "pid\(w.pid)"
            }
        }
        return nil
    }

    // MARK: 菜单用

    /// 鼠标指针当前所在窗口的 App,菜单打开时读。
    func appUnderCursor() -> (bundleID: String, name: String)? {
        let loc = NSEvent.mouseLocation
        // NSEvent.mouseLocation 是左下原点,CGWindowList 是左上原点,要翻转
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(loc) })
                ?? NSScreen.main else { return nil }
        let flipped = CGPoint(x: loc.x, y: screen.frame.maxY - loc.y)
        guard let bid = appAt(flipped, now: CFAbsoluteTimeGetCurrent()) else { return nil }
        let name = NSRunningApplication.runningApplications(withBundleIdentifier: bid)
            .first?.localizedName
            ?? appNames[bid]
            ?? bid.split(separator: ".").last.map(String.init)
            ?? bid
        return (bid, name)
    }

    func displayName(_ bundleID: String) -> String {
        if let n = appNames[bundleID], !n.isEmpty { return n }
        if let n = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .first?.localizedName { return n }
        return bundleID.split(separator: ".").last.map(String.init) ?? bundleID
    }

    func setOverride(_ bundleID: String, _ percent: Double, name: String? = nil) {
        perApp[bundleID] = percent
        if let n = name ?? NSRunningApplication
            .runningApplications(withBundleIdentifier: bundleID).first?.localizedName {
            appNames[bundleID] = n
        }
    }

    func clearOverride(_ bundleID: String) {
        perApp.removeValue(forKey: bundleID)
        appNames.removeValue(forKey: bundleID)
    }

    /// 状态文字。区分"没在被控"/"手动关了"/"正常跑"/"缺权限"。
    func statusText(isControlled: Bool) -> String {
        if !isTrusted { return "缺辅助功能权限" }
        if !isControlled { return "待机(未被控)" }
        if userDisabled { return "已手动关闭 · 原速" }
        if tapAlive { return "生效中 · \(Int(speedPercent))%" }
        return "未生效"
    }
}
