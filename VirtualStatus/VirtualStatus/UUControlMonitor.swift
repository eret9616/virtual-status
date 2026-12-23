import AppKit
import Darwin
import Foundation

// MARK: - 检测

/// UURemoteServer 的 socket 快照。
///
/// 判据来自 2026-09-17 的实测：被控期间 69 次采样全部是 `listen == 6`，
/// 断开后 10 次采样全部是 `listen == 0`，切换发生在同一秒内，无过渡态。
/// 这些 LISTEN socket 是 UU 为 P2P 直连开的，只在会话存在时存在。
///
/// 另外两个看起来能用但实际不行的指标：
/// - CPU：被控时 10~15%，但空闲时有瞬时毛刺能冲到 15%，单独用会误判。
/// - 线程数：被控 28 / 空闲 24，但断开后要几十秒才慢慢降回去，会误报"还在被控"。
struct SocketStats {
    var listen = 0
    var established = 0
    var udp = 0

    /// UU 有没有在给远端开 P2P 监听 —— 即这台机器是否正被控制。
    var isControlled: Bool { listen > 0 }
}

enum UUDetector {
    /// UURemoteServer 的可执行文件路径后缀。UU 有四个进程常驻
    /// (UURemoteDaemon / UURemoteService / UURemote / UURemoteServer)，
    /// 只有 Helpers/UURemoteServer 这个负责实际的串流与 P2P。
    private static let serverPathSuffix = "UURemote.app/Contents/Helpers/UURemoteServer"

    /// UU 各进程所在的目录前缀。滚动减速要认出「事件是 UU 注入的」,
    /// 而注入方可能是这四个进程里的任意一个,所以按 bundle 路径整体匹配。
    private static let bundlePathFragment = "UURemote.app/Contents/"

    /// 缓存住 UURemoteServer 的 pid。
    ///
    /// 找 pid 要遍历全系统进程并对每个调 `proc_pidpath`,实测 0.64ms;
    /// 而拿已知 pid 读 socket 只要 0.03ms。UURemoteServer 是常驻进程,
    /// pid 几乎不变,所以缓存起来,只在读不到时才重新找。
    private static var cachedPid: pid_t?

    /// 当前是否正被网易 UU 远程控制。UU 没装或没跑都算 nil。
    static func currentStats() -> SocketStats? {
        if let pid = cachedPid, let stats = socketStats(pid: pid) {
            return stats
        }
        // 缓存失效(进程重启或首次调用),重新找一次。
        guard let pid = findServerPid() else {
            cachedPid = nil
            return nil
        }
        cachedPid = pid
        return socketStats(pid: pid)
    }

    /// UU 全部进程的 pid。滚动减速用它判断事件来源。
    ///
    /// 只在被控状态翻转时调一次(遍历全进程 0.64ms),不进轮询热路径。
    static func allUUPIDs() -> Set<Int64> {
        var result: Set<Int64> = []
        forEachProcess { pid, path in
            if path.contains(bundlePathFragment) {
                result.insert(Int64(pid))
            }
        }
        return result
    }

    private static func findServerPid() -> pid_t? {
        var found: pid_t?
        forEachProcess { pid, path in
            if found == nil, path.hasSuffix(serverPathSuffix) {
                found = pid
            }
        }
        return found
    }

    /// 遍历全系统进程,对每个给出 (pid, 可执行文件路径)。
    private static func forEachProcess(_ body: (pid_t, String) -> Void) {
        var size = proc_listpids(UInt32(PROC_ALL_PIDS), 0, nil, 0)
        guard size > 0 else { return }

        let capacity = Int(size) / MemoryLayout<pid_t>.size + 64
        var pids = [pid_t](repeating: 0, count: capacity)
        size = proc_listpids(UInt32(PROC_ALL_PIDS), 0, &pids, size)
        guard size > 0 else { return }

        let count = min(Int(size) / MemoryLayout<pid_t>.size, capacity)
        var pathBuf = [CChar](repeating: 0, count: 4096)

        for pid in pids.prefix(count) where pid > 0 {
            pathBuf.withUnsafeMutableBufferPointer {
                $0.baseAddress?.update(repeating: 0, count: $0.count)
            }
            guard proc_pidpath(pid, &pathBuf, 4096) > 0 else { continue }
            body(pid, String(cString: pathBuf))
        }
    }

