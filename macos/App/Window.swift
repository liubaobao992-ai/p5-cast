import AppKit
import SwiftUI
import VeyraCore

private struct ToolbarButton: View {
    let title: String, symbol: String
    var selected = false
    var iconOnly = false
    var helpText: String?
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
        .buttonStyle(.plain).onHover { hovered = $0 }.help(helpText ?? title).accessibilityLabel(title)
    }
}

private struct Header: View {
    @ObservedObject var session: Session
    private static let logo = Bundle.main.url(forResource: "P5CastMark", withExtension: "png").flatMap { NSImage(contentsOf: $0) }
    var body: some View {
        HStack(spacing: 6) {
            if let logo = Self.logo {
                Image(nsImage: logo).resizable().scaledToFit().frame(width: 26, height: 26)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .accessibilityHidden(true)
            }
            Text("P5 Cast").font(.system(size: 19, weight: .bold, design: .rounded)).tracking(-0.35)
            Divider().frame(height: 19).padding(.horizontal,10)
            ToolbarButton(title: "打开视频", symbol: "folder", selected: session.kind == .file) { session.chooseFile() }
            ToolbarButton(title: "采集卡", symbol: "cable.connector", selected: session.kind == .card) { session.showDevices = true }
            ToolbarButton(title: "演示", symbol: "mountain.2", selected: session.kind == .demo) { session.startDemo(play: true) }
            Spacer(minLength: 12)
            ToolbarButton(title: "原图", symbol: "photo", selected: session.effects.bypass,
                          helpText: "查看未调色、未增强的原帧") {
                session.effects.bypass.toggle()
                if session.effects.bypass { session.effects.compare = false }
            }
            ToolbarButton(title: "对照", symbol: "rectangle.split.2x1", selected: session.effects.compare,
                          helpText: "左侧原图，右侧调整后 (⌥⌘C)") {
                session.effects.bypass = false
                session.effects.compare.toggle()
            }
            ToolbarButton(title: "统计", symbol: "gauge.with.dots.needle.67percent", selected: session.showStats,
                          helpText: "显示或隐藏详细统计 (⌥⌘S)") { session.showStats.toggle() }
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
                    ToolbarButton(title: "警频中文字幕", symbol: "captions.bubble",
                                  selected: session.policeSubtitles, iconOnly: true,
                                  helpText: "警频中文字幕 (⌥⌘P)") { session.toggleRadio() }
                        .accessibilityValue(session.policeSubtitles ? "已开启" : "已关闭")
                    if session.cardHasAudio {
                        ToolbarButton(title: session.muted ? "打开声音" : "静音",
                                      symbol: session.muted ? "speaker.slash" : "speaker.wave.2",
                                      iconOnly: true) { session.toggleMute() }
                    }
                }
                Text(session.title).lineLimit(1).fontWeight(.medium)
                if session.kind == .demo { Text("插帧演示").foregroundStyle(Color.ink).font(.callout) }
                Spacer(minLength: 10)
            }
            if let look = session.effects.lut, session.effects.lutEnabled, !session.effects.bypass {
                Button { session.showLooks() } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "cube")
                        Text(look.name).lineLimit(1).truncationMode(.middle)
                        Text("\(Int((session.effects.lutStrength * 100).rounded()))%").monospacedDigit()
                            .frame(width: 38, alignment: .trailing)
                    }.font(.callout).foregroundStyle(session.effects.lutStrength > 0 ? Color.ember : .ink)
                        .frame(width: 178, alignment: .trailing)
                }.buttonStyle(.plain).help("当前 LUT · " + look.name)
            }
            if session.report.width > 0 && !session.showStats {
                Text(verbatim: "\(session.report.width)×\(session.report.height)").font(.callout).monospacedDigit().foregroundStyle(Color.ink)
                    .fixedSize()
            }
            ToolbarButton(title: "全屏预览",symbol:"arrow.up.left.and.arrow.down.right",iconOnly:true) { session.window?.toggleFullScreen(nil) }
        }
        .padding(.horizontal,14).frame(height: 52).background(Color.panel)
        .onChange(of: session.title) { _,_ in timeline = nil }
    }
}

extension Report {
    func modeText(for options: FlowOptions, short: Bool = false) -> String {
        guard options.interpolate, let generation else { return "原帧" }
        if short { return generation.label }
        let prefix = options.mode == .game ? "游戏 " : ""
        return "\(prefix)\(Int(options.rate.rounded()))→\(Int((options.rate * 2).rounded())) · \(generation.label)"
    }
}

