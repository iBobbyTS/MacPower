import AppKit
import SwiftUI

@main @MainActor
struct MacPower {
    static func main() {
        if CommandLine.arguments.count == 2, CommandLine.arguments[1].hasPrefix("--helper-") {
            do { exit(try HelperService.diagnose(CommandLine.arguments[1])) }
            catch { print(error.localizedDescription); exit(1) }
        }
        let app = NSApplication.shared
        let delegate = MenuDelegate()
        app.setActivationPolicy(.accessory)
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}

@MainActor
final class MenuDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private var model: Monitor!
    private var item: NSStatusItem!
    private let popover = NSPopover()
    private var quitting = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        do {
            guard let file = Bundle.main.url(forResource: "Defaults", withExtension: "json") else {
                throw ControlError.failure("缺少默认配置。请使用完整应用包。")
            }
            let home = try FileManager.default.url(
                for: .applicationSupportDirectory, in: .userDomainMask,
                appropriateFor: nil, create: false
            ).appendingPathComponent("MacPower")
            let store = PreferencesStore(home: home, defaults: try Settings.load(file))
            model = Monitor(store: store)
        } catch {
            let panel = NSAlert()
            panel.messageText = "无法打开 MacPower"
            panel.informativeText = error.localizedDescription
            panel.runModal()
            NSApp.terminate(nil)
            return
        }
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.target = self
        item.button?.action = #selector(toggle(_:))
        item.button?.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        item.button?.imagePosition = .imageOnly
        item.button?.imageScaling = .scaleProportionallyDown
        item.button?.setAccessibilityLabel("MacPower")
        popover.behavior = .transient
        popover.delegate = self
        popover.animates = true
        model.menuChanged = { [weak self] in self?.updateStatus() }
        updateStatus()
        model.startReading()
        let nc = NSWorkspace.shared.notificationCenter
        for name in [
            NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification,
            NSWorkspace.willPowerOffNotification,
        ] {
            nc.addObserver(self, selector: #selector(suspend(_:)), name: name, object: nil)
        }
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
            nc.addObserver(self, selector: #selector(resume(_:)), name: name, object: nil)
        }
        NotificationCenter.default.addObserver(
            self, selector: #selector(systemChanged(_:)),
            name: ProcessInfo.thermalStateDidChangeNotification, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(systemChanged(_:)),
            name: .NSProcessInfoPowerStateDidChange, object: nil)
    }

    @objc private func suspend(_ notice: Notification) {
        switch notice.name {
        case NSWorkspace.willSleepNotification: model.suspend(.sleep)
        case NSWorkspace.sessionDidResignActiveNotification: model.suspend(.inactive)
        default: model.suspend(.shutdown)
        }
        popover.performClose(nil)
    }
    @objc private func resume(_ notice: Notification) {
        model.resume(notice.name == NSWorkspace.didWakeNotification ? .sleep : .inactive)
    }
    @objc private func systemChanged(_ notice: Notification) {
        guard model.running else { return }
        let state = ProcessInfo.processInfo
        if let event = Protection.systemLimit(
            thermal: state.thermalState.rawValue, warning: false,
            lowPower: state.isLowPowerModeEnabled, allowLowPower: model.liveConfig.actuator == .system) {
            model.platformEvent(event)
        }
    }

    private func updateStatus() {
        guard let button = item.button else { return }
        let s = model.stale ? nil : model.sample
        let scope = model.liveConfig.powerScope
        let watts = metric(scope.watts(s), digits: 0) + "W"
        let temp = (s?.waitingForTemperature == true ? "≈" : "") + metric(s?.displayTemperature, digits: 0) + "°"
        let tone = model.status.indicator
        let warning =
            model.pending || model.configIssue != nil || model.stale || (s?.thermal ?? 0) >= 2
            || model.advice?.state == .safety || model.advice?.state == .floor
        let text: String
        switch model.config.menu {
        case .watts: text = watts
        case .temperature: text = temp
        case .both: text = "\(watts) \(temp)"
        case .icon: text = ""
        }
        button.image = tone.statusImage(text, warning: warning)
        let note =
            model.yieldReason ?? model.configIssue ?? model.issue ?? model.advice?.reason ?? ""
        button.toolTip = "MacPower · \(model.status.label)\n\(scope.title) \(watts)　较高均温 \(temp)C\n" + note
        button.setAccessibilityValue(model.status.label + " " + text)
    }

    @objc private func toggle(_ sender: Any?) {
        if popover.isShown {
            popover.performClose(nil)
            return
        }
        guard let button = item.button else { return }
        model.refreshModes()
        let visible = button.window?.screen?.visibleFrame.height ?? 800
        model.home()
        let panel = Panel(model: model, maximumHeight: max(300, visible - 38)) { [weak self] size in
            guard let self, self.popover.isShown else { return }
            self.popover.contentSize = size
        }
        let host = NSHostingController(rootView: panel)
        host.sizingOptions = []
        host.view.frame.size = panel.size
        popover.contentViewController = host
        popover.contentSize = host.view.frame.size
        NSApp.activate(ignoringOtherApps: false)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        if let window = host.view.window {
            window.makeKey()
            window.makeFirstResponder(nil)
        }
    }

    func popoverDidClose(_ notification: Notification) {
        model.home()
        model.flushSave()
        popover.contentViewController = nil
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !popover.isShown && item != nil { toggle(nil) }
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model else { return .terminateNow }
        model.flushSave()
        if !model.running { return .terminateNow }
        if !quitting {
            quitting = true
            model.quit { sender.reply(toApplicationShouldTerminate: true) }
            // 异常挂起时不无限阻止注销。未核对的会话记录保留到下次启动。
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(model.liveConfig[.heartbeat]) + 5) {
                [weak self] in
                if self?.model.running == true { sender.reply(toApplicationShouldTerminate: true) }
            }
        }
        return .terminateLater
    }
}
