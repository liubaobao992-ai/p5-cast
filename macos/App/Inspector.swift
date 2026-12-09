import AVFoundation
import SwiftUI

extension Color {
    static let ember = Color(red: 1, green: 0.54, blue: 0.24)
    static let panel = Color(red: 0.085, green: 0.086, blue: 0.102)
    static let chrome = Color(red: 0.064, green: 0.066, blue: 0.078)
    static let ink = Color(white: 0.72)
}

struct CaptureSheet: View {
    @ObservedObject var session: Session
    @State private var devices: [AVCaptureDevice] = []
    @State private var sounds: [AVCaptureDevice] = []
    @State private var formats: [CaptureMode] = []
    @State private var deviceID = ""
    @State private var audioID = ""
    @State private var formatID = ""
    @State private var game = false
    private var device: AVCaptureDevice? { devices.first { $0.uniqueID == deviceID } }
    private var mode: CaptureMode? { formats.first { $0.id == formatID } }
    private func reload() {
        devices = CaptureSource.devices
        sounds = CaptureSource.audioDevices
        if device == nil { deviceID = devices.first?.uniqueID ?? "" }
        if !sounds.contains(where: { $0.uniqueID == audioID }) { audioID = "" }
        loadFormats()
    }
    private func loadFormats() {
        formats = device.map(CaptureSource.modes) ?? []
        formatID = formats.first?.id ?? ""
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 21) {
            HStack {
                Label("视频采集卡", systemImage: "cable.connector").font(.title2.bold())
                Spacer()
                Button("刷新设备", systemImage: "arrow.clockwise", action: reload)
            }
            if devices.isEmpty {
                Text("未发现外接视频设备。请连接采集卡的 USB 线，再刷新设备。")
                    .foregroundStyle(Color.ink).fixedSize(horizontal: false, vertical: true)
            } else {
                Grid(alignment: .leading, horizontalSpacing: 22, verticalSpacing: 15) {
                    GridRow {
                        Text("视频设备")
                        Picker("视频设备", selection: $deviceID) {
                            ForEach(devices, id: \.uniqueID) { Text($0.localizedName).tag($0.uniqueID) }
                        }.labelsHidden().onChange(of: deviceID) { _,_ in loadFormats() }
                    }
                    GridRow {
                        Text("采集格式")
                        Picker("采集格式", selection: $formatID) {
                            if formats.isEmpty { Text("没有可用格式").tag("") }
                            ForEach(formats) { Text($0.id).tag($0.id) }
                        }.labelsHidden()
                    }
                    GridRow {
                        Text("声音监听")
                        Picker("声音监听", selection: $audioID) {
                            Text("关闭").tag("")
                            ForEach(sounds, id: \.uniqueID) { Text($0.localizedName).tag($0.uniqueID) }
                        }.labelsHidden()
                    }
                }.controlSize(.large)
                if let mode, (59...61).contains(mode.fps) {
                    Toggle("输入是 60 Hz，但游戏以 30 帧运行", isOn: $game)
                    Text(game ? "每两帧取一张原图，再生成中间帧。原生 60 帧游戏请关闭此项。" : "保留 60 帧输入。若游戏锁定 30 帧，可勾选上方选项。")
                        .font(.callout).foregroundStyle(Color.ink).fixedSize(horizontal: false, vertical: true)
                }
            }
            Divider()
            HStack {
                Text("只在开始采集时请求权限").font(.callout).foregroundStyle(Color.ink)
                Spacer()
                Button("取消") { session.showDevices = false }.keyboardShortcut(.cancelAction)
                Button("开始采集") {
                    guard let device, let mode else { return }
                    session.showDevices = false
                    session.mode = game && (59...61).contains(mode.fps) ? .game : .double
                    session.effects.bypass = false
                    session.effects.compare = false
                    session.capture(device, mode: mode, audio: sounds.first { $0.uniqueID == audioID })
                }.keyboardShortcut(.defaultAction).disabled(mode == nil || device == nil)
            }
        }
        .padding(26).frame(width: 470).onAppear { game = session.mode == .game; reload() }
        .preferredColorScheme(.dark)
    }
}