private struct Statistics: View {
    @ObservedObject var session: Session
    let report: Report
    let compact: Bool
    let hide: () -> Void
    private func number(_ value: Double, digits: Int = 1, unit: String = "") -> String {
        guard value.isFinite, value > 0 else { return "—" }
        return String(format: "%.*f%@", digits, value, unit)
    }
    private func metric(_ title: String, _ value: Double, digits: Int = 1, unit: String = "") -> some View {
        HStack(spacing: 5) {
            Text(title).foregroundStyle(Color.ink)
            Text(number(value, digits: digits, unit: unit)).monospacedDigit().fontWeight(.medium)
        }.fixedSize()
    }
    private var inputResolution: String {
        report.width > 0 && report.height > 0 ? "\(report.width)×\(report.height)" : "—"
    }
    private var outputResolution: String {
        report.outputWidth > 0 && report.outputHeight > 0 ? "\(report.outputWidth)×\(report.outputHeight)" : "—"
    }
    private var engine: String {
        guard !session.spatialNote.isEmpty else { return "—" }
        return session.spatialNote.split(separator: " ·", maxSplits: 1).first.map(String.init) ?? session.spatialNote
    }
    private var resolution: some View {
        Text("输入 \(inputResolution) → 输出 \(outputResolution)").fixedSize()
    }
    private var summary: some View {
        HStack(spacing: compact ? 10 : 12) {
            metric("呈现", report.presented, digits: 1, unit: " FPS").fontWeight(.bold).foregroundStyle(Color.ember)
            if session.kind == .card { metric("采集至呈现", report.totalMS, unit: " ms") }
            resolution
            if compact || !session.inspector {
                Text(engine).fixedSize()
                Text(String(format: "%.0f Hz", session.displayHz)).monospacedDigit().fixedSize()
            }
            ViewThatFits(in: .horizontal) {
                Text(report.modeText(for: session.options)).fixedSize()
                Text(report.modeText(for: session.options, short: true)).fixedSize()
            }
            .help("补帧尺寸取自最近呈现的生成帧。全屏分辨率看「输出」。")
            if compact {
                Button(action: hide) {
                    Image(systemName: "xmark").font(.system(size: 10, weight: .semibold)).frame(width: 20, height: 20)
                }.buttonStyle(.plain).foregroundStyle(Color.ink).help("隐藏统计 (⌥⌘S)").accessibilityLabel("隐藏统计")
            }
        }
    }
    private var details: some View {
        HStack(spacing: compact ? 10 : 9) {
            metric("输入", report.input)
            metric("生成", report.generated)
            metric("提交", report.submitted)
            if session.kind == .card {
                metric("采集", report.captureMS, unit: " ms")
                metric("推理", report.processMS, unit: " ms")
            }
            metric("GPU", report.gpuMS, digits: 2, unit: " ms")
            metric("上屏", report.presentMS, unit: " ms")
            HStack(spacing: 4) {
                Text("丢帧").foregroundStyle(Color.ink)
                Text("\(report.drops)").monospacedDigit().fontWeight(.medium)
            }.foregroundStyle(report.drops > 0 ? Color.ember : Color.ink).fixedSize()
        }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if session.canPlay && !session.playing {
                HStack(spacing: 12) {
                    Label("已暂停", systemImage: "pause").foregroundStyle(Color.ink)
                    resolution
                    Text(engine).foregroundStyle(Color.ink)
                }
            } else {
                summary
                ViewThatFits(in: .horizontal) {
                    details.fixedSize()
                    ScrollView(.horizontal) { details }.scrollIndicators(.hidden)
                }
            }
        }
        .font(.system(size: compact ? 11 : 11.5))
        .padding(.horizontal, compact ? 13 : 16).padding(.vertical, compact ? 9 : 6)
        .frame(maxWidth: compact ? nil : .infinity, minHeight: compact ? 58 : 56, alignment: .leading)
        .fixedSize(horizontal: compact, vertical: true)
        .background(compact ? Color.black.opacity(0.78) : Color.chrome)
        .overlay {
            if compact { RoundedRectangle(cornerRadius: 10).stroke(Color.white.opacity(0.12), lineWidth: 1) }
        }
        .clipShape(RoundedRectangle(cornerRadius: compact ? 10 : 0))
    }
}

struct RadioOverlay: View {
    let captions: [RadioCaption]
    let notice: String
    @Binding var position: RadioPosition
    @Binding var editing: Bool
    @GestureState private var drag: CGSize?
    @State private var box = CGSize.zero
    @State private var hovering = false

