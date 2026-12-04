import AppKit
import InputMapper
import SwiftUI

@MainActor
final class InputCaptureView: NSView {
    private let renderer: NSView
    private weak var coordinator: StreamCoordinator?
    var videoSize: (UInt16, UInt16)?

    init(renderer: NSView, coordinator: StreamCoordinator) {
        self.renderer = renderer
        self.coordinator = coordinator
        super.init(frame: .zero)
        renderer.translatesAutoresizingMaskIntoConstraints = false
        addSubview(renderer)
        NSLayoutConstraint.activate([
            renderer.leadingAnchor.constraint(equalTo: leadingAnchor),
            renderer.trailingAnchor.constraint(equalTo: trailingAnchor),
            renderer.topAnchor.constraint(equalTo: topAnchor),
            renderer.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
    }

    required init?(coder: NSCoder) { nil }
    override var acceptsFirstResponder: Bool { true }
    override var needsPanelToBecomeKey: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        super.hitTest(point) == nil ? nil : self
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        touch(.down, event: event)
    }

    override func mouseDragged(with event: NSEvent) { touch(.move, event: event) }
    override func mouseUp(with event: NSEvent) { touch(.up, event: event) }

    override func scrollWheel(with event: NSEvent) {
        guard let (width, height) = videoSize else { return }
        do {
            coordinator?.send([try AppKitPointerMapper.scroll(
                event: event, view: self, width: width, height: height
            )])
        } catch {
            coordinator?.inputError(error)
        }
    }

    override func keyDown(with event: NSEvent) { coordinator?.handleKey(event) }
    override func keyUp(with event: NSEvent) { coordinator?.handleKey(event) }
    override func flagsChanged(with event: NSEvent) { coordinator?.handleKey(event) }

    override func resignFirstResponder() -> Bool {
        coordinator?.releaseKeys()
        return super.resignFirstResponder()
    }

    private func touch(_ action: TouchAction, event: NSEvent) {
        guard let (width, height) = videoSize else { return }
        do {
            coordinator?.send([try AppKitPointerMapper.touch(
                action, event: event, view: self, width: width, height: height
            )])
        } catch {
            coordinator?.inputError(error)
        }
    }
}

struct VideoSurface: NSViewRepresentable {
    let view: NSView
    func makeNSView(context: Context) -> NSView { view }
    func updateNSView(_ nsView: NSView, context: Context) {}
}
