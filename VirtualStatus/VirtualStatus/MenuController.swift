import AppKit
import Combine

/// 菜单栏图标 + 下拉菜单。
///
/// 用 AppKit 而不是 SwiftUI 的 `MenuBarExtra`,唯一原因是**默认菜单样式塞不进
/// 滑块**(见 [SliderMenuItemView] 的注释)。外观、勾选样式、⌘R/⌘Q 快捷键
/// 都和原来的 SwiftUI 版本保持一致。
///
/// 菜单每次打开时在 `menuNeedsUpdate` 里整份重建。这样诊断数字、指针下的 App
/// 这些不走 `@Published` 的实时值都是打开那一刻读的,不会为了刷新它们而让菜单栏
/// 每个轮询周期重画一遍(SwiftUI 版本靠 `liveSnapshot()` 达到同样效果)。
@MainActor
final class MenuController: NSObject, NSMenuDelegate {
    private let monitor: UUControlMonitor
    private let scroll = ScrollSlower.shared
    private var statusItem: NSStatusItem!
    private var bag = Set<AnyCancellable>()

    /// 快捷档。17% ≈ UU 的 12 行压到 2 行。
    private let presets: [Double] = [5, 10, 17, 25, 50, 100]

    init(monitor: UUControlMonitor) {
        self.monitor = monitor
        super.init()

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        updateIcon()

        // 图标只在"被控/空闲"翻转时变,跟着 @Published 走就够
        monitor.$isControlled
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.updateIcon() }
            .store(in: &bag)
    }

    private func updateIcon() {
        let name = monitor.isControlled
            ? "iphone.gen3.radiowaves.left.and.right"
            : "display"
        let img = NSImage(systemSymbolName: name, accessibilityDescription: "VirtualStatus")
        img?.isTemplate = true
        statusItem.button?.image = img
    }

    // MARK: - 菜单构建

    func menuNeedsUpdate(_ menu: NSMenu) {
        // 菜单打开时当场读一次实时值(0.03ms)
        let live = monitor.liveSnapshot()
        let cursorApp = scroll.appUnderCursor()

        menu.removeAllItems()

        // ── 状态 ──────────────────────────────────
        let stateTitle: String
        if monitor.isControlled {
            stateTitle = "被网易 UU 控制中"
        } else if live.uuRunning {
            stateTitle = "空闲（UU 待机）"
        } else {
            stateTitle = "空闲（UU 未运行）"
        }
        menu.addItem(disabled(stateTitle))
        menu.addItem(.separator())

        // ── Dock / LinearMouse / 优派显示器 自动切换 ──
        menu.addItem(check("自动切换",
                           on: monitor.automationEnabled,
                           action: #selector(toggleAutomation)))
        menu.addItem(check("管 Dock", on: monitor.manageDock,
                           action: #selector(toggleDock),
                           enabled: monitor.automationEnabled))
        menu.addItem(check("管 LinearMouse", on: monitor.manageLinearMouse,
                           action: #selector(toggleLinearMouse),
                           enabled: monitor.automationEnabled))
        menu.addItem(check("管优派显示器", on: monitor.manageViewSonic,
                           action: #selector(toggleViewSonic),
                           enabled: monitor.automationEnabled))
        menu.addItem(.separator())

        // ── 滚动减速 ──────────────────────────────
        menu.addItem(disabled("滚动减速：\(scroll.statusText(isControlled: monitor.isControlled))"))
        menu.addItem(check("被控时自动减速", on: monitor.manageScrollSlower,
                           action: #selector(toggleManageScroll)))
        menu.addItem(check("临时关掉减速（原速）", on: scroll.userDisabled,
                           action: #selector(toggleUserDisabled),
                           enabled: monitor.manageScrollSlower))

        if !scroll.isTrusted {
            let warn = NSMenuItem(title: "⚠️ 需要辅助功能授权，点此开启…",
                                  action: #selector(promptPermission), keyEquivalent: "")
            warn.target = self
            menu.addItem(warn)
        }

        // 全局速度 —— 可拖滑块
        let speedItem = NSMenuItem()
        speedItem.view = SliderMenuItemView(
            title: "全局速度", value: scroll.speedPercent, range: 1...100,
            hint: { [weak self] v in self?.lineHint(v) ?? "" }
        ) { [weak self] v in self?.scroll.speedPercent = v }
        menu.addItem(speedItem)

        // 快捷档仍留一份,一步到位
        let presetItem = NSMenuItem(title: "常用档位", action: nil, keyEquivalent: "")
        let presetSub = NSMenu()
        for p in presets {
            let it = NSMenuItem(title: labelFor(p),
                                action: #selector(setGlobalSpeed(_:)), keyEquivalent: "")
            it.target = self
            it.representedObject = p
            it.state = scroll.speedPercent == p ? .on : .off
            presetSub.addItem(it)
        }
        presetItem.submenu = presetSub
        menu.addItem(presetItem)

        // ── 指针下的 App 单独设置 ──────────────────
        // 不同 App 对滚动事件的解释方式不同,Terminal.app 这类只数事件个数的
        // 会比 Ghostty 快,得单独调。
        if let app = cursorApp {
            menu.addItem(.separator())
            if let cur = scroll.perApp[app.bundleID] {
                let appSlider = NSMenuItem()
                appSlider.view = SliderMenuItemView(
                    title: "「\(app.name)」", value: cur, range: 1...100,
                    hint: { [weak self] v in self?.lineHint(v) ?? "" }
                ) { [weak self] v in
                    self?.scroll.setOverride(app.bundleID, v, name: app.name)
                }
                menu.addItem(appSlider)

                let clear = NSMenuItem(title: "取消「\(app.name)」的专属（用全局）",
                                       action: #selector(clearOverride(_:)), keyEquivalent: "")
                clear.target = self
                clear.representedObject = app.bundleID
                menu.addItem(clear)
            } else {
                let add = NSMenuItem(title: "「\(app.name)」单独设置",
                                     action: #selector(addOverride(_:)), keyEquivalent: "")
                add.target = self
                add.representedObject = [app.bundleID, app.name]
                menu.addItem(add)
            }
        }

        // ── 已设专属一览 ──────────────────────────
        if !scroll.perApp.isEmpty {
            let listItem = NSMenuItem(title: "已设专属的 App（\(scroll.perApp.count)）",
                                      action: nil, keyEquivalent: "")
            let listSub = NSMenu()
            for (bid, pct) in scroll.perApp.sorted(by: { $0.key < $1.key }) {
                let it = NSMenuItem(
                    title: "\(scroll.displayName(bid))　\(SliderMenuItemView.pct(pct))　✕",
                    action: #selector(clearOverride(_:)), keyEquivalent: "")
                it.target = self
                it.representedObject = bid
                listSub.addItem(it)
            }
            listItem.submenu = listSub
            menu.addItem(listItem)
        }

        // ── 诊断 ──────────────────────────────────
        menu.addItem(.separator())
        menu.addItem(disabled("Dock \(monitor.isDockHidden ? "隐藏" : "显示")　"
                              + "LinearMouse \(monitor.isLinearMouseRunning ? "运行" : "已退")"))
        menu.addItem(disabled("LISTEN \(live.stats.listen)　UDP \(live.stats.udp)　"
                              + "EST \(live.stats.established)"))
        if monitor.isControlled && scroll.tapAlive {
            menu.addItem(disabled("已缩放 \(scroll.scaledCount)（丢弃 \(scroll.droppedCount)）　"
                                  + "行 Δ \(scroll.lastInLine)→\(scroll.lastOutLine)"))
        }

        menu.addItem(.separator())
        let refresh = NSMenuItem(title: "刷新", action: #selector(doRefresh), keyEquivalent: "r")
        refresh.target = self
        menu.addItem(refresh)
        let quit = NSMenuItem(title: "退出", action: #selector(doQuit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
    }

    // MARK: - 构建辅助

    private func disabled(_ title: String) -> NSMenuItem {
        let it = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        it.isEnabled = false
        return it
    }

    private func check(_ title: String, on: Bool, action: Selector,
                       enabled: Bool = true) -> NSMenuItem {
        let it = NSMenuItem(title: title, action: action, keyEquivalent: "")
        it.target = self
        it.state = on ? .on : .off
        it.isEnabled = enabled
        return it
    }

    /// 12 是 UU 每格滚动的原生行数(探测得到)
    private func lineHint(_ p: Double) -> String {
        p == 100 ? "原速，12 行" : String(format: "≈%.1f 行", 12.0 * p / 100.0)
    }

    private func labelFor(_ p: Double) -> String {
        p == 100
            ? "100%（原速，12 行）"
            : String(format: "%d%%（≈%.1f 行）", Int(p), 12.0 * p / 100.0)
    }

    // MARK: - 菜单动作

    @objc private func toggleAutomation() { monitor.automationEnabled.toggle() }
    @objc private func toggleDock() { monitor.manageDock.toggle() }
    @objc private func toggleLinearMouse() { monitor.manageLinearMouse.toggle() }
    @objc private func toggleViewSonic() { monitor.manageViewSonic.toggle() }
    @objc private func toggleManageScroll() { monitor.manageScrollSlower.toggle() }
    @objc private func toggleUserDisabled() { scroll.userDisabled.toggle() }
    @objc private func promptPermission() { scroll.promptForPermission() }

    @objc private func setGlobalSpeed(_ sender: NSMenuItem) {
        guard let p = sender.representedObject as? Double else { return }
        scroll.speedPercent = p
    }

    @objc private func addOverride(_ sender: NSMenuItem) {
        guard let pair = sender.representedObject as? [String], pair.count == 2 else { return }
        // 以当前全局值为起点,之后用滑块微调
        scroll.setOverride(pair[0], scroll.speedPercent, name: pair[1])
    }

    @objc private func clearOverride(_ sender: NSMenuItem) {
        guard let bid = sender.representedObject as? String else { return }
        scroll.clearOverride(bid)
    }

    @objc private func doRefresh() { monitor.refresh() }
    @objc private func doQuit() { NSApp.terminate(nil) }
}