    /// 用 libproc 直接读进程的 socket 状态。
    /// 等价于 `lsof -a -p <pid> -i`，但不用 fork 子进程 —— 这个函数每 1.5s 调一次，
    /// 每次都起一个 lsof 太浪费。UURemoteServer 跟本 App 同用户，读 fd 不需要额外授权。
    private static func socketStats(pid: pid_t) -> SocketStats? {
        let bufSize = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard bufSize > 0 else { return nil }

        let capacity = Int(bufSize) / MemoryLayout<proc_fdinfo>.stride + 32
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: capacity)
        let used = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, bufSize)
        guard used > 0 else { return nil }

        let count = min(Int(used) / MemoryLayout<proc_fdinfo>.stride, capacity)
        var stats = SocketStats()

        for fd in fds.prefix(count) where fd.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) {
            var info = socket_fdinfo()
            let got = proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDSOCKETINFO,
                                    &info, Int32(MemoryLayout<socket_fdinfo>.size))
            guard got > 0 else { continue }

            switch info.psi.soi_kind {
            case Int32(SOCKINFO_TCP):
                // BSD tcp_fsm.h: TCPS_LISTEN = 1, TCPS_ESTABLISHED = 4
                switch info.psi.soi_proto.pri_tcp.tcpsi_state {
                case 1: stats.listen += 1
                case 4: stats.established += 1
                default: break
                }
            case Int32(SOCKINFO_IN):
                stats.udp += 1
            default:
                break
            }
        }
        return stats
    }
}

// MARK: - 监控与联动

@MainActor
final class UUControlMonitor: ObservableObject {
    /// 当前是否被控（已过防抖）。
    ///
    /// 只有这个值和三个开关是 `@Published` —— 它们真的变了才需要重画菜单栏。
    /// socket 计数之类每周期都在变的东西**不能** publish：`MenuBarExtra` 即使
    /// 菜单是关着的也会跟着重算内容，实测每 1.5s publish 一次会白烧 1.2% CPU，
    /// 而检测本身只占 0.002%。
    @Published private(set) var isControlled = false

    /// UU 有没有在跑。没跑时菜单里区分显示，避免"没被控"和"UU 没开"混淆。
    /// 菜单打开时才读，不 publish。
    private(set) var isUURunning = false

    /// 最近一次读到的原始 socket 数，菜单里展示用于排查。同样不 publish。
    private(set) var stats = SocketStats()

    @Published var automationEnabled: Bool {
        didSet {
            defaults.set(automationEnabled, forKey: Keys.automation)
            if automationEnabled { applyPolicy(force: true) }
        }
    }

    @Published var manageDock: Bool {
        didSet {
            defaults.set(manageDock, forKey: Keys.manageDock)
            if automationEnabled && manageDock { applyDock(showDock: isControlled) }
        }
    }

    @Published var manageLinearMouse: Bool {
        didSet {
            defaults.set(manageLinearMouse, forKey: Keys.manageLinearMouse)
            if automationEnabled && manageLinearMouse { applyLinearMouse(shouldRun: !isControlled) }
        }
    }

    @Published var manageViewSonic: Bool {
        didSet {
            defaults.set(manageViewSonic, forKey: Keys.manageViewSonic)
            // 打开就按当前状态对齐;关掉时如果屏是我们断的,接回去,别让它一直断着。
            applyViewSonic(controlled: automationEnabled && manageViewSonic && isControlled)
        }
    }

    @Published var manageScrollSlower: Bool {
        didSet {
            defaults.set(manageScrollSlower, forKey: Keys.manageScrollSlower)
            applyScrollSlower()
        }
    }

    /// 滚动减速引擎。被控时自动启用,断开自动停。
    let scroll = ScrollSlower.shared

    private enum Keys {
        static let automation = "automationEnabled"
        static let manageDock = "manageDock"
        static let manageLinearMouse = "manageLinearMouse"
        static let manageScrollSlower = "manageScrollSlower"
        static let manageViewSonic = "manageViewSonic"
        static let viewSonicDisconnectedByUs = "viewSonicDisconnectedByUs"
        static let mainDisplayBeforeViewSonicOff = "mainDisplayBeforeViewSonicOff"
    }

