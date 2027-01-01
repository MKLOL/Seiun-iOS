// SPDX-License-Identifier: GPL-3.0-or-later

import MessageUI
import PhotosUI
import SwiftUI
import UIKit
import ViewerCore
import VLCKit

/// SwiftUI owns the window and scene classes. Let UIKit handle motion first, including
/// Shake to Undo. Never request first responder or poll motion sensors while reading.
extension UIWindow {
    open override func motionEnded(_ motion: UIEvent.EventSubtype, with event: UIEvent?) {
        super.motionEnded(motion, with: event)
        guard motion == .motionShake, isKeyWindow, windowScene?.activationState == .foregroundActive else { return }
        BugReportShortcut.shared.offer(in: self)
    }
}

@MainActor
final class BugReportShortcut {
    static let shared = BugReportShortcut()
    private weak var shortcut: UIView?
    private var timeout: Task<Void, Never>?
    private var pending = false

    func start() {
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(screenshotTaken), name: UIApplication.userDidTakeScreenshotNotification, object: nil)
        center.addObserver(self, selector: #selector(resigningActive), name: UIApplication.willResignActiveNotification, object: nil)
        center.addObserver(self, selector: #selector(becameActive), name: UIApplication.didBecomeActiveNotification, object: nil)
        center.addObserver(self, selector: #selector(hide), name: UIApplication.didEnterBackgroundNotification, object: nil)
    }

    @objc private func screenshotTaken() {
        // The system screenshot editor may briefly deactivate Seiun. The notification
        // contains no image, and we don't read the photo library in response to it.
        guard let window = UIApplication.activeKeyWindow else { return }
        if window.windowScene?.activationState == .foregroundInactive { pending = true }
        else if window.windowScene?.activationState == .foregroundActive { offer(in: window) }
    }

    @objc private func resigningActive() {
        // Give the user the full timeout when returning from the screenshot editor.
        guard shortcut?.superview != nil else { return }
        hide()
        pending = true
    }

    @objc private func becameActive() {
        if pending, let window = UIApplication.activeKeyWindow { offer(in: window) }
    }

    @objc func hide() {
        pending = false
        timeout?.cancel()
        timeout = nil
        shortcut?.removeFromSuperview()
        shortcut = nil
    }

    func offer(in window: UIWindow) {
        hide()
        guard BugReportPresenter.shared.canPresent(in: window) else { return }
        let action = UIButton(type: .system, primaryAction: UIAction { [weak self, weak window] _ in
            self?.hide()
            guard let window else { return }
            BugReportPresenter.shared.present(in: window)
        })
        action.accessibilityIdentifier = "bug-report-shortcut"
        var style = UIButton.Configuration.filled()
        style.title = "Report a Bug"
        style.image = UIImage(systemName: "ladybug")
        style.cornerStyle = .capsule
        style.imagePadding = 8
        style.baseBackgroundColor = .label
        style.baseForegroundColor = .systemBackground
        action.configuration = style
        action.translatesAutoresizingMaskIntoConstraints = false
        window.addSubview(action)
        let safe = window.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            action.centerXAnchor.constraint(equalTo: safe.centerXAnchor),
            action.topAnchor.constraint(equalTo: safe.topAnchor, constant: 8),
            action.widthAnchor.constraint(lessThanOrEqualTo: safe.widthAnchor, constant: -20),
            action.heightAnchor.constraint(greaterThanOrEqualToConstant: 44)
        ])
        shortcut = action
        UIAccessibility.post(notification: .announcement, argument: "Report a Bug button available")
        timeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(UIAccessibility.isVoiceOverRunning ? 20 : 8))
            guard !Task.isCancelled else { return }
            self?.hide()
        }
    }
}

struct BugReportMenuButton: View {
    let area: BugReportDraft.Area

    var body: some View {
        Button("Report a Bug", systemImage: "ladybug") {
            guard let window = UIApplication.activeKeyWindow else { return }
            BugReportPresenter.shared.present(in: window, area: area)
        }
        .accessibilityIdentifier("report-bug-\(area.rawValue)")
    }
}

/// Draw just the presenting app view, behind the report, when the user explicitly asks.
/// Do not fall back to capturing the whole window, which includes the report itself.
final class BugReportSource {
    private weak var view: UIView?
    private weak var playback: VideoPlaybackController?
    private weak var surface: VLCVideoContainer?
    private let session: UUID?

    init(_ view: UIView, playback: VideoPlaybackController = .shared) {
        self.view = view
        // Bind only to this presenter. Opening the form does not request a frame.
        if playback.hasVideo, let surface = playback.player.drawable as? VLCVideoContainer,
           surface.isDescendant(of: view) {
            self.playback = playback
            self.surface = surface
            session = playback.playbackSessionID
        } else {
            session = nil
        }
    }