    var body: some View {
        GeometryReader { canvas in
            if editing || !captions.isEmpty || !notice.isEmpty || drag != nil {
                let area = canvas.size
                let fontSize = min(23, max(14, area.width / 98))
                let width = min(area.width, max(272, fontSize * 22))
                let anchor = position.moved(by: drag ?? .zero, in: area, box: box)
                let outline = RoundedRectangle(cornerRadius: 10, style: .continuous)
                Color.clear.allowsHitTesting(false)
                    .overlay(alignment: .topLeading) {
                        VStack(alignment: .leading, spacing: 8) {
                            if editing {
                                HStack(spacing: 8) {
                                    Image(systemName: "arrow.up.and.down.and.arrow.left.and.right")
                                        .foregroundStyle(Color.ember)
                                    Text("拖动字幕框调整位置")
                                    Spacer(minLength: 2)
                                    Button("完成") { editing = false }
                                        .buttonStyle(.bordered).controlSize(.small)
                                }
                                .font(.system(size: max(13, fontSize * 0.82), weight: .medium))
                            }
                            if !notice.isEmpty {
                                Text(verbatim: notice)
                                    .font(.system(size: max(14, fontSize * 0.86), weight: .medium))
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            if !captions.isEmpty {
                                ViewThatFits(in: .vertical) {
                                    lines(fontSize)
                                    lines(14)
                                }
                            }
                            if editing && captions.isEmpty && notice.isEmpty {
                                line("警频", "警察对讲字幕会显示在这里。", fontSize)
                            }
                        }
                        .padding(.horizontal, 13).padding(.vertical, 10)
                        .frame(width: width, alignment: .leading)
                        .foregroundStyle(Color.white)
                        .background(.black.opacity(0.79), in: outline)
                        .overlay {
                            outline.strokeBorder(Color.ember.opacity(editing || drag != nil ? 0.95 : (hovering ? 0.70 : 0)), lineWidth: 1.5)
                        }
                        .contentShape(Rectangle())
                        .onGeometryChange(for: CGSize.self) { $0.size } action: { box = $0 }
                        .onHover { hovering = $0 }
                        .help("拖动调整位置，⇧⌘P 显示定位框")
                        .gesture(DragGesture(minimumDistance: 2, coordinateSpace: .named("radioCanvas"))
                            .updating($drag) { value, translation, _ in translation = value.translation }
                            .onEnded { value in
                                position = position.moved(by: value.translation, in: area, box: box)
                            })
                        .alignmentGuide(.leading) { -anchor.x * max(0, area.width - $0.width) }
                        .alignmentGuide(.top) { -anchor.y * max(0, area.height - $0.height) }
                    }
            }
        }
        .coordinateSpace(name: "radioCanvas")
        .padding(12)
    }

    private func lines(_ fontSize: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            ForEach(captions.indices.reversed(), id: \.self) { index in
                let cue = captions[index]
                line(cue.role, cue.text, fontSize)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func line(_ role: String, _ text: String, _ fontSize: CGFloat) -> some View {
        let speaker = Text(verbatim: role).foregroundStyle(Color.ember)
            .font(.system(size: fontSize * 0.89, weight: .bold))
        return Text("\(speaker)  \(Text(verbatim: text))")
            .font(.system(size: fontSize, weight: .medium))
            .lineSpacing(fontSize * 0.16)
            .fixedSize(horizontal: false, vertical: true)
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
                                    if session.error != nil && session.canReconnectCard {
                                        Button("重新连接采集卡") { session.reconnectCard() }
                                            .buttonStyle(.borderedProminent)
                                    }
                                    Button("打开视频") { session.chooseFile() }
                                    Button("选择采集卡") { session.showDevices = true }
                                    Button("播放演示") { session.startDemo(play: true) }
                                }.controlSize(.large)
                            }
                        } else if session.loading {
                            ProgressView().controlSize(.large).padding(16).background(.black.opacity(0.55),in: Circle())
                        } else if session.canPlay && !session.playing && !session.effects.compare && !session.inspector {
                            Button { session.togglePlay() } label: {
                                Image(systemName:"play.fill").font(.system(size: 24,weight: .medium)).padding(.leading,3)
                                    .frame(width: 64,height: 64).background(.black.opacity(0.62),in: Circle())
                                    .overlay(Circle().stroke(.white.opacity(0.4)))
                            }.buttonStyle(.plain).accessibilityLabel("播放")
                        }
                    }
                    .frame(maxWidth:.infinity,maxHeight:.infinity).clipped()
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) {
                        guard session.kind != .idle else { return }
                        session.window?.toggleFullScreen(nil)
                    }
                    .overlay(alignment: .topLeading) {
                        if session.fullscreen && session.showStats && session.kind != .idle {
                            Statistics(session: session, report: session.report, compact: true) { session.showStats = false }
                                .padding(14)
                        }
                    }
                    .overlay(alignment: .bottom) {
                        if session.effects.compare && session.kind != .idle {
                            HStack { Text("原图"); Spacer(); Text("调整后") }.font(.callout.bold())
                                .shadow(color: .black,radius: 2,y: 1).padding(15).allowsHitTesting(false)
                        }
                    }
                    .overlay {
                        RadioOverlay(captions: session.radioCaptions, notice: session.radioNotice,
                                     position: $session.radioPosition, editing: $session.positioningRadio)
                    }
                    if !session.fullscreen {
                        Footer(session: session)
                        if session.showStats && session.kind != .idle {
                            Divider()
                            Statistics(session: session, report: session.report, compact: false) { session.showStats = false }
                        }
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
        .alert("无法载入 LUT", isPresented: Binding(get: { session.lutError != nil },
            set: { if !$0 { session.lutError = nil } })) {
            Button("重新选择…") { session.lutError = nil; session.chooseLUT() }
            Button("关闭", role: .cancel) {}
        } message: { Text(session.lutError ?? "") }
    }
}
