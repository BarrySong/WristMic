import AppKit
import SwiftUI
import UniformTypeIdentifiers

@main
@MainActor
final class MacDelegate: NSObject, NSApplicationDelegate {
    static func main() {
        let app = NSApplication.shared
        let delegate = MacDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }

    #if DEBUG
    private let isUIPreview = CommandLine.arguments.contains("--preview-daily")
    #endif
    private lazy var model: MacModel = {
        #if DEBUG
        if isUIPreview { return .preview(paired: true) }
        #endif
        return MacModel()
    }()
    private let navigation = MacNavigation()
    private var window: NSWindow?
    private var aboutWindow: NSWindow?
    private var statusItem: NSStatusItem?
    private var statusPopover: NSPopover?
    private var dailyContentHeight: CGFloat?
    private let dailyInitialHeight: CGFloat = 400
    private let wizardHeight: CGFloat = 548

    func applicationDidFinishLaunching(_ notification: Notification) {
        configureAppMenu()
        configureStatusItem()
        navigation.onModeChange = { [weak self] in self?.resizeForCurrentPage() }
        model.showPairingRequest = { [weak self] in self?.showPairingRequest() }
        #if DEBUG
        if !isUIPreview { model.start() }
        #else
        model.start()
        #endif
        showMain()
    }