    func capture() async -> Data? {
        guard let view, let window = view.window, !(view is UIWindow) else { return nil }
        func allowed() -> Bool {
            !Task.isCancelled && view.window === window && !view.isHidden && view.alpha > 0 &&
                window.windowScene?.activationState == .foregroundActive &&
                !view.bounds.isEmpty && !hasSecureInput(in: view)
        }
        guard allowed() else { return nil }
        var replacement: CALayer?
        defer { replacement?.removeFromSuperlayer() }
        if let session {
            guard let playback, let surface else { return nil }
            let frame = VideoFrameSource(playback)
            let crop = playback.crop, zoom = playback.zoom, geometry = playback.geometry
            func current() -> Bool {
                session == playback.playbackSessionID && frame.current(playback) &&
                    playback.player.drawable as? UIView === surface && surface.isDescendant(of: view) &&
                    surface.window === window && !surface.isHidden && !surface.bounds.isEmpty &&
                    crop == playback.crop && zoom == playback.zoom && geometry == playback.geometry
            }
            guard current(), let bytes = await frame.capture(playback), current(), allowed(),
                  let image = UIImage(data: bytes)?.cgImage else { return nil }
            // UIKit omits the hardware video plane. Reinsert the paused, upright Anki
            // frame at that plane only, below SwiftUI's captions, dictionary and chrome.
            // The image already has the saved crop and pixel aspect correction baked in.
            let plane = CALayer()
            plane.frame = surface.bounds
            plane.transform = CATransform3DInvert(surface.layer.sublayerTransform)
            let picture = CALayer()
            picture.contents = image
            picture.frame = crop.zoomed(zoom).rect(in: surface.bounds.size)
            picture.contentsRect = PictureCrop.full.zoomed(zoom).rect(in: CGSize(width: 1, height: 1))
            plane.addSublayer(picture)
            surface.layer.addSublayer(plane)
            replacement = plane
        }
        let format = UIGraphicsImageRendererFormat()
        format.scale = min(window.screen.scale, 2560 / max(view.bounds.width, view.bounds.height))
        format.opaque = true
        var complete = false
        let data = UIGraphicsImageRenderer(bounds: view.bounds, format: format).jpegData(withCompressionQuality: 0.94) { _ in
            complete = view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)
        }
        return complete ? data : nil
    }

    private func hasSecureInput(in view: UIView) -> Bool {
        if view.isHidden || view.alpha == 0 { return false }
        if let input = view as? UITextField, input.isSecureTextEntry { return true }
        if let input = view as? UITextView, input.isSecureTextEntry { return true }
        return view.subviews.contains { hasSecureInput(in: $0) }
    }
}

private final class BugReportHostingController: UIHostingController<AnyView> {
    var onEnd: (() -> Void)?

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed || presentingViewController == nil { onEnd?() }
    }

    isolated deinit { onEnd?() }
}

@Observable
final class BugReportPresenter {
    static let shared = BugReportPresenter()
    @ObservationIgnored weak var userConfig: UserConfig?
    private var presentationID: UUID?
    var presented: Bool { presentationID != nil }
    var inSettings = false
    @ObservationIgnored private weak var host: UIViewController?

    private func top(in window: UIWindow) -> UIViewController? {
        var top = window.rootViewController
        while let next = top?.presentedViewController { top = next }
        return top
    }

    func canPresent(in window: UIWindow) -> Bool {
        guard !presented, !inSettings, let top = top(in: window), top.viewIfLoaded?.window === window,
              !top.isBeingDismissed, !top.isBeingPresented, !(top is UIAlertController),
              !(top is MFMailComposeViewController), !(top is PHPickerViewController),
              !(top is UIActivityViewController), !(top is UIDocumentPickerViewController) else { return false }
        return true
    }

    func present(in window: UIWindow, area: BugReportDraft.Area = .general) {
        guard canPresent(in: window), let top = top(in: window) else { return }
        BugReportShortcut.shared.hide()
        let source = BugReportSource(top.view)
        let id = UUID()
        let controller = BugReportHostingController(rootView: AnyView(NavigationStack {
            BugReportView(area: area, source: source)
        }.preferredColorScheme(userConfig?.appColorScheme)))
        controller.onEnd = { [weak self] in self?.finish(id) }
        // Keep the reader/player mounted. A full-screen replacement can end a session.
        controller.modalPresentationStyle = .overFullScreen
        host = controller
        presentationID = id
        top.present(controller, animated: true)
    }

    func close() {
        guard let id = presentationID else { return }
        guard let host else { return finish(id) }
        host.dismiss(animated: true) { [weak self] in self?.finish(id) }
    }

    private func finish(_ id: UUID) {
        guard presentationID == id else { return }
        presentationID = nil
        host = nil
    }
}
