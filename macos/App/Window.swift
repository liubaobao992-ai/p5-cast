import AppKit
import SwiftUI

private struct ToolbarButton: View {
    let title: String, symbol: String
    var selected = false
    var iconOnly = false
    let action: () -> Void
    @State private var hovered = false
    var body: some View {
        Button(action: action) {
            HStack(spacing: 7) {
                Image(systemName: symbol).font(.system(size: 14, weight: .medium))
                if !iconOnly { Text(title).font(.system(size: 13, weight: .medium)) }
            }.padding(.horizontal, iconOnly ? 8 : 11).frame(height: 31)
                .contentShape(Rectangle())
                .background(RoundedRectangle(cornerRadius: 7).fill(Color.white.opacity(hovered ? 0.14 : (selected ? 0.085 : 0))))
                .foregroundStyle(selected ? Color.ember : Color(white: 0.91))
        }
        .buttonStyle(.plain).onHover { hovered = $0 }.help(title).accessibilityLabel(title)
    }
}

private struct Header: View {
    @ObservedObject var session: Session
    private static let logo = Bundle.main.url(forResource: "VeyraMark", withExtension: "png").flatMap { NSImage(contentsOf: $0) }
    var body: some View {
        HStack(spacing: 5) {
            if let logo = Self.logo {
                Image(nsImage: logo).resizable().scaledToFit().frame(width: 30).accessibilityHidden(true)
            }
            Text("Veyra").font(.system(size: 20, weight: .bold, design: .rounded)).tracking(-0.35)
            Divider().frame(height: 19).padding(.horizontal,10)
            ToolbarButton(title: "打开视频", symbol: "folder", selected: session.kind == .file) { session.chooseFile() }
            ToolbarButton(title: "采集卡", symbol: "cable.connector", selected: session.kind == .card) { session.showDevices = true }
            ToolbarButton(title: "演示", symbol: "mountain.2", selected: session.kind == .demo) { session.startDemo(play: true) }
            Spacer(minLength: 12)
            ToolbarButton(title: "原图", symbol: "photo", selected: session.effects.bypass) {
                session.effects.bypass.toggle()
                if session.effects.bypass { session.effects.compare = false }
            }
            ToolbarButton(title: "对照", symbol: "rectangle.split.2x1", selected: session.effects.compare) {
                session.effects.bypass = false
                session.effects.compare.toggle()
            }
            Divider().frame(height: 19).padding(.horizontal,8)
            ToolbarButton(title: session.inspector ? "收起画面调整" : "显示画面调整", symbol: "sidebar.right",
                          selected: session.inspector, iconOnly: true) { session.inspector.toggle() }
        }.padding(.leading,86).padding(.trailing,14).frame(height: 54).background(Color.panel)
    }
}

private struct Footer: View {
    @ObservedObject var session: Session
    @State private var timeline: Double?
    private func time(_ seconds: Double) -> String {
        let n = Int(max(0,seconds))
        return n >= 3600 ? String(format: "%d:%02d:%02d", n/3600, n/60%60, n%60) : String(format: "%02d:%02d", n/60, n%60)
    }
    var body: some View {
        HStack(spacing: 11) {
            if session.canPlay {
                ToolbarButton(title: session.playing ? "暂停" : "播放", symbol: session.playing ? "pause.fill" : "play.fill", iconOnly: true) {
                    session.togglePlay()
                }
            }
            if session.kind == .file {
                Text(time(timeline ?? session.position)).monospacedDigit().font(.callout)
                Slider(value: Binding(get: { timeline ?? min(session.duration,session.position) },
                                      set: { timeline = $0 }), in: 0...max(session.duration,0.01),
                       onEditingChanged: { editing in
                    if !editing, let value = timeline { session.seek(value); timeline = nil }
                }).disabled(session.duration == 0).accessibilityLabel("播放位置")
                Text(time(session.duration)).foregroundStyle(Color.ink).monospacedDigit().font(.callout)
                ToolbarButton(title: session.muted ? "打开声音" : "静音", symbol: session.muted ? "speaker.slash" : "speaker.wave.2", iconOnly: true) { session.toggleMute() }
            } else {
                if session.kind == .card {
                    ToolbarButton(title: "停止采集", symbol: "stop.fill", iconOnly: true) { session.stop() }
                }
                Text(session.title).lineLimit(1).fontWeight(.medium)
                if session.kind == .demo { Text("插帧演示").foregroundStyle(Color.ink).font(.callout) }
                Spacer(minLength: 10)
            }
            if session.report.width > 0 {
                Text(verbatim: "\(session.report.width)×\(session.report.height)").font(.callout).monospacedDigit().foregroundStyle(Color.ink)
                    .fixedSize()
            }
            ToolbarButton(title: "全屏预览",symbol:"arrow.up.left.and.arrow.down.right",iconOnly:true) { session.window?.toggleFullScreen(nil) }
        }
        .padding(.horizontal,14).frame(height: 52).background(Color.panel)
        .onChange(of: session.title) { _,_ in timeline = nil }
    }
}

