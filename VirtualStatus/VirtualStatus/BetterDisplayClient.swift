import Foundation

/// 通过 BetterDisplay 的「通知集成」接口(DistributedNotificationCenter)发命令。
///
/// 跟 `betterdisplaycli` 用的是同一条通道,参数名就是 CLI 参数去掉前面的 `-`。
/// 需要在 BetterDisplay 设置 → 应用程序 → 集成里打开通知集成,否则请求石沉大海,
/// 这里按超时返回 nil。
///
/// 请求和回复都是 JSON 字符串,放在 notification 的 object 里(不是 userInfo),
/// 用 uuid 配对。协议见 https://betterdisplay.pro/guide/integration/third-party-apps/
@MainActor
final class BetterDisplayClient: NSObject {
    static let shared = BetterDisplayClient()

    struct Response: Decodable {
        var uuid: String?
        var result: Bool?
        var payload: String?
    }

    private struct Request: Encodable {
        var uuid: String
        var commands: [String]
        var parameters: [String: String?]
    }

    private static let requestName = Notification.Name("pro.betterdisplay.BetterDisplay.request")
    private static let responseName = Notification.Name("pro.betterdisplay.BetterDisplay.response")

    private var pending: [String: CheckedContinuation<Response?, Never>] = [:]

    private override init() {
        super.init()
        // 必须 deliverImmediately:NSApplication 在 App 非前台时会挂起分布式通知,
        // 菜单栏 App 几乎永远不在前台,用默认行为会收不到回复。
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(receive(_:)),
            name: Self.responseName, object: nil,
            suspensionBehavior: .deliverImmediately)
    }

    /// 发一条请求并等回复。BetterDisplay 没开、集成没开、参数不对都可能不回,超时返回 nil。
    func send(_ commands: [String], _ parameters: [String: String?],
              timeout: TimeInterval = 3) async -> Response? {
        let id = UUID().uuidString
        let req = Request(uuid: id, commands: commands, parameters: parameters)
        guard let data = try? JSONEncoder().encode(req),
              let json = String(data: data, encoding: .utf8) else { return nil }

        return await withCheckedContinuation { cont in
            pending[id] = cont
            DistributedNotificationCenter.default().postNotificationName(
                Self.requestName, object: json, userInfo: nil, deliverImmediately: true)
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in
                self?.pending.removeValue(forKey: id)?.resume(returning: nil)
            }
        }
    }

    @objc private func receive(_ note: Notification) {
        guard let json = note.object as? String,
              let resp = try? JSONDecoder().decode(Response.self, from: Data(json.utf8)),
              let id = resp.uuid,
              let cont = pending.removeValue(forKey: id) else { return }
        cont.resume(returning: resp)
    }
}

/// 优派 VX24G26J-4K。被 UU 控制时在 BetterDisplay 里把它断开,
/// 跟手动在 BetterDisplay 菜单里点「断开」是同一个操作(`connected=off`)。
enum ViewSonicDisplay {
    /// BetterDisplay 给这块屏分配的 tagID,本机安装内固定;重装或重置 BetterDisplay 会变。
    static let tagID = "8"

    /// 当前是否连着。nil = BetterDisplay 没回复(没开或集成没开)。
    @MainActor
    static func isConnected() async -> Bool? {
        guard let r = await BetterDisplayClient.shared.send(
            ["get"], ["tagID": tagID, "connected": nil]),
              r.result != false,
              let p = r.payload?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        else { return nil }
        if p == "on" || p == "true" || p == "1" { return true }
        if p == "off" || p == "false" || p == "0" { return false }
        return nil
    }

    /// 连上或断开,返回最后是不是到了目标状态。
    ///
    /// 回复的 result 不可信:目标已经是该状态时(比如对断开的屏再发断开)它回 false;
    /// 回 true 也只是排队,实测接回要 5~7 秒才读到 on。所以一律回读实际状态,最多等 15 秒。
    @MainActor
    @discardableResult
    static func setConnected(_ on: Bool) async -> Bool {
        // 断开期间 BetterDisplay 有时会把这块屏从列表里丢掉,按 tagID 再也找不到,
        // get/set 一律回 false(12-23 晚上遇到过)。接回前先问一下,不认了就直接 connectAllDisplays。
        if on, await isConnected() == nil { return await connectAll() }
        _ = await BetterDisplayClient.shared.send(
            ["set"], ["tagID": tagID, "connected": on ? "on" : "off"])
        if await waitFor(on) { return true }
        // 问的时候还认、按 tagID 接回却没成,也兜底一次。
        return on ? await connectAll() : false
    }

    /// 连上所有被断开的物理显示器。本机只外接了优派,所以等同于只接回它。
    @MainActor
    private static func connectAll() async -> Bool {
        _ = await BetterDisplayClient.shared.send(["perform"], ["connectAllDisplays": nil])
        return await waitFor(true)
    }

    @MainActor
    private static func waitFor(_ on: Bool) async -> Bool {
        for _ in 0..<15 {
            if await isConnected() == on { return true }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
        return false
    }

    /// 把主屏设成指定的显示器(CGDirectDisplayID)。
    @MainActor
    static func setMain(displayID: UInt32) async {
        _ = await BetterDisplayClient.shared.send(
            ["set"], ["displayID": String(displayID), "main": "on"])
    }
}
