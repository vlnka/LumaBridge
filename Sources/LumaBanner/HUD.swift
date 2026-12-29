import AppKit
import SwiftUI
import SystemBannerUI

@MainActor final class HUD: SystemBannerPresentationHost {
    private enum Activity { case idle, holding, drag, dismissing }

    private var presenter = SystemBannerPresenter()
    private var display: CGDirectDisplayID?
    private var level: Double?
    private let panel: NSPanel
    private var timeout: Timer?
    private var activity = Activity.idle
    private let onChange: (Double) -> Void
    private lazy var dragHandler: (Double, Double) -> Void = { [weak self] value, _ in self?.dragged(value) }

    init(onChange: @escaping (Double) -> Void) {
        self.onChange = onChange
        panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .statusBar
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .transient, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
    }

    func show(_ value: Double) -> Bool {
        if activity == .dismissing { return false }
        if activity == .drag { return true }
        let pointer = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(pointer) }) ?? NSScreen.main,
              let number = screen.deviceDescription[.init("NSScreenNumber")] as? NSNumber else { exit(1) }
        let target = number.uint32Value
        let moved = display != target
        if moved {
            if display != nil {
                presenter.presentationHost = nil
                presenter = SystemBannerPresenter()
            }
            display = target
            level = nil
            activity = .idle
            presenter.presentationHost = self
        }
        update(value, on: target)
        if moved {
            let content = BannerView(rootView: presenter.makeBannerView(for: Int(target)))
            content.hasAnimationMargins = true
            content.onScroll = { [weak self] delta in self?.scroll(delta) }
            let size = content.fittingSize
            panel.contentView = content
            panel.setContentSize(size)
            panel.setFrameTopLeftPoint(NSPoint(x: screen.frame.midX - size.width / 2, y: screen.visibleFrame.maxY))
        }
        if moved || !panel.isVisible { panel.orderFrontRegardless() }
        scheduleDismissal()
        return true
    }

    private func update(_ value: Double, on target: CGDirectDisplayID) {
        guard level != value else { return }
        level = value
        let item = DisplayBrightnessSystemBannerContent.displayBrightness(
            displayName: nil, value: value, range: 0...1, isEnabled: true, duration: nil,
            targetDisplayID: target, onValueChanged: dragHandler
        )
        guard present(item) else { exit(1) }
    }

    private func scroll(_ delta: Double) {
        guard activity == .idle || activity == .holding, let level, let display else { return }
        let next = min(1, max(0, level + delta))
        update(next, on: display)
        scheduleDismissal()
        onChange(next)
    }

    // Resolve the private framework’s resilient protocol conformance at runtime.
    @inline(never) private func present(_ item: Any) -> Bool {
        guard let content = item as? any SystemBannerContent else { return false }
        return presenter.present(content)
    }

    private func dragged(_ value: Double) {
        guard activity != .dismissing, (0...1).contains(value) else { return }
        // Only the agent knows whether an unchanged value must rejoin a split desk.
        level = value
        if activity == .idle { scheduleDismissal() }
        onChange(value)
    }

    func presenter(_ presenter: SystemBannerPresenter, stayVisibleFor reasons: [SystemBannerKeepAliveReason]) {
        guard presenter === self.presenter, activity != .dismissing else { return }
        let wasIdle = activity == .idle
        let dragging = reasons.contains {
            if case .interacting = $0 { return true }
            return false
        }
        activity = dragging ? .drag : reasons.isEmpty ? .idle : .holding
        if wasIdle || activity == .idle { scheduleDismissal() }
    }

    private func scheduleDismissal() {
        if activity != .idle {
            timeout?.invalidate()
            timeout = nil
        } else if let timeout {
            timeout.fireDate = Date(timeIntervalSinceNow: 3)
        } else {
            let timer = Timer(timeInterval: 3, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.dismiss() }
            }
            timeout = timer
            RunLoop.main.add(timer, forMode: .common)
        }
    }

    private func dismiss() {
        timeout = nil
        activity = .dismissing
        if !presenter.dismiss(animated: true, completion: { exit(0) }) { exit(0) }
    }

    func presenterDidDismissSystemBanner(_ presenter: SystemBannerPresenter, transitioning: Bool) {
        if presenter === self.presenter, !transitioning, panel.isVisible {
            panel.orderOut(nil)
            exit(0)
        }
    }
}
