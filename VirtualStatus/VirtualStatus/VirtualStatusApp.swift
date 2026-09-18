import SwiftUI

@main
struct VirtualStatusApp: App {
    @StateObject private var monitor = UUControlMonitor()

    var body: some Scene {
        MenuBarExtra {
            MenuContentView(monitor: monitor)
        } label: {
            Image(systemName: monitor.isControlled
                  ? "iphone.gen3.radiowaves.left.and.right"
                  : "display")
        }
    }
}

struct MenuContentView: View {
    @ObservedObject var monitor: UUControlMonitor

    var body: some View {
        // 菜单打开时当场读一次实时值（0.03ms）。诊断数字不走 @Published，
        // 否则菜单栏会为了刷新它们每 1.5s 重画一遍。
        let live = monitor.liveSnapshot()

        if monitor.isControlled {
            Text("被网易 UU 控制中")
        } else if live.uuRunning {
            Text("空闲（UU 待机）")
        } else {
            Text("空闲（UU 未运行）")
        }

        Divider()

        Toggle("自动切换", isOn: $monitor.automationEnabled)
        Toggle("管 Dock", isOn: $monitor.manageDock)
            .disabled(!monitor.automationEnabled)
        Toggle("管 LinearMouse", isOn: $monitor.manageLinearMouse)
            .disabled(!monitor.automationEnabled)

        Divider()

        Text("Dock \(monitor.isDockHidden ? "隐藏" : "显示")　"
             + "LinearMouse \(monitor.isLinearMouseRunning ? "运行" : "已退")")
        Text("LISTEN \(live.stats.listen)　UDP \(live.stats.udp)　EST \(live.stats.established)")

        Divider()

        Button("刷新") { monitor.refresh() }
            .keyboardShortcut("r")
        Button("退出") { NSApplication.shared.terminate(nil) }
            .keyboardShortcut("q")
    }
}