    private let defaults = UserDefaults.standard
    private var timer: Timer?

    /// 空闲时的轮询间隔。空闲是绝大多数时间,这里才是省电的关键。
    /// 代价是手机连上后最多等 5 秒 Dock 才出来。
    private let idleInterval: TimeInterval = 5

    /// 被控时的轮询间隔。这时候 UU 自己在烧 10~15% CPU,
    /// 我们这点开销是噪声,所以可以查勤一点,好快速发现断开。
    private let controlledInterval: TimeInterval = 2

    /// 允许系统把我们的唤醒和别的唤醒合并,而不是单独唤醒一次 CPU。
    /// 能耗的大头是唤醒次数(打断芯片深度睡眠),不是那 0.03ms 的计算量。
    private let toleranceRatio = 0.5

    /// 断开时需要几次确认。连接方向不防抖 —— 想让 Dock 尽快出来;
    /// 断开方向留 2 次,防串流重连之类的瞬时抖动导致 Dock 和 LinearMouse 横跳。
    private let disconnectConfirmations = 2
    private var pendingCount = 0

    /// 上次真正下发过的状态。nil 表示还没下发过,用于启动时强制对齐一次。
    private var appliedState: Bool?

    init() {
        if defaults.object(forKey: Keys.automation) == nil {
            defaults.set(true, forKey: Keys.automation)
            defaults.set(true, forKey: Keys.manageDock)
            defaults.set(true, forKey: Keys.manageLinearMouse)
        }
        if defaults.object(forKey: Keys.manageScrollSlower) == nil {
            defaults.set(true, forKey: Keys.manageScrollSlower)
        }
        if defaults.object(forKey: Keys.manageViewSonic) == nil {
            defaults.set(true, forKey: Keys.manageViewSonic)
        }
        automationEnabled = defaults.bool(forKey: Keys.automation)
        manageDock = defaults.bool(forKey: Keys.manageDock)
        manageLinearMouse = defaults.bool(forKey: Keys.manageLinearMouse)
        manageScrollSlower = defaults.bool(forKey: Keys.manageScrollSlower)
        manageViewSonic = defaults.bool(forKey: Keys.manageViewSonic)

        // UU 断开时会锁屏,锁屏期间不接回;解锁那一刻马上补上,不等下一轮轮询。
        unlockObserver = UnlockObserver { [weak self] in
            Task { @MainActor in self?.retryViewSonicReconnectIfNeeded() }
        }

        poll(initial: true)
        rescheduleTimer()
    }

    private var unlockObserver: UnlockObserver?

    deinit { timer?.invalidate() }

