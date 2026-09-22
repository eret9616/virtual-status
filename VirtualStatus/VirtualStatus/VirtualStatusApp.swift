import SwiftUI

/// 纯菜单栏 App。没有窗口,靠 AppDelegate 持有菜单栏图标。
///
/// 原来用 SwiftUI 的 `MenuBarExtra`,换成 AppKit 的唯一原因是默认菜单样式
/// 塞不进滑块 —— 详见 [SliderMenuItemView] 的注释。
@main
struct VirtualStatusApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate

    var body: some Scene {
        // 纯菜单栏 App,不需要任何 Scene。Settings 是个空壳,
        // 仅用来满足 App 协议对 body 的要求。
        Settings { EmptyView() }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var monitor: UUControlMonitor!
    private var menuController: MenuController!

    func applicationDidFinishLaunching(_ notification: Notification) {
        monitor = UUControlMonitor()
        menuController = MenuController(monitor: monitor)
    }
}
