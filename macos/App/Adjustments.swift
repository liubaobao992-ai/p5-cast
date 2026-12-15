import SwiftUI
import VeyraCore

/// Keep AppKit keyboard, focus, drag tracking and VoiceOver behavior. Only
/// replace the bar to show the neutral point and the two color directions.
private final class GradeSliderCell: NSSliderCell {
    var neutral: Double = 0
    var colors: [NSColor] = []
    override func drawBar(inside rect: NSRect, flipped: Bool) {
        let bar = NSRect(x: rect.minX, y: rect.midY - 2, width: rect.width, height: 4)
        let path = NSBezierPath(roundedRect: bar, xRadius: 2, yRadius: 2)
        func x(_ value: Double) -> CGFloat {
            bar.minX + bar.width * (value - minValue) / (maxValue - minValue)
        }
        let zero = x(neutral)
        if !colors.isEmpty, let gradient = NSGradient(colors: colors) {
            gradient.draw(in: path, angle: 0)
        } else {
            NSColor(white: 0.29, alpha: 1).setFill()
            path.fill()
            let current = x(doubleValue)
            NSColor(Color.ember).setFill()
            NSBezierPath(roundedRect: NSRect(x: min(current, zero), y: bar.minY,
                width: abs(current - zero), height: 4), xRadius: 2, yRadius: 2).fill()
        }
        if neutral != minValue && neutral != maxValue {
            NSColor(white: 0.85, alpha: 0.9).setFill()
            NSRect(x: zero - 0.5, y: bar.midY - 4, width: 1, height: 8).fill()
        }
    }
}

private final class TrackedSlider: NSSlider {
    private(set) var dragging = false
    override func mouseDown(with event: NSEvent) {
        dragging = true
        defer { dragging = false }
        super.mouseDown(with: event)
    }
}

private struct GradeSlider: NSViewRepresentable {
    let name: String
    @Binding var value: Float
    let range: ClosedRange<Float>
    let normal: Float
    let colors: [NSColor]
    @Environment(\.isEnabled) private var enabled

    final class Coordinator: NSObject {
        var value: Binding<Float>
        init(_ value: Binding<Float>) { self.value = value }
        @objc func changed(_ slider: NSSlider) {
            value.wrappedValue = (slider.floatValue * 100).rounded() / 100
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator($value) }
    func makeNSView(context: Context) -> TrackedSlider {
        let slider = TrackedSlider()
        slider.cell = GradeSliderCell()
        slider.isContinuous = true
        slider.target = context.coordinator
        slider.action = #selector(Coordinator.changed(_:))
        slider.controlSize = .small
        slider.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return slider
    }
    func updateNSView(_ slider: TrackedSlider, context: Context) {
        context.coordinator.value = $value
        // AppKit owns the thumb during tracking. Do not echo rounded values
        // back to it on each drag or on unrelated video statistics updates.
        guard !slider.dragging else { return }
        slider.setAccessibilityLabel(name)
        slider.isEnabled = enabled
        if slider.minValue != Double(range.lowerBound) { slider.minValue = Double(range.lowerBound) }
        if slider.maxValue != Double(range.upperBound) { slider.maxValue = Double(range.upperBound) }
        slider.altIncrementValue = 0.01
        if let cell = slider.cell as? GradeSliderCell {
            cell.neutral = Double(normal == range.upperBound ? range.lowerBound : normal)
            cell.colors = colors
        }
        if slider.floatValue != value { slider.floatValue = value }
    }
}

struct Adjustment: View {
    let name: String
    @Binding var value: Float
    var range: ClosedRange<Float> = -1...1
    var normal: Float = 0
    var colors: [NSColor] = []
    var percent = false

    var body: some View {
        HStack(spacing: 10) {
            Text(name).frame(width: 68, alignment: .leading)
            GradeSlider(name: name, value: $value, range: range, normal: normal, colors: colors)
                .frame(maxWidth: .infinity, minHeight: 24)
            let number = percent ? String(format: "%.0f%%", value * 100) : String(format: "%.2f", value)
            Button { value = normal } label: {
                Text(number).monospacedDigit().font(.callout)
                    .foregroundStyle(value == normal ? Color.ink : .ember)
                    .frame(width: 44, height: 26, alignment: .trailing).contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityLabel("还原" + name).accessibilityValue(number).help("点按还原" + name)
        }
    }
}

struct Inspector: View {
    @ObservedObject var session: Session
    @Binding var fx: Effects

    private func heading(_ text: String, _ symbol: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: symbol).foregroundStyle(Color.ink).frame(width: 16).accessibilityHidden(true)
            Text(text).font(.system(size: 14, weight: .semibold))
        }.accessibilityAddTraits(.isHeader)
    }

    private func toggle(_ label: String, value: Binding<Bool>) -> some View {
        HStack {
            Text(label)
            Spacer()
            Toggle(label, isOn: value).labelsHidden().accessibilityLabel(label).controlSize(.small)
        }
    }