    /// 按当前状态换定时器频率。只在状态翻转时调,不是每周期都重建。
    private func rescheduleTimer() {
        let interval = isControlled ? controlledInterval : idleInterval
        if let t = timer, t.timeInterval == interval { return }

        timer?.invalidate()
        let t = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.poll() }
        }
        t.tolerance = interval * toleranceRatio
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func refresh() { poll(initial: true) }

    /// 菜单打开时调，返回当场读的实时值。
    ///
    /// 一次只要 0.03ms，所以直接在 view body 里调也无所谓。这样菜单里的
    /// socket 计数不依赖 `@Published`，也就不会为了刷新几个诊断数字
    /// 让菜单栏每 1.5s 重画一遍。数字在菜单打开的那一刻更新。
    @discardableResult
    func liveSnapshot() -> (stats: SocketStats, uuRunning: Bool) {
        if let s = UUDetector.currentStats() {
            stats = s
            isUURunning = true
        } else {
            stats = SocketStats()
            isUURunning = false
        }
        return (stats, isUURunning)
    }

    // MARK: 轮询

    /// 轮询只做一件事：判断被控状态有没有变，变了就下发联动。
    /// 不碰任何 `@Published` 属性（除了状态真的翻转时的 `isControlled`），
    /// 所以稳态下这个定时器对 UI 零影响。
    private func poll(initial: Bool = false) {
        guard let s = UUDetector.currentStats() else {
            isUURunning = false
            stats = SocketStats()
            settle(on: false, immediately: initial)
            retryViewSonicReconnectIfNeeded()
            return
        }
        isUURunning = true
        stats = s
        settle(on: s.isControlled, immediately: initial)
        retryViewSonicReconnectIfNeeded()
    }

    /// 状态机:连接立即认,断开要连续 `disconnectConfirmations` 次才认。
    private func settle(on newState: Bool, immediately: Bool) {
        if newState == isControlled {
            pendingCount = 0
            // 状态没变,但可能是首次运行还没对齐过实际设置。
            if immediately { applyPolicy() }
            return
        }

        // 连接方向(false→true)不等确认,想让 Dock 尽快出来。
        // 启动时也直接认,好立刻对齐。
        if newState || immediately {
            pendingCount = 0
            isControlled = newState
            applyPolicy()
            rescheduleTimer()
            return
        }

        // 断开方向要确认,防瞬时抖动。
        pendingCount += 1
        guard pendingCount >= disconnectConfirmations else { return }
        pendingCount = 0
        isControlled = newState
        applyPolicy()
        rescheduleTimer()
    }

    // MARK: 联动动作

    /// 被控 → 关 LinearMouse、显示 Dock、开滚动减速；
    /// 空闲 → 开 LinearMouse、隐藏 Dock、停滚动减速。
    ///
    /// 被控时关 LinearMouse 是因为 UU 用 `CGEventPost(kCGHIDEventTap)` 从 HID 层注入
    /// 事件，LinearMouse 会在下游把这些事件再加工一遍，手感全乱；显示 Dock 是因为
    /// 手机端点 Dock 比记快捷键方便；滚动减速是因为 UU 把远端每格滚动放大 12 倍。
    private func applyPolicy(force: Bool = false) {
        // 滚动减速不受「自动切换」总开关管 —— 它是被控期间的核心体验,
        // 总开关关掉通常是不想让 Dock/LinearMouse 被动,不代表想让滚动飞出去。
        applyScrollSlower()

        guard automationEnabled else { return }
        guard force || appliedState != isControlled else { return }
        appliedState = isControlled

        if manageDock { applyDock(showDock: isControlled) }
        if manageLinearMouse { applyLinearMouse(shouldRun: !isControlled) }
        if manageViewSonic { applyViewSonic(controlled: isControlled) }
    }

    // MARK: 优派显示器

    /// 是不是我们断开的。只接回自己断的,用户自己在 BetterDisplay 里断的不碰。
    /// 存盘是为了 App 在被控期间重启后,断开时还知道要接回去。
    private var viewSonicDisconnectedByUs: Bool {
        get { defaults.bool(forKey: Keys.viewSonicDisconnectedByUs) }
        set { defaults.set(newValue, forKey: Keys.viewSonicDisconnectedByUs) }
    }

    /// 串行执行,保证「断开」和「接回」按状态翻转的顺序发给 BetterDisplay。
    private var viewSonicTask: Task<Void, Never>?
    private var viewSonicInFlight = 0

    /// 被控 → 屏连着就断开;空闲 → 是我们断的就接回。
    /// 只在状态翻转时做一次,期间用户或系统又改了连接状态就随它,不来回抢。
    private func applyViewSonic(controlled: Bool) {
        let previous = viewSonicTask
        viewSonicInFlight += 1
        viewSonicTask = Task { @MainActor [weak self] in
            await previous?.value
            guard let self else { return }
            defer { self.viewSonicInFlight -= 1 }
            if controlled {
                guard !self.viewSonicDisconnectedByUs,
                      await ViewSonicDisplay.isConnected() == true else { return }
                // 先记下再断:断开要几秒才生效,回读超时也得保证空闲时会接回。
                self.viewSonicDisconnectedByUs = true
                self.defaults.set(Int(CGMainDisplayID()), forKey: Keys.mainDisplayBeforeViewSonicOff)
                await ViewSonicDisplay.setConnected(false)
            } else {
                guard self.viewSonicDisconnectedByUs, !Self.isScreenLocked else { return }
                guard await ViewSonicDisplay.setConnected(true) else { return }
                self.viewSonicDisconnectedByUs = false
                await self.restoreMainDisplayAfterReconnect()
            }
        }
    }

    /// 接回后 macOS 会按它存的布局把优派设成主屏,Dock 跟着乱、划不出来。
    /// 等布局切完,把主屏改回断开前那块,再重启 Dock 让它按新布局重排。
    private func restoreMainDisplayAfterReconnect() async {
        try? await Task.sleep(nanoseconds: 3_000_000_000)
        let saved = defaults.integer(forKey: Keys.mainDisplayBeforeViewSonicOff)
        if saved > 0, CGMainDisplayID() != CGDirectDisplayID(saved),
           CGDisplayIsActive(CGDirectDisplayID(saved)) != 0 {
            await ViewSonicDisplay.setMain(displayID: UInt32(saved))
            try? await Task.sleep(nanoseconds: 2_000_000_000)
        }
        run("/usr/bin/killall", ["Dock"])
    }

    /// 屏幕是否锁着。UU 断开时会锁屏。
    private static var isScreenLocked: Bool {
        guard let d = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return d["CGSSessionScreenIsLocked"] as? Bool ?? false
    }

    /// 空闲时只要屏还是我们断的就接回:接回失败(比如 BetterDisplay 当时没开)
    /// 或者被控期间关了开关,都靠这里在之后的轮询里补上。不看开关,断了就得还。
    private func retryViewSonicReconnectIfNeeded() {
        guard !isControlled, viewSonicDisconnectedByUs, viewSonicInFlight == 0 else { return }
        applyViewSonic(controlled: false)
    }

    private func applyScrollSlower() {
        guard manageScrollSlower else {
            scroll.setControlled(false, uuPIDs: [])
            return
        }
        // 只在真被控时才去遍历进程拿 pid 列表(0.64ms),不进轮询热路径。
        let pids = isControlled ? UUDetector.allUUPIDs() : []
        scroll.setControlled(isControlled, uuPIDs: pids)
    }

    private func applyDock(showDock: Bool) {
        setDockAutoHide(!showDock)
    }

    private func setDockAutoHide(_ hide: Bool) {
        // 已经是目标状态就不动，避免无谓地重启 Dock。
        let current = UserDefaults(suiteName: "com.apple.dock")?.bool(forKey: "autohide")
        if current == hide { return }

        run("/usr/bin/defaults", ["write", "com.apple.dock", "autohide", "-bool", hide ? "true" : "false"])
        // Dock 只在启动时读这个键，必须重启它才生效。
        run("/usr/bin/killall", ["Dock"])
    }

    private func applyLinearMouse(shouldRun: Bool) {
        let running = NSRunningApplication
            .runningApplications(withBundleIdentifier: Self.linearMouseBundleID)

        if shouldRun {
            guard running.isEmpty else { return }
            guard let url = NSWorkspace.shared
                .urlForApplication(withBundleIdentifier: Self.linearMouseBundleID) else { return }
            let config = NSWorkspace.OpenConfiguration()
            config.activates = false
            NSWorkspace.shared.openApplication(at: url, configuration: config)
        } else {
            // terminate() 走正常退出流程，让它保存自己的状态。
            running.forEach { $0.terminate() }
        }
    }

    static let linearMouseBundleID = "com.lujjjh.LinearMouse"

    var isLinearMouseRunning: Bool {
        !NSRunningApplication
            .runningApplications(withBundleIdentifier: Self.linearMouseBundleID).isEmpty
    }

    var isDockHidden: Bool {
        UserDefaults(suiteName: "com.apple.dock")?.bool(forKey: "autohide") ?? false
    }

    @discardableResult
    private func run(_ path: String, _ args: [String]) -> Bool {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: path)
        task.arguments = args
        do {
            try task.run()
            task.waitUntilExit()
            return task.terminationStatus == 0
        } catch {
            return false
        }
    }
}

/// 收系统解锁通知。分布式通知必须 deliverImmediately,菜单栏 App 不在前台时默认会被挂起。
private final class UnlockObserver: NSObject {
    private let handler: () -> Void

    init(_ handler: @escaping () -> Void) {
        self.handler = handler
        super.init()
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(fire),
            name: Notification.Name("com.apple.screenIsUnlocked"), object: nil,
            suspensionBehavior: .deliverImmediately)
    }

    @objc private func fire() { handler() }
}
