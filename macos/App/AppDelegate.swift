import AppKit
import SwiftUI
import VeyraCore

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuItemValidation {
    private let model = Session()
    private var mainWindow: NSWindow?
    private var clock: Timer?
    private var keys: Any?
    private var mouseMoves: Any?
    private var hideCursorTimer: Timer?
    private var pendingFile: URL?
    private var check: WindowCheck?
    func applicationDidFinishLaunching(_ note: Notification) {
        NSApp.appearance = NSAppearance(named: .darkAqua)
        installMenu()
        let width = min(1360, (NSScreen.main?.visibleFrame.width ?? 1420) - 70)
        let height = min(760, (NSScreen.main?.visibleFrame.height ?? 870) - 70)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height),
                              styleMask: [.titled,.resizable,.closable,.miniaturizable,.fullSizeContentView],
                              backing: .buffered, defer: false)
        window.title = "P5 Cast"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        window.isOpaque = true
        window.backgroundColor = .black
        window.minSize = NSSize(width: 908,height: 550)
        window.collectionBehavior = [.fullScreenPrimary]
        window.delegate = self
        model.window = window
        mainWindow = window
        let hosting = NSHostingView(rootView: PlayerWindow(session: model))
        hosting.sizingOptions = []
        window.contentView = hosting
        let args = CommandLine.arguments
        let preferred: NSScreen?
        if args.contains("--hz120") {
            preferred = NSScreen.screens.first { $0.maximumFramesPerSecond >= 120 }
        } else if args.contains("--uhd") || args.contains("--qhd") {
            preferred = NSScreen.screens.first { screen in
                screen.frame.width * screen.backingScaleFactor >= 3840 &&
                screen.frame.height * screen.backingScaleFactor >= 2160
            }
        } else {
            preferred = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) }
        }
        if let area = preferred?.visibleFrame {
            window.setFrameOrigin(NSPoint(x: area.midX - window.frame.width/2, y: area.midY - window.frame.height/2))
        } else { window.center() }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        updateRefresh()
        clock = Timer.scheduledTimer(withTimeInterval: 0.25,repeats: true) { [weak self] _ in self?.model.refresh() }
        keys = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.window === self.mainWindow, self.mainWindow?.attachedSheet == nil,
                  event.modifierFlags.intersection([.command,.option,.control]).isEmpty,
                  !(event.window?.firstResponder is NSTextView) else { return event }
            switch event.keyCode {
            case 49 where self.model.canPlay: self.model.togglePlay()
            case 123 where self.model.kind == .file && !(event.window?.firstResponder is NSSlider): self.model.seek(self.model.position-5)
            case 124 where self.model.kind == .file && !(event.window?.firstResponder is NSSlider): self.model.seek(self.model.position+5)
            case 53 where self.model.positioningRadio: self.model.positioningRadio = false
            case 53 where self.model.fullscreen: self.mainWindow?.toggleFullScreen(nil)
            default: return event
            }
            return nil
        }
        if !VeyraLaunch.isAutomation {
            mouseMoves = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged]) { [weak self] event in
                self?.handleMouseMoved(event)
                return event
            }
        }
        if args.contains("--window-test") || args.contains("--live-test") {
            check = WindowCheck(model, window: window, card: args.contains("--live-test"))
            DispatchQueue.main.asyncAfter(deadline: .now()+0.6) { [weak self] in self?.check?.start() }
        } else if let url = pendingFile {
            model.open(url)
        } else {
            model.startDemo(play: args.contains("--demo"))
        }
    }
    func application(_ application: NSApplication, open urls: [URL]) {
        guard let url = urls.first(where: { $0.isFileURL }) else { return }
        if mainWindow == nil { pendingFile = url } else { model.open(url) }
    }
    private func updateRefresh() {
        guard let screen = mainWindow?.screen,
              let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return }
        let display = number.uint32Value
        let active = CGDisplayCopyDisplayMode(display)?.refreshRate ?? 0
        var online = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        CGGetOnlineDisplayList(16, &online, &count)
        let mirrors = online.prefix(Int(count)).filter { CGDisplayMirrorsDisplay($0) == display }
            .compactMap { CGDisplayCopyDisplayMode($0)?.refreshRate }
        model.setRefresh(DisplayTiming.refresh(system: active > 0 ? active : Double(screen.maximumFramesPerSecond), mirrors: mirrors))
    }
    func applicationDidChangeScreenParameters(_ notification: Notification) { updateRefresh() }
    func windowDidChangeScreen(_ note: Notification) { updateRefresh() }
    func windowWillEnterFullScreen(_ note: Notification) {
        model.enteringLiveFullscreen = model.kind == .card && model.fullscreenMode.lowLatency
        model.fullscreen = true
    }
    func windowDidEnterFullScreen(_ note: Notification) {
        model.enteringLiveFullscreen = false
        if model.kind == .card { model.flow.resumeLivePresentation() }
        scheduleCursorHide()
    }
    func windowDidExitFullScreen(_ note: Notification) {
        cancelCursorHide()
        let before = model.options
        model.fullscreen = false
        if model.kind == .card && model.options == before { model.flow.resumeLivePresentation() }
    }
    func windowDidFailToEnterFullScreen(_ window: NSWindow) {
        cancelCursorHide()
        model.enteringLiveFullscreen = false
        model.fullscreen = false
    }
    func windowDidResignKey(_ notification: Notification) { cancelCursorHide() }
    func windowDidBecomeKey(_ notification: Notification) {
        if model.fullscreen { scheduleCursorHide() }
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationWillTerminate(_ notification: Notification) {
        clock?.invalidate()
        if let keys { NSEvent.removeMonitor(keys) }
        if let mouseMoves { NSEvent.removeMonitor(mouseMoves) }
        cancelCursorHide()
        model.stop(wait: true)
    }
    private var cursorHidingEligible: Bool {
        !VeyraLaunch.isAutomation && model.fullscreen && model.kind != .idle && mainWindow?.isKeyWindow == true
    }
    private func handleMouseMoved(_ event: NSEvent) {
        guard event.window === mainWindow, cursorHidingEligible else {
            cancelCursorHide()
            return
        }
        scheduleCursorHide()
    }
    private func scheduleCursorHide() {
        guard cursorHidingEligible else {
            cancelCursorHide()
            return
        }
        hideCursorTimer?.invalidate()
        hideCursorTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: false) { [weak self] _ in
            guard let self else { return }
            self.hideCursorTimer = nil
            if self.cursorHidingEligible { NSCursor.setHiddenUntilMouseMoves(true) }
        }
    }
    private func cancelCursorHide() {
        hideCursorTimer?.invalidate()
        hideCursorTimer = nil
        NSCursor.setHiddenUntilMouseMoves(false)
    }
    private func installMenu() {
        let bar = NSMenu()
        NSApp.mainMenu = bar
        func menu(_ title: String) -> NSMenu {
            let item = NSMenuItem()
            bar.addItem(item)
            let child = NSMenu(title: title)
            item.submenu = child
            return child
        }
        func add(_ menu: NSMenu, _ text: String, _ key: String, _ selector: Selector,
                 _ flags: NSEvent.ModifierFlags = .command) {
            let item = menu.addItem(withTitle: text,action: selector,keyEquivalent: key)
            item.keyEquivalentModifierMask = flags
            item.target = self
        }
        let app = menu("P5 Cast")
        app.addItem(withTitle: "关于 P5 Cast", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        app.addItem(.separator())
        app.addItem(withTitle: "隐藏 P5 Cast", action: #selector(NSApplication.hide(_:)),keyEquivalent: "h")
        app.addItem(withTitle: "退出 P5 Cast",action: #selector(NSApplication.terminate(_:)),keyEquivalent:"q")
        let file = menu("文件")
        add(file,"打开视频…","o",#selector(openMovie))
        add(file,"导入 LUT…","l",#selector(importLook))
        add(file,"选择采集卡…","k",#selector(card))
        add(file,"播放演示","d",#selector(demo))
        add(file,"停止当前来源",".",#selector(stop))
        file.addItem(.separator())
        file.addItem(withTitle:"关闭窗口",action:#selector(NSWindow.performClose(_:)),keyEquivalent:"w")
        let view = menu("显示")
        add(view,"显示或隐藏画面调整","i",#selector(inspector))
        add(view,"切换原图对照","c",#selector(compare),[.command,.option])
        add(view,"显示详细统计","s",#selector(stats(_:)),[.command,.option])
        add(view,"警频中文字幕","p",#selector(toggleRadio),[.command,.option])
        add(view,"调整警频字幕位置","P",#selector(positionRadio),[.command,.shift])
        add(view,"还原警频字幕位置","",#selector(resetRadioPosition))
        view.addItem(.separator())
        for (mode, title, shortcut) in [(CaptureFullscreenMode.uhd, "采集卡 4K 低延迟全屏", "4"),
                                       (.qhd, "采集卡 2K 低延迟全屏", "2"),
                                       (.native, "采集卡原生全屏（优先插帧画质）", "")] {
            let item = view.addItem(withTitle: title, action: #selector(selectFullscreenMode(_:)), keyEquivalent: shortcut)
            item.representedObject = mode.rawValue
            item.keyEquivalentModifierMask = [.command, .option]
            item.state = model.fullscreenMode == mode ? .on : .off
            item.target = self
        }
        view.addItem(.separator())
        add(view,"进入或退出全屏","f",#selector(fullscreen),[.command,.control])
        let windows = menu("窗口")
        windows.addItem(withTitle:"最小化",action:#selector(NSWindow.performMiniaturize(_:)),keyEquivalent:"m")
        NSApp.windowsMenu = windows
    }
    @objc private func openMovie() { model.chooseFile() }
    @objc private func importLook() { model.chooseLUT() }
    @objc private func card() { model.showDevices = true }
    @objc private func demo() { model.startDemo(play: true) }
    @objc private func stop() { model.stop() }
    @objc private func inspector() { model.inspector.toggle() }
    @objc private func toggleRadio() { model.toggleRadio() }
    @objc private func positionRadio() { model.positioningRadio.toggle() }
    @objc private func resetRadioPosition() { model.radioPosition = RadioPosition() }
    @objc private func compare() { model.effects.bypass = false; model.effects.compare.toggle() }
    @objc private func stats(_ sender: NSMenuItem) {
        model.showStats.toggle()
        sender.state = model.showStats ? .on : .off
    }
    @objc private func selectFullscreenMode(_ sender: NSMenuItem) {
        if let value = sender.representedObject as? String, let mode = CaptureFullscreenMode(rawValue: value) {
            model.fullscreenMode = mode
        }
    }
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(selectFullscreenMode(_:)),
           let value = menuItem.representedObject as? String {
            menuItem.state = model.fullscreenMode.rawValue == value ? .on : .off
        } else if menuItem.action == #selector(stats(_:)) {
            menuItem.state = model.showStats ? .on : .off
        } else if menuItem.action == #selector(positionRadio) {
            menuItem.state = model.positioningRadio ? .on : .off
            return mainWindow?.attachedSheet == nil
        } else if menuItem.action == #selector(toggleRadio) {
            menuItem.state = model.policeSubtitles ? .on : .off
            return mainWindow?.attachedSheet == nil
        }
        return true
    }
    @objc private func fullscreen() { mainWindow?.toggleFullScreen(nil) }
}
