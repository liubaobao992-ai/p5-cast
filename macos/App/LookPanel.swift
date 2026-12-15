import SwiftUI
import CoreImage
import VeyraCore

// Use the built-in demo only. No captures, movie pixels or readbacks from the
// live preview enter the thumbnail generator, even when a card is active.
private enum LookSamples {
    static let images = Task.detached(priority: .utility) { () -> [FilmLook: CGImage] in
        guard let poster = try? DemoScene().image(0) else { return [:] }
        let source = CIImage(cvPixelBuffer: poster.buffer).transformed(by: .init(scaleX: 0.15, y: 0.15))
        let context = CIContext(options: [.workingColorSpace: CGColorSpace(name: CGColorSpace.sRGB)!])
        var images = [FilmLook: CGImage]()
        for look in FilmLook.allCases {
            var image = source
            if let table = look.cube {
                let vectors = table.samples.map { SIMD4<Float>($0) }
                let data = vectors.withUnsafeBytes { Data($0) }
                image = image.applyingFilter("CIColorCube", parameters: [
                    "inputCubeDimension": table.size, "inputCubeData": data
                ])
            }
            images[look] = context.createCGImage(image, from: source.extent)
        }
        return images
    }
}

struct LookPanel: View {
    @ObservedObject var session: Session
    @Binding var fx: Effects
    @State private var images: [FilmLook: CGImage] = [:]

    private func thumbnail(_ look: FilmLook) -> some View {
        let chosen = fx.lut === look.cube
        return Button { session.selectLook(look.cube) } label: {
            VStack(spacing: 6) {
                // A non-overlay scroll bar consumes width. If the rows also
                // shrink vertically, the scroll bar can keep toggling itself.
                Color.chrome.frame(height: 68).overlay {
                    if let image = images[look] {
                        Image(decorative: image, scale: 2).resizable().scaledToFill()
                    } else { Image(systemName: "photo").foregroundStyle(Color.ink) }
                }
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(chosen ? Color.ember : .white.opacity(0.1), lineWidth: chosen ? 2 : 1) }
                Text(look.rawValue)
                    .frame(maxWidth: .infinity, minHeight: 16)
                    .overlay(alignment: .leading) {
                        if chosen { Image(systemName: "checkmark").fontWeight(.semibold).padding(.leading, 4) }
                    }
                    .font(.callout).foregroundStyle(chosen ? Color.ember : .primary)
            }.frame(maxWidth: .infinity)
        }.buttonStyle(.plain).accessibilityLabel(look.rawValue)
            .accessibilityAddTraits(chosen ? .isSelected : []).help("使用" + look.rawValue)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(fx.lut?.name ?? "无 LUT", systemImage: "cube")
                    .font(.system(size: 14, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                    .help(fx.lut?.name ?? "选择内置风格或导入 LUT")
                Spacer()
                if session.loadingLUT { ProgressView().controlSize(.small).accessibilityLabel("正在载入 LUT") }
                Toggle("启用 LUT", isOn: Binding(get: { fx.lut != nil && fx.lutEnabled }, set: { fx.lutEnabled = $0 }))
                    .toggleStyle(.switch).labelsHidden().controlSize(.small).disabled(fx.lut == nil)
                    .help("仅开关 LUT，保留调色和补帧")
            }.frame(minHeight: 24)
            Adjustment(name: "强度", value: $fx.lutStrength, range: 0...1, normal: 1, percent: true)
                .disabled(fx.lut == nil || !fx.lutEnabled)
            Divider()
            HStack {
                Text("自定 LUT").font(.headline)
                Spacer()
                Button("导入…", systemImage: "square.and.arrow.down") { session.chooseLUT() }
                    .help("导入 3D .cube 文件 (⌘L)").disabled(session.loadingLUT)
            }
            if session.customLUTs.isEmpty {
                Text("可将 SDR 的 3D .cube 文件拖入窗口。")
                    .font(.callout).foregroundStyle(Color.ink).fixedSize(horizontal: false, vertical: true)
            } else {
                Menu {
                    ForEach(session.customLUTs, id: \.self) { url in
                        Button { session.loadLUT(url) } label: {
                            if url.lastPathComponent == fx.lut?.name {
                                Label(url.lastPathComponent, systemImage: "checkmark")
                            } else {
                                Text(url.lastPathComponent)
                            }
                        }
                    }
                } label: {
                    Text("选择已导入的 LUT（\(session.customLUTs.count)）")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }.disabled(session.loadingLUT)
                Button("在访达中管理", systemImage: "folder") {
                    if let file = session.customLUTs.first {
                        NSWorkspace.shared.activateFileViewerSelecting([file])
                    }
                }.buttonStyle(.link).font(.callout)
            }
            Divider().padding(.vertical, 2)
            Text("内置风格").font(.headline)
            Grid(horizontalSpacing: 10, verticalSpacing: 12) {
                GridRow { thumbnail(.original); thumbnail(.cinema) }
                GridRow { thumbnail(.clear); thumbnail(.amber) }
                GridRow { thumbnail(.matte); thumbnail(.mono) }
            }
        }
        .task { images = await LookSamples.images.value }
    }
}
