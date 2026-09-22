import AppKit

/// 菜单里可拖动的百分比滑块。
///
/// 存在的原因:SwiftUI 的 `MenuBarExtra` 默认菜单样式**会把 `Slider` 静默丢掉**
/// (实测:菜单项里既不显示也不占位,不报错)。想在菜单栏里直接拖只有两条路 ——
/// 换 `.window` 样式弹面板(整个菜单观感变成面板,Toggle 变开关、⌘R/⌘Q 失效),
/// 或者回到 AppKit 用自定义 view。这里选后者,保住原来的菜单外观。
///
/// 拖动时 `isContinuous` 持续回调且菜单不关,可以边拖边滚动试手感。
final class SliderMenuItemView: NSView {
    private let slider = NSSlider()
    private let valueLabel = NSTextField(labelWithString: "")
    private let titleLabel = NSTextField(labelWithString: "")
    private let hintLabel = NSTextField(labelWithString: "")
    private let onChange: (Double) -> Void
    private let range: ClosedRange<Double>

    /// - Parameter hint: 副标题,用来显示"≈N 行"这类换算结果
    init(title: String, value: Double, range: ClosedRange<Double>,
         hint: @escaping (Double) -> String,
         onChange: @escaping (Double) -> Void) {
        self.onChange = onChange
        self.hintProvider = hint
        self.range = range
        super.init(frame: NSRect(x: 0, y: 0, width: 268, height: 58))

        titleLabel.font = .menuFont(ofSize: 13)
        titleLabel.stringValue = title
        titleLabel.lineBreakMode = .byTruncatingTail

        valueLabel.font = .monospacedDigitSystemFont(ofSize: 13, weight: .semibold)
        valueLabel.alignment = .right

        hintLabel.font = .menuFont(ofSize: 10)
        hintLabel.textColor = .secondaryLabelColor

        // 滑块位置走 0…1,再经对数映射换成百分比 —— 常用的低速区(1~20%)
        // 如果按线性只占全长 1/5,拖起来一格跳好几个百分点没法细调。
        // 对数映射后 1~10% 占前半段,10~100% 占后半段。
        slider.minValue = 0
        slider.maxValue = 1
        slider.doubleValue = Self.positionFor(value, in: range)
        slider.target = self
        slider.action = #selector(changed)
        slider.isContinuous = true
        slider.controlSize = .small

        syncLabels(value)

        for v in [titleLabel, valueLabel, slider, hintLabel] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        NSLayoutConstraint.activate([
            titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            titleLabel.topAnchor.constraint(equalTo: topAnchor, constant: 3),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: valueLabel.leadingAnchor,
                                                 constant: -6),

            valueLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            valueLabel.centerYAnchor.constraint(equalTo: titleLabel.centerYAnchor),
            valueLabel.widthAnchor.constraint(equalToConstant: 52),

            slider.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            slider.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            slider.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 2),

            hintLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            hintLabel.topAnchor.constraint(equalTo: slider.bottomAnchor, constant: 1),
        ])
    }

    required init?(coder: NSCoder) { fatalError("不从 nib 加载") }

    private let hintProvider: (Double) -> String

    private func syncLabels(_ v: Double) {
        valueLabel.stringValue = Self.pct(v)
        hintLabel.stringValue = hintProvider(v)
    }

    @objc private func changed() {
        let raw = Self.valueFor(slider.doubleValue, in: range)
        // 低速区用 0.5% 步进(1% 和 1.5% 的手感差别明显),高速区用整数。
        // 按住 Option 全程 0.5%。
        let fine = NSEvent.modifierFlags.contains(.option) || raw < 10
        let step = fine ? 0.5 : 1.0
        let v = min(max((raw / step).rounded() * step, range.lowerBound), range.upperBound)
        syncLabels(v)
        onChange(v)
    }

    // MARK: - 位置 ↔ 百分比 的对数映射

    /// 百分比 → 滑块位置(0…1)
    static func positionFor(_ value: Double, in range: ClosedRange<Double>) -> Double {
        let lo = log(range.lowerBound), hi = log(range.upperBound)
        let v = log(min(max(value, range.lowerBound), range.upperBound))
        return (v - lo) / (hi - lo)
    }

    /// 滑块位置(0…1) → 百分比
    static func valueFor(_ pos: Double, in range: ClosedRange<Double>) -> Double {
        let lo = log(range.lowerBound), hi = log(range.upperBound)
        return exp(lo + (hi - lo) * min(max(pos, 0), 1))
    }

    /// 17 → "17%",17.5 → "17.5%"。整数不显示多余的 .0
    static func pct(_ v: Double) -> String {
        v == v.rounded() ? "\(Int(v))%" : String(format: "%.1f%%", v)
    }
}