    private var quality: some View {
        VStack(alignment: .leading, spacing: 14) {
            heading("帧生成", "square.stack.3d.forward.dottedline")
            Picker("帧生成", selection: $session.mode) {
                ForEach(FrameMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented).labelsHidden().disabled(fx.compare || fx.bypass)
            Text(session.kind == .idle ? "等待输入" : session.stageText).font(.callout).monospacedDigit()
                .foregroundStyle(session.report.warning.isEmpty ? Color.ink : Color.ember)
                .fixedSize(horizontal: false, vertical: true)
            if session.kind == .card && session.mode != .original {
                toggle("极速外推 · 按输入分辨率", value: $session.lowLatencyExtrapolation)
                    .help("显示原帧的同时，用已收到的画面预测下一帧")
                if session.options.interpolate, let generation = session.report.generation {
                    let hint = "输入 \(session.report.width)×\(session.report.height) · \(generation.label)"
                    Text(hint).font(.callout).foregroundStyle(Color.ink).fixedSize(horizontal: false, vertical: true)
                }
            }
            Divider().padding(.vertical, 4)
            heading("细节增强", "wand.and.stars")
            toggle("MetalFX 放大", value: $fx.spatial).help("输出尺寸大于输入时使用 MetalFX 空间放大")
            toggle("FXAA 抗锯齿", value: $fx.fxaa)
            Adjustment(name: "锐化", value: $fx.sharpen, range: 0...1)
            Adjustment(name: "降噪", value: $fx.denoise, range: 0...1)
            Divider().padding(.vertical, 4)
            heading("采集卡全屏输出", "display")
            Picker("采集卡全屏输出", selection: $session.fullscreenMode) {
                Text("2K").tag(CaptureFullscreenMode.qhd)
                Text("4K").tag(CaptureFullscreenMode.uhd)
                Text("按显示器").tag(CaptureFullscreenMode.native)
            }.pickerStyle(.segmented).labelsHidden()
        }.toggleStyle(.switch)
    }

    private var color: some View {
        VStack(alignment: .leading, spacing: 10) {
            heading("光线", "sun.max").padding(.bottom, 4)
            Adjustment(name: "曝光", value: $fx.exposure, range: -2...2)
            Adjustment(name: "对比度", value: $fx.contrast, range: 0.5...2, normal: 1)
            Adjustment(name: "高光", value: $fx.highlights)
            Adjustment(name: "中间调", value: $fx.midtones)
            Adjustment(name: "阴影", value: $fx.shadows)
            Divider().padding(.vertical, 8)
            heading("白平衡", "thermometer.medium").padding(.bottom, 4)
            Adjustment(name: "色温", value: $fx.temperature, colors: [.systemBlue, .lightGray, .systemYellow])
            Adjustment(name: "色调", value: $fx.tint, colors: [.systemGreen, .lightGray, .systemPink])
            Divider().padding(.vertical, 8)
            heading("色彩", "paintpalette").padding(.bottom, 4)
            Adjustment(name: "饱和度", value: $fx.saturation, range: 0...2, normal: 1)
            Adjustment(name: "自然饱和度", value: $fx.vibrance)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("画面调整").font(.system(size: 16, weight: .semibold))
                Spacer()
                Menu {
                    Button("还原调色") { session.resetColor() }
                    Button("清除 LUT") { session.selectLook(nil) }
                    Divider()
                    Button("还原全部并切回原帧") { session.resetAll() }
                } label: { Label("还原", systemImage: "arrow.counterclockwise") }
                    .menuStyle(.borderlessButton).fixedSize().foregroundStyle(Color.ink).font(.callout)
            }.padding(.horizontal, 20).frame(height: 50)
            Picker("调整类别", selection: $session.inspectorPage) {
                ForEach(InspectorPage.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented).labelsHidden().controlSize(.large).padding(.horizontal, 16).padding(.bottom, 14)
            Divider()
            if fx.bypass {
                HStack {
                    Text("正在查看原图").foregroundStyle(Color.ink)
                    Spacer()
                    Button("恢复调整") { fx.bypass = false }
                }.padding(.horizontal, 18).padding(.top, 12)
            }
            ScrollView {
                Group {
                    switch session.inspectorPage {
                    case .quality: quality
                    case .color: color
                    case .looks: LookPanel(session: session, fx: $fx)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20).padding(.vertical, 18)
                    .disabled(fx.bypass).opacity(fx.bypass ? 0.58 : 1)
            }.id(session.inspectorPage)
            Divider()
            HStack {
                Image(systemName: "display")
                Text(session.spatialNote.isEmpty ? "等待画面" : session.spatialNote).lineLimit(1)
                Spacer()
                Text("\(Int(session.displayHz.rounded())) Hz")
            }.font(.callout).foregroundStyle(Color.ink).monospacedDigit().padding(.horizontal, 18).frame(height: 40)
        }.frame(width: 320).background(Color.panel)
    }
}