private struct Statistics: View {
    let report: Report
    let compact: Bool
    func metric(_ title: String, _ value: Double, unit: String = "") -> some View {
        HStack(spacing: 5) {
            Text(title).foregroundStyle(Color.ink)
            Text(value > 0 ? String(format: "%.1f", value) + unit : "—").monospacedDigit().fontWeight(.medium)
        }.fixedSize()
    }
    var body: some View {
        HStack(spacing: compact ? 14 : 20) {
            metric("输入",report.input)
            metric("生成",report.generated)
            metric("提交",report.submitted)
            metric("呈现",report.presented,unit: " FPS")
            if !compact { Spacer(minLength: 0) }
            metric("GPU",report.gpuMS,unit: " ms")
        }.font(.system(size: 12))
        .padding(.horizontal,compact ? 13 : 20).frame(height: compact ? 32 : 42)
        .background(compact ? Color.black.opacity(0.76) : Color.chrome)
    }
}

struct PlayerWindow: View {
    @ObservedObject var session: Session
    @State private var dropping = false
    var body: some View {
        VStack(spacing: 0) {
            if !session.fullscreen { Header(session: session); Divider() }
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    ZStack {
                        Color.black
                        Preview(session: session)
                        if session.kind == .idle {
                            Color.chrome
                            VStack(spacing: 17) {
                                Image(systemName: session.error == nil ? "play.rectangle" : "exclamationmark.triangle")
                                    .font(.system(size: 38,weight: .light)).foregroundStyle(Color.ember)
                                Text(session.error ?? "打开视频或连接采集卡")
                                    .multilineTextAlignment(.center).font(.title3).frame(maxWidth: 420)
                                HStack(spacing: 12) {
                                    Button("打开视频") { session.chooseFile() }
                                    Button("选择采集卡") { session.showDevices = true }
                                    Button("播放演示") { session.startDemo(play: true) }
                                }.controlSize(.large)
                            }
                        } else if session.loading {
                            ProgressView().controlSize(.large).padding(16).background(.black.opacity(0.55),in: Circle())
                        } else if session.canPlay && !session.playing {
                            Button { session.togglePlay() } label: {
                                Image(systemName:"play.fill").font(.system(size: 24,weight: .medium)).padding(.leading,3)
                                    .frame(width: 64,height: 64).background(.black.opacity(0.62),in: Circle())
                                    .overlay(Circle().stroke(.white.opacity(0.4)))
                            }.buttonStyle(.plain).accessibilityLabel("播放")
                        }
                    }
                    .frame(maxWidth:.infinity,maxHeight:.infinity).clipped()
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) { session.window?.toggleFullScreen(nil) }
                    .overlay(alignment: .topLeading) {
                        if session.fullscreen && session.showStats {
                            Statistics(report: session.report, compact: true).clipShape(RoundedRectangle(cornerRadius: 8)).padding(15)
                        }
                    }
                    .overlay(alignment: .bottom) {
                        if session.effects.compare && session.kind != .idle {
                            HStack { Text("原图"); Spacer(); Text("增强") }.font(.callout.bold())
                                .shadow(color: .black,radius: 2,y: 1).padding(15).allowsHitTesting(false)
                        }
                    }
                    if !session.fullscreen {
                        Footer(session: session)
                        Divider()
                        Statistics(report: session.report, compact: false)
                    }
                }
                if session.inspector && !session.fullscreen {
                    Divider()
                    Inspector(session: session, fx: $session.effects)
                }
            }
        }
        .background(Color.chrome)
        .preferredColorScheme(.dark).tint(.ember)
        .ignoresSafeArea()
        .overlay { if dropping { RoundedRectangle(cornerRadius: 12).stroke(Color.ember,lineWidth: 3).allowsHitTesting(false) } }
        .dropDestination(for: URL.self) { files, _ in
            guard let url = files.first, url.isFileURL else { return false }
            session.open(url)
            return true
        } isTargeted: { dropping = $0 }
        .sheet(isPresented: $session.showDevices) { CaptureSheet(session: session) }
    }
}
