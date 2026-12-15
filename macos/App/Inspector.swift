import AVFoundation
import SwiftUI
import VeyraCore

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
    @State private var presetDevice = ""
    private var device: AVCaptureDevice? { devices.first { $0.uniqueID == deviceID } }
    private var mode: CaptureMode? { formats.first { $0.id == formatID } }
    private func reload() {
        let availableDevices = CaptureSource.devices
        let availableSounds = CaptureSource.audioDevices
        devices = availableDevices
        sounds = availableSounds
        if !availableDevices.contains(where: { $0.uniqueID == deviceID }) {
            deviceID = availableDevices.first(where: { $0.uniqueID == session.lastCaptureDeviceID })?.uniqueID
                ?? availableDevices.first?.uniqueID ?? ""
        }
        if !availableSounds.contains(where: { $0.uniqueID == audioID }) {
            audioID = session.lastCaptureAudioID.flatMap { id in
                availableSounds.first(where: { $0.uniqueID == id })?.uniqueID
            } ?? ""
        }
        loadFormats()
    }
    private func loadFormats() {
        formats = device.map(CaptureSource.modes) ?? []
        if !formats.contains(where: { $0.id == formatID }) {
            let restoreLast = device?.uniqueID == session.lastCaptureDeviceID
            formatID = restoreLast
                ? formats.first(where: { $0.id == session.lastCaptureFormatID })?.id ?? formats.first?.id ?? ""
                : formats.first?.id ?? ""
        }
        if let device, presetDevice != device.uniqueID {
            presetDevice = device.uniqueID
            game = session.gameChoices[device.uniqueID] ??
                session.prefersGame30(for: device.localizedName, fps: mode?.fps ?? 0)
        }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 21) {
            HStack {
                Label("视频采集卡", systemImage: "cable.connector").font(.title2.bold())
                Spacer()
                Button("刷新设备", systemImage: "arrow.clockwise", action: reload)
            }
            Picker("全屏输出", selection: $session.fullscreenMode) {
                Text("2K · 2560 × 1440").tag(CaptureFullscreenMode.qhd)
                Text("4K · 3840 × 2160").tag(CaptureFullscreenMode.uhd)
                Text("按显示器 · 优先插帧画质").tag(CaptureFullscreenMode.native)
            }
            .pickerStyle(.menu)
            .accessibilityIdentifier("capture-fullscreen-resolution")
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
                    if (59...61).contains(mode.fps) { session.setGameChoice(game, for: device.uniqueID) }
                    session.mode = game && (59...61).contains(mode.fps) ? .game : .double
                    session.effects.bypass = false
                    session.effects.compare = false
                    session.capture(device, mode: mode, audio: sounds.first { $0.uniqueID == audioID })
                }.keyboardShortcut(.defaultAction).disabled(mode == nil || device == nil)
            }
        }
        .padding(26).frame(width: 470).onAppear { reload() }
        .preferredColorScheme(.dark)
    }
}
