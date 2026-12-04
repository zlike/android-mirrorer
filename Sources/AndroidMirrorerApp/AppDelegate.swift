import AppKit
import Combine
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let viewModel = MirrorerViewModel()
    private var statusItem: NSStatusItem?
    private var panelController: MirrorPanelController?
    private var streamCoordinator: StreamCoordinator?
    private var statusSubscription: AnyCancellable?
    private lazy var settingsWindowController = SettingsWindowController()

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        viewModel.record(.appStarted)
        configureStatusItem()
        let coordinator = StreamCoordinator(viewModel: viewModel)
        streamCoordinator = coordinator
        viewModel.coordinator = coordinator
        panelController = MirrorPanelController(viewModel: viewModel, statusItem: statusItem) { [weak self] in
            self?.openSettings(nil)
        }
        panelController?.onVisibilityChanged = { [weak coordinator] visible, pinned in
            coordinator?.panelVisibilityChanged(isVisible: visible, isPinned: pinned)
        }
        viewModel.startDeviceTracking()
        statusSubscription = viewModel.$status.sink { [weak self] _ in
            self?.updateStatusIcon()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        viewModel.stopDeviceTracking()
        panelController?.dispose()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let streamCoordinator, streamCoordinator.hasSession else { return .terminateNow }
        Task {
            await streamCoordinator.stop(reason: .appQuit)
            sender.reply(toApplicationShouldTerminate: !streamCoordinator.hasSession)
        }
        return .terminateLater
    }

    @objc private func statusItemClicked(_ sender: Any?) {
        guard let button = statusItem?.button else { return }
        if NSApp.currentEvent?.type == .rightMouseUp {
            showContextMenu(for: button)
        } else {
            panelController?.toggle()
        }
    }

    private func configureStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.target = self
        item.button?.action = #selector(statusItemClicked(_:))
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        statusItem = item
        updateStatusIcon()
    }

    private func updateStatusIcon() {
        statusItem?.button?.image = NSImage(
            systemSymbolName: viewModel.status.symbolName,
            accessibilityDescription: "Android Mirrorer: \(viewModel.status.label)"
        )
        statusItem?.button?.image?.isTemplate = true
    }

    private func showContextMenu(for button: NSStatusBarButton) {
        let menu = NSMenu()
        menu.addItem(withTitle: "Open Android Mirrorer", action: #selector(togglePanel), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Settings…", action: #selector(openSettings(_:)), keyEquivalent: ",")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Android Mirrorer", action: #selector(quit), keyEquivalent: "q")
        for item in menu.items {
            item.target = self
        }
        menu.popUp(
            positioning: nil,
            at: NSPoint(x: 0, y: button.bounds.height),
            in: button
        )
    }

    @objc private func togglePanel() {
        panelController?.toggle()
    }

    @objc func openSettings(_ sender: Any?) {
        settingsWindowController.present()
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }
}
