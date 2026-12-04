import AppKit
import SwiftUI

/// Borderless panels cannot become key by default, which blocks text fields and
/// keyboard input while anchored. `becomesKeyOnlyIfNeeded` keeps it key only on demand.
final class MirrorPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

@MainActor
final class MirrorPanelController: NSObject, NSWindowDelegate {
    private let panel: MirrorPanel
    private let viewModel: MirrorerViewModel
    private weak var statusItem: NSStatusItem?
    var onVisibilityChanged: ((Bool, Bool) -> Void)?
    private var outsideClickMonitor: Any?
    private var globalClickMonitor: Any?

    private let anchoredSize = NSSize(width: 380, height: 620)
    private let savedFrameKey = "mirrorPanelFrame"

    init(viewModel: MirrorerViewModel, statusItem: NSStatusItem?) {
        self.viewModel = viewModel
        self.statusItem = statusItem
        panel = MirrorPanel(
            contentRect: NSRect(origin: .zero, size: anchoredSize),
            styleMask: [.nonactivatingPanel, .fullSizeContentView],
            backing: .buffered,
            defer: true
        )
        super.init()
        panel.delegate = self
        configureContent()
        configurePanel()
        installOutsideClickMonitors()
    }

    func toggle() {
        if panel.isVisible {
            close()
        } else {
            show()
        }
    }

    func show() {
        if viewModel.isPinned {
            restoreFloatingFrame()
        } else {
            positionBelowStatusItem()
        }
        panel.makeKeyAndOrderFront(nil)
        onVisibilityChanged?(true, viewModel.isPinned)
    }

    func close() {
        guard panel.isVisible else { return }
        if viewModel.isPinned, panel.isVisible {
            saveFloatingFrame()
        }
        panel.orderOut(nil)
        onVisibilityChanged?(false, viewModel.isPinned)
    }

    func windowWillClose(_ notification: Notification) {
        if viewModel.isPinned {
            saveFloatingFrame()
        }
        onVisibilityChanged?(false, viewModel.isPinned)
    }

    func dispose() {
        close()
        if let outsideClickMonitor {
            NSEvent.removeMonitor(outsideClickMonitor)
            self.outsideClickMonitor = nil
        }
        if let globalClickMonitor {
            NSEvent.removeMonitor(globalClickMonitor)
            self.globalClickMonitor = nil
        }
    }

    func setPinned(_ pinned: Bool) {
        guard viewModel.isPinned != pinned else { return }
        viewModel.isPinned = pinned
        if pinned {
            panel.styleMask = [.titled, .closable, .resizable, .fullSizeContentView]
            panel.titleVisibility = .hidden
            panel.titlebarAppearsTransparent = true
            panel.isMovableByWindowBackground = true
            panel.level = .floating
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            panel.contentAspectRatio = NSSize(width: anchoredSize.width, height: anchoredSize.height)
            panel.minSize = NSSize(width: 340, height: 520)
            panel.maxSize = NSSize(width: 760, height: 1240)
            restoreFloatingFrame()
        } else {
            saveFloatingFrame()
            panel.styleMask = [.nonactivatingPanel, .fullSizeContentView]
            panel.isMovableByWindowBackground = false
            panel.level = .statusBar
            panel.collectionBehavior = [.transient, .canJoinAllSpaces]
            panel.minSize = anchoredSize
            panel.maxSize = anchoredSize
            positionBelowStatusItem()
        }
    }

    private func configurePanel() {
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = true
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.hasShadow = true
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.level = .statusBar
        panel.collectionBehavior = [.transient, .canJoinAllSpaces]
        panel.minSize = anchoredSize
        panel.maxSize = anchoredSize
    }

    private func configureContent() {
        let visualEffect = NSVisualEffectView()
        visualEffect.material = .hudWindow
        visualEffect.blendingMode = .behindWindow
        visualEffect.state = .active
        visualEffect.wantsLayer = true
        visualEffect.layer?.cornerRadius = 14
        visualEffect.layer?.masksToBounds = true

        let host = NSHostingView(rootView: MirroringPanel(viewModel: viewModel) { [weak self] pinned in
            self?.setPinned(pinned)
        })
        host.translatesAutoresizingMaskIntoConstraints = false
        visualEffect.addSubview(host)
        NSLayoutConstraint.activate([
            host.leadingAnchor.constraint(equalTo: visualEffect.leadingAnchor),
            host.trailingAnchor.constraint(equalTo: visualEffect.trailingAnchor),
            host.topAnchor.constraint(equalTo: visualEffect.topAnchor),
            host.bottomAnchor.constraint(equalTo: visualEffect.bottomAnchor)
        ])
        panel.contentView = visualEffect
    }

    private func positionBelowStatusItem() {
        guard let button = statusItem?.button, let screen = button.window?.screen else { return }
        let anchor = button.window?.convertToScreen(button.convert(button.bounds, to: nil)) ?? .zero
        panel.setFrame(
            PanelGeometry.anchoredFrame(below: anchor, size: anchoredSize, within: screen.visibleFrame),
            display: true
        )
    }

    private func restoreFloatingFrame() {
        guard
            let saved = UserDefaults.standard.string(forKey: savedFrameKey),
            let screen = NSScreen.main
        else {
            positionBelowStatusItem()
            return
        }
        let frame = PanelGeometry.clampedFrame(NSRectFromString(saved), within: screen.visibleFrame)
        panel.setFrame(frame, display: true)
    }

    private func saveFloatingFrame() {
        UserDefaults.standard.set(NSStringFromRect(panel.frame), forKey: savedFrameKey)
    }

    private func installOutsideClickMonitors() {
        outsideClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard let self, self.panel.isVisible, !self.viewModel.isPinned else { return event }
            if !Self.isPanelInteraction(event.window, panel: self.panel, statusWindow: self.statusItem?.button?.window) {
                self.close()
            }
            return event
        }
        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            DispatchQueue.main.async {
                guard let self, self.panel.isVisible, !self.viewModel.isPinned else { return }
                let point = NSEvent.mouseLocation
                let statusFrame = self.statusItem?.button?.window?.frame ?? .zero
                if !self.panel.frame.contains(point) && !statusFrame.contains(point) {
                    self.close()
                }
            }
        }
    }

    static func isPanelInteraction(_ window: NSWindow?, panel: NSWindow, statusWindow: NSWindow?) -> Bool {
        var current = window
        while let window = current {
            if window === panel || window === statusWindow {
                return true
            }
            current = window.sheetParent ?? window.parent
        }
        return false
    }

}