    private func configureAppMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        let app = NSMenu(title: "手腕麦克风")
        let about = app.addItem(withTitle: "关于手腕麦克风", action: #selector(showAboutFromMenu), keyEquivalent: "")
        about.target = self
        app.addItem(.separator())
        let settings = app.addItem(withTitle: "设置", action: #selector(showMainFromMenu), keyEquivalent: ",")
        settings.target = self
        let setup = app.addItem(withTitle: "设置向导", action: #selector(showSetupFromMenu), keyEquivalent: "")
        setup.target = self
        let remove = app.addItem(withTitle: "卸载手腕麦克风…", action: #selector(uninstall), keyEquivalent: "")
        remove.target = self
        app.addItem(.separator())
        app.addItem(withTitle: "退出手腕麦克风", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = app
        main.addItem(appItem)

        let editItem = NSMenuItem()
        let edit = NSMenu(title: "编辑")
        for (title, selector, key) in [
            ("撤销", "undo:", "z"), ("剪切", "cut:", "x"), ("复制", "copy:", "c"),
            ("粘贴", "paste:", "v"), ("全选", "selectAll:", "a")
        ] {
            edit.addItem(withTitle: title, action: NSSelectorFromString(selector), keyEquivalent: key)
        }
        editItem.submenu = edit
        main.addItem(editItem)
        NSApp.mainMenu = main
    }

    private func configureStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        guard let button = item.button else { return }
        if let icon = NSApp.applicationIconImage?.copy() as? NSImage {
            icon.size = NSSize(width: 18, height: 18)
            icon.isTemplate = false
            button.image = icon
        }
        button.target = self
        button.action = #selector(handleStatusClick(_:))
        button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        button.toolTip = "手腕麦克风"
        button.setAccessibilityLabel("手腕麦克风")
        statusItem = item
    }

    @objc private func handleStatusClick(_ button: NSStatusBarButton) {
        let event = NSApp.currentEvent
        guard event?.type == .rightMouseUp ||
              (event?.type == .leftMouseUp && event?.modifierFlags.contains(.control) == true) else {
            showMainFromMenu()
            return
        }
        if let statusPopover, statusPopover.isShown {
            statusPopover.performClose(nil)
            return
        }
        let popover: NSPopover
        if let statusPopover {
            popover = statusPopover
        } else {
            let menu = MacQuickMenu(model: model, settings: { [weak self] in self?.showMainFromMenu() }) {
                NSApp.terminate(nil)
            }
            popover = NSPopover()
            popover.behavior = .transient
            popover.appearance = NSAppearance(named: .vibrantLight)
            let controller = NSHostingController(rootView: menu)
            controller.preferredContentSize = NSSize(width: 160, height: 96)
            popover.contentViewController = controller
            popover.contentSize = controller.preferredContentSize
            self.statusPopover = popover
        }
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
    }

    @objc private func showMainFromMenu() {
        statusPopover?.performClose(nil)
        showMain()
    }

    @objc private func showSetupFromMenu() {
        statusPopover?.performClose(nil)
        showSetup()
    }

    @objc private func showAboutFromMenu() {
        statusPopover?.performClose(nil)
        if aboutWindow == nil {
            let controller = NSHostingController(rootView: AboutView())
            let aboutWindow = NSWindow(contentViewController: controller)
            aboutWindow.title = "关于手腕麦克风"
            aboutWindow.styleMask = [.titled, .closable]
            aboutWindow.isOpaque = true
            aboutWindow.backgroundColor = .white
            aboutWindow.isReleasedWhenClosed = false
            aboutWindow.setContentSize(NSSize(width: 300, height: 270))
            aboutWindow.center()
            self.aboutWindow = aboutWindow
        }
        NSApp.activate(ignoringOtherApps: true)
        aboutWindow?.makeKeyAndOrderFront(nil)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !hasVisibleWindows { showMain() }
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        #if DEBUG
        if isUIPreview { return }
        #endif
        model.stop()
    }

    func showMain() {
        if model.pairingRequest != nil {
            showPairingRequest()
        } else if model.paired && model.driverPresent {
            navigation.step = nil
            showWindow()
        } else {
            showSetup()
        }
    }

    func showSetup() {
        navigation.step = model.pairingRequest == nil ? .driver : .pair
        showWindow()
    }

    private func showPairingRequest() {
        navigation.step = .pair
        showWindow()
    }

    private func showWindow() {
        if window == nil {
            let content = MacWindowView(model: model, navigation: navigation,
                                        reloadDriver: reloadDriver, openInstaller: openInstaller,
                                        uninstall: uninstall,
                                        showAbout: { [weak self] in self?.showAboutFromMenu() },
                                        onDailyHeightChange: updateDailyHeight)
            let controller = NSHostingController(rootView: content)
            let window = NSWindow(contentViewController: controller)
            window.title = "手腕麦克风"
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
            window.isOpaque = true
            window.backgroundColor = .white
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.isReleasedWhenClosed = false
            window.contentMinSize = NSSize(width: 680, height: 350)
            let wizard = navigation.step != nil
            window.setContentSize(NSSize(width: wizard ? 880 : 780, height: wizard ? wizardHeight : dailyInitialHeight))
            window.center()
            self.window = window
        }
        if window?.isMiniaturized == true { window?.deminiaturize(nil) }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    private func updateDailyHeight(_ height: CGFloat) {
        guard navigation.step == nil, height > 0 else { return }
        if let dailyContentHeight, abs(dailyContentHeight - height) < 0.5 { return }
        dailyContentHeight = height
        resizeForCurrentPage()
    }

    private func resizeForCurrentPage() {
        guard let window, !window.styleMask.contains(.fullScreen) else { return }
        let current = window.frame
        let height: CGFloat
        if navigation.step != nil {
            let width = window.contentRect(forFrameRect: current).width
            height = window.frameRect(forContentRect: NSRect(x: 0, y: 0, width: width, height: wizardHeight)).height
        } else if let dailyContentHeight {
            // The SwiftUI titlebar already occupies part of the full-size window frame.
            height = dailyContentHeight + MacWindowView.titlebarHeight + 1
        } else {
            height = dailyInitialHeight
        }

        var target = current
        target.size.height = ceil(height)
        let screen = window.screen?.visibleFrame
        if let screen { target.size.height = min(target.height, screen.height) }
        target.origin.y = current.maxY - target.height
        if let screen { target.origin.y = max(screen.minY, target.minY) }
        guard abs(current.height - target.height) > 1 else { return }
        window.setFrame(target, display: true)
    }

    private func openInstaller() {
        guard let window else { return }
        let panel = NSOpenPanel()
        panel.title = "选择手腕麦克风安装包"
        panel.prompt = "打开安装器"
        panel.allowedContentTypes = [UTType(filenameExtension: "pkg") ?? .package]
        panel.treatsFilePackagesAsDirectories = false
        panel.beginSheetModal(for: window) { response in
            guard response == .OK, let url = panel.url else { return }
            NSWorkspace.shared.open(url)
        }
    }

    private enum MaintenanceAction: String { case reload, uninstall }

    private func maintenance(_ action: MaintenanceAction) -> String? {
        #if DEBUG
        if isUIPreview { return nil }
        #endif
        let helper = "/Applications/WristMicMac.app/Contents/Resources/WristMicMaintenance.sh"
        guard FileManager.default.fileExists(atPath: helper) else {
            notice("请先安装最新版手腕麦克风，再使用驱动维护功能。")
            return nil
        }
        let source = "do shell script \"/bin/sh \(helper) \(action.rawValue)\" with administrator privileges"
        var error: NSDictionary?
        let result = NSAppleScript(source: source)?.executeAndReturnError(&error)
        if let error {
            if (error[NSAppleScript.errorNumber] as? NSNumber)?.intValue != -128 {
                notice(action == .reload ? "Core Audio 重新加载失败，请稍后重试。" : "卸载没有完成，请稍后重试。")
            }
            return nil
        }
        return result?.stringValue
    }

    private func notice(_ text: String) {
        let alert = NSAlert()
        alert.messageText = text
        alert.addButton(withTitle: "好")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    func reloadDriver() {
        guard maintenance(.reload) != nil else { return }
        model.refreshDriver()
    }

    @objc private func uninstall() {
        let alert = NSAlert()
        alert.messageText = "卸载手腕麦克风？"
        alert.informativeText = "应用和虚拟麦克风驱动会一起移除。重新加载系统音频时，声音可能短暂中断。"
        alert.addButton(withTitle: "取消")
        alert.addButton(withTitle: "卸载")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertSecondButtonReturn,
              let result = maintenance(.uninstall) else { return }
        if result == "removed-audio-reload-pending" {
            notice("应用和驱动文件已移除，Core Audio 重新加载尚未完成。")
        }
        NSApp.terminate(nil)
    }

}

func openSoundSettings() {
    if let url = URL(string: "x-apple.systempreferences:com.apple.Sound-Settings.extension?input") {
        NSWorkspace.shared.open(url)
    }
}
