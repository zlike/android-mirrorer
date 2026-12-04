import AppKit
import Combine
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

    private static let defaultSize = NSSize(width: 380, height: 620)
    private static let fallbackChrome = CGSize(width: 24, height: 230)
    private static let anchoredPreviewLongSide: CGFloat = 640
    private var anchoredSize = MirrorPanelController.defaultSize
    private var subscriptions: Set<AnyCancellable> = []
    private var lastPreview = CGSize.zero
    private var fittedChrome: CGSize?
    private var chromeRefits = 0
    private let savedFrameKey = "mirrorPanelFrame"

    init(viewModel: MirrorerViewModel, statusItem: NSStatusItem?, onOpenSettings: @escaping () -> Void) {
        self.viewModel = viewModel
        self.statusItem = statusItem
        panel = MirrorPanel(
            contentRect: NSRect(origin: .zero, size: Self.defaultSize),
            styleMask: [.nonactivatingPanel, .fullSizeContentView],
            backing: .buffered,
            defer: true
        )
        super.init()
        panel.delegate = self
        configureContent(onOpenSettings: onOpenSettings)
        configurePanel()
        installOutsideClickMonitors()
        viewModel.$videoPixelSize.removeDuplicates().dropFirst().sink { [weak self] video in
            self?.chromeRefits = 0
            self?.fitToVideo(video)
        }.store(in: &subscriptions)
        viewModel.$previewSize.sink { [weak self] preview in
            self?.previewChanged(preview)
        }.store(in: &subscriptions)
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
            updateAnchoredSize(for: viewModel.videoPixelSize)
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
            panel.contentResizeIncrements = NSSize(width: 1, height: 1)
            panel.minSize = NSSize(width: 340, height: 360)
            panel.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
            restoreFloatingFrame()
            fitToVideo(viewModel.videoPixelSize)
        } else {
            saveFloatingFrame()
            panel.styleMask = [.nonactivatingPanel, .fullSizeContentView]
            panel.isMovableByWindowBackground = false
            panel.level = .statusBar
            panel.collectionBehavior = [.transient, .canJoinAllSpaces]
            updateAnchoredSize(for: viewModel.videoPixelSize)
            positionBelowStatusItem()
        }
    }

    /// Pinned resizing keeps the preview at the video aspect, so the phone fills it without bars.
    func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        guard viewModel.isPinned, let video = viewModel.videoPixelSize else { return frameSize }
        let chrome = fittedChrome ?? currentChrome(preview: lastPreview)
        var width = panel.contentRect(forFrameRect: NSRect(origin: .zero, size: frameSize)).width
        guard var height = PanelGeometry.contentHeight(forWidth: width, video: video, chrome: chrome) else {
            return frameSize
        }
        if let screen = panel.screen ?? NSScreen.main {
            let maxHeight = panel.contentRect(forFrameRect: screen.visibleFrame).height
            if height > maxHeight {
                height = maxHeight
                width = ((height - chrome.height) * video.width / video.height + chrome.width).rounded()
            }
        }
        return panel.frameRect(forContentRect: NSRect(x: 0, y: 0, width: width, height: height)).size
    }

    private func currentChrome(preview: CGSize) -> CGSize {
        let content = panel.contentView?.bounds.size ?? .zero
        guard preview.width > 0, preview.height > 0,
              content.width > preview.width, content.height > preview.height else { return Self.fallbackChrome }
        return CGSize(width: content.width - preview.width, height: content.height - preview.height)
    }

    /// Chrome height changes when the stream starts (the picker compacts); refit a bounded
    /// number of times so text reflow can never make the panel oscillate.
    private func previewChanged(_ preview: CGSize) {
        lastPreview = preview
        guard let video = viewModel.videoPixelSize, !panel.inLiveResize, chromeRefits < 3 else { return }
        let chrome = currentChrome(preview: preview)
        guard let fitted = fittedChrome,
              abs(fitted.width - chrome.width) > 2 || abs(fitted.height - chrome.height) > 2 else { return }
        chromeRefits += 1
        fitToVideo(video)
    }

    private func fitToVideo(_ video: CGSize?) {
        if viewModel.isPinned {
            guard let video, let screen = panel.screen ?? NSScreen.main else { return }
            let chrome = currentChrome(preview: lastPreview)
            fittedChrome = chrome
            let longSide = max(lastPreview.width, lastPreview.height, 300)
            let maxContent = panel.contentRect(forFrameRect: screen.visibleFrame).size
            guard let size = PanelGeometry.fittedContentSize(
                video: video, chrome: chrome, previewLongSide: longSide, minWidth: 340, maxSize: maxContent
            ) else { return }
            var frame = panel.frameRect(forContentRect: NSRect(origin: .zero, size: size))
            frame.origin = NSPoint(x: panel.frame.minX, y: panel.frame.maxY - frame.height)
            panel.setFrame(PanelGeometry.clampedFrame(frame, within: screen.visibleFrame), display: true)
        } else {
            updateAnchoredSize(for: video)
            if panel.isVisible { positionBelowStatusItem() }
        }
    }

    private func updateAnchoredSize(for video: CGSize?) {
        var size = Self.defaultSize
        fittedChrome = nil
        if let video, let button = statusItem?.button, let screen = button.window?.screen {
            let anchor = button.window?.convertToScreen(button.convert(button.bounds, to: nil)) ?? .zero
            let visible = screen.visibleFrame
            let chrome = currentChrome(preview: lastPreview)
            let maxSize = CGSize(width: visible.width - 16, height: min(anchor.minY, visible.maxY) - visible.minY - 8)
            if let fitted = PanelGeometry.fittedContentSize(
                video: video, chrome: chrome, previewLongSide: Self.anchoredPreviewLongSide,
                minWidth: 340, maxSize: maxSize
            ) {
                size = fitted
                fittedChrome = chrome
            }
        }
        anchoredSize = size
        panel.minSize = size
        panel.maxSize = size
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

    private func configureContent(onOpenSettings: @escaping () -> Void) {
        let visualEffect = NSVisualEffectView()
        visualEffect.material = .hudWindow
        visualEffect.blendingMode = .behindWindow
        visualEffect.state = .active
        visualEffect.wantsLayer = true
        visualEffect.layer?.cornerRadius = 14
        visualEffect.layer?.masksToBounds = true

        let host = NSHostingView(rootView: MirroringPanel(viewModel: viewModel, onPinChanged: { [weak self] pinned in
            self?.setPinned(pinned)
        }, onOpenSettings: onOpenSettings))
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