private struct Adjustment: View {
    let name: String
    @Binding var value: Float
    let range: ClosedRange<Float>
    let normal: Float
    var body: some View {
        HStack(spacing: 10) {
            Text(name).frame(width: 42,alignment: .leading)
            Slider(value: $value, in: range) { Text(name) }.labelsHidden()
                .accessibilityLabel(name)
            Button { value = normal } label: {
                Text(String(format: "%.2f", value)).monospacedDigit()
                    .font(.system(size: 12)).foregroundStyle(value == normal ? Color.ink : .white)
                    .frame(width: 39, alignment: .trailing)
            }.buttonStyle(.plain).accessibilityLabel("还原" + name).help("点按还原" + name)
        }.frame(minHeight: 27)
    }
}

struct Inspector: View {
    @ObservedObject var session: Session
    @Binding var fx: Effects
    private func heading(_ name: String, _ icon: String) -> some View {
        Label(name, systemImage: icon).font(.system(size: 14,weight: .semibold))
    }
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("画面调整").font(.system(size: 17, weight: .semibold))
                Spacer()
                Button("还原", systemImage: "arrow.counterclockwise") {
                    fx = Effects()
                    session.mode = .original
                }.buttonStyle(.plain).foregroundStyle(Color.ink).font(.callout)
            }.padding(.horizontal,20).frame(height: 59)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 17) {
                    VStack(alignment: .leading, spacing: 12) {
                        heading("帧生成", "square.stack.3d.forward.dottedline")
                        Picker("帧生成", selection: $session.mode) {
                            ForEach(FrameMode.allCases,id: \.self) { Text($0.rawValue).tag($0) }
                        }.pickerStyle(.segmented).labelsHidden().disabled(fx.compare || fx.bypass)
                        Text(session.stageText).font(.callout).monospacedDigit()
                            .foregroundStyle(session.report.warning.isEmpty ? Color.ink : Color.ember)
                            .fixedSize(horizontal: false, vertical: true)
                        if session.options.interpolate && (session.report.width > 1920 || session.report.height > 1080) {
                            Text("原帧保留采集分辨率，插帧推理最高 1080p。").font(.caption).foregroundStyle(Color.ink).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Divider()
                    VStack(alignment: .leading, spacing: 12) {
                        heading("细节增强", "wand.and.stars")
                        Toggle("MetalFX 放大", isOn: $fx.spatial)
                            .help("画面大于输入分辨率时使用 MetalFX 空间放大")
                        Toggle("FXAA 抗锯齿", isOn: $fx.fxaa)
                        Adjustment(name: "锐化",value: $fx.sharpen,range: 0...1,normal: 0)
                        Adjustment(name: "降噪",value: $fx.denoise,range: 0...1,normal: 0)
                    }.toggleStyle(.switch).controlSize(.small)
                    Divider()
                    VStack(alignment: .leading, spacing: 10) {
                        heading("色彩", "circle.lefthalf.filled")
                        Adjustment(name: "曝光",value: $fx.exposure,range: -2...2,normal: 0)
                        Adjustment(name: "对比度",value: $fx.contrast,range: 0.5...2,normal: 1)
                        Adjustment(name: "饱和度",value: $fx.saturation,range: 0...2,normal: 1)
                    }
                }.padding(.horizontal,20).padding(.vertical,18)
                .disabled(fx.bypass).opacity(fx.bypass ? 0.58 : 1)
            }
            Divider()
            HStack {
                Image(systemName: "display")
                Text(session.spatialNote.isEmpty ? "等待画面" : session.spatialNote).lineLimit(1)
                Spacer()
                Text("\(Int(session.displayHz.rounded())) Hz")
            }.font(.callout).foregroundStyle(Color.ink).monospacedDigit().padding(.horizontal,18).frame(height: 42)
        }.frame(width: 292).background(Color.panel)
    }
}
