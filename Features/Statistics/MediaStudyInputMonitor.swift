// SPDX-License-Identifier: GPL-3.0-or-later

#if os(iOS)
import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass

/// Reports every touch and hardware key press in the window, including inside the dictionary
/// popup's web view and presented sheets, so an idle paused player can stop counting study
/// time. The recognizer fails immediately and never cancels, delays, or prevents anything, so
/// controls, scrolling, and text selection behave exactly as before.
final class MediaStudyInputRecognizer: UIGestureRecognizer, UIGestureRecognizerDelegate {
    var onInput: (String) -> Void
    init(onInput: @escaping (String) -> Void) {
        self.onInput = onInput
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false; delaysTouchesBegan = false; delaysTouchesEnded = false
        delegate = self
    }
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) { onInput("touch"); state = .failed }
    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent) { onInput("key"); state = .failed }
    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
}

/// Invisible view that attaches one `MediaStudyInputRecognizer` to whichever window hosts it.
struct MediaStudyInputMonitor: UIViewRepresentable {
    let onInput: (String) -> Void
    func makeUIView(context: Context) -> HostView { HostView(onInput: onInput) }
    func updateUIView(_ view: HostView, context: Context) { view.onInput = onInput }
    final class HostView: UIView {
        var onInput: (String) -> Void
        private var recognizer: MediaStudyInputRecognizer?
        init(onInput: @escaping (String) -> Void) {
            self.onInput = onInput
            super.init(frame: .zero)
            isUserInteractionEnabled = false; backgroundColor = .clear
        }
        @available(*, unavailable) required init?(coder: NSCoder) { nil }
        override func didMoveToWindow() {
            super.didMoveToWindow()
            if let recognizer { recognizer.view?.removeGestureRecognizer(recognizer); self.recognizer = nil }
            guard let window else { return }
            let recognizer = MediaStudyInputRecognizer { [weak self] in self?.onInput($0) }
            window.addGestureRecognizer(recognizer)
            self.recognizer = recognizer
        }
    }
}
#endif
