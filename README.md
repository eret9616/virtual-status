# VirtualStatus

macOS 菜单栏小工具：检测这台 Mac **是否正被网易 UU 远程控制**，并据此自动切换两个设置。

- **被控中**：退出 LinearMouse、放出 Dock
- **空闲**：启动 LinearMouse、隐藏 Dock

被控时关 LinearMouse 是因为 UU 用 `CGEventPost(kCGHIDEventTap)` 从 HID 层注入鼠标事件，LinearMouse 会在下游把这些事件再加工一遍，手感全乱；放出 Dock 是因为手机端点 Dock 比记快捷键方便。

## 怎么判断"正被控制"

判据是 **UURemoteServer 进程有没有 LISTEN socket**。

UU 装好后有四个进程常驻（`UURemoteDaemon` / `UURemoteService` / `UURemote` / `UURemoteServer`），**没人控的时候也都在跑**，所以"进程存不存在"没用。真正的差异在 `Contents/Helpers/UURemoteServer` 的 socket 上 —— 它会为 P2P 直连开一批 LISTEN socket，只在会话存在期间存在。

2026-09-17 实测（每秒采样，手机端连上再断开）：

| | 空闲 | 被控中 |
|---|---|---|
| **LISTEN socket** | **0** | **6** |
| UDP socket | 0 | 6 |
| ESTABLISHED | 1（信令保活）| 5 |
| CPU | 0% | 10~15% |
| 线程数 | 24 | 28 |
| 显示器数 | 不变 | 不变 |
| CGEventTap | 0 | 0 |

被控期间 69 次采样全是 `LISTEN=6`，断开后全是 `LISTEN=0`，切换发生在同一秒内，没有过渡态。

另外三个看着能用但实际不行的指标：

- **CPU**：空闲时有瞬时毛刺能冲到 15%，跟被控时的区间重叠，单独用会误判。
- **线程数**：断开后要几十秒才慢慢从 28 降回 24，期间会误报"还在被控"。
- **虚拟显示器 / CGEventTap**：全程没变化 —— UU 不建虚拟屏，也不挂 event tap（它是 `CGEventPost` 直接注入，不是 tap），这两条路都探不到。

读 socket 用 libproc（`proc_pidinfo` + `proc_pidfdinfo`），等价于 `lsof -a -p <pid> -i` 但不 fork 子进程 —— 轮询间隔 1.5s，每次起个 lsof 太浪费。UURemoteServer 跟本 App 同用户，读它的 fd 不需要额外授权。

## 资源占用

稳态 **0.01% CPU**、约 47MB 内存。轮询本身可以忽略：找 pid 要遍历全系统进程（0.64ms），所以缓存住，之后每次只读已知 pid 的 fd（0.03ms）—— 每 1.5s 一次相当于 0.002%。

踩过的坑：第一版是 1.2% CPU，**跟轮询无关，是 SwiftUI**。`MenuBarExtra` 即使菜单关着，只要 `ObservableObject` 发出 `objectWillChange` 就会重算菜单内容。第一版把每周期都在变的 socket 计数也设成了 `@Published`，等于每 1.5s 强制重画一遍菜单栏，白烧掉 120 倍于检测本身的 CPU。

对照实验（两个最小 SwiftUI App，只差 publish 策略）：

| 写法 | CPU |
|---|---|
| 每 1.5s 改 `@Published` | 0.2% |
| 只在 bool 真翻转时改 | 0% |

所以现在只有 `isControlled` 和三个开关是 `@Published`；socket 计数这类诊断数字改成菜单打开时当场读一次（`liveSnapshot()`）。代价是菜单开着的时候数字不会自己跳，要重开菜单才刷新 —— 换 120 倍 CPU 值得。

## 权限

不需要辅助功能、屏幕录制之类的授权。只读进程信息 + 调 `defaults` / `killall Dock` / 启停 LinearMouse。

## 使用

```bash
git clone https://github.com/eret9616/virtual-status.git
open virtual-status/VirtualStatus/VirtualStatus.xcodeproj
```

Xcode ⌘R 运行，App 驻留菜单栏。要常驻就 Archive 后丢 `/Applications`，加到登录项。

菜单里三个开关：总开关「自动切换」，以及「管 Dock」「管 LinearMouse」可分别关掉。下方显示当前 Dock / LinearMouse 状态和实时的 socket 计数（`LISTEN / UDP / EST`），排查时能直接看到判据。

需要 macOS 13+。

## License

MIT
