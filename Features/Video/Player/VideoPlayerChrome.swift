//
//  VideoPlayerChrome.swift
//  Hoshi Reader
//
//  Brought over from Hoshi Video.
//  SPDX-License-Identifier: GPL-3.0-or-later
//

import SwiftUI
import UIKit
import ViewerCore

private struct CloseVideoPlayerKey: EnvironmentKey { static let defaultValue: () -> Void = {} }
extension EnvironmentValues {
    /// Closes the presented player. The player is a full-screen cover whose item the library owns.
    var closeVideoPlayer: () -> Void {
        get { self[CloseVideoPlayerKey.self] }
        set { self[CloseVideoPlayerKey.self] = newValue }
    }
}

enum VideoPlayerChrome {
    static let iconSize: CGFloat = 44

    @MainActor static func idleDisabled(_ disabled: Bool) {
        // Share the idle timer with reading and transcription so pausing video never dims under them.
        ScreenAwake.set(.video, disabled)
    }
}

/// Compact phones stay upright except while a video is playing. iPads and expanded foldable
/// displays (such as an unfolded iPhone Duo, which reports `.phone` idiom with `.regular`
/// horizontal and vertical size classes) rotate freely across the entire app.
@MainActor enum VideoOrientation {
    /// A replacement player can appear before the one it replaces disappears, so this counts.
    private static var players = 0

    /// Returns whether `window` is on a large canvas (iPad or unfolded iPhone Duo) that should
    /// rotate freely outside video playback.
    static func allowsFreeRotation(for window: UIWindow?) -> Bool {
        guard UIDevice.current.userInterfaceIdiom == .phone else { return true }
        guard let window else { return false }
        let traits = window.traitCollection
        if traits.horizontalSizeClass != .unspecified && traits.verticalSizeClass != .unspecified {
            return traits.horizontalSizeClass == .regular && traits.verticalSizeClass == .regular
        }
        return min(window.bounds.width, window.bounds.height) >= 600
    }

    /// What the app delegate tells UIKit this window may turn to.
    static func allowed(for window: UIWindow?) -> UIInterfaceOrientationMask {
        guard UIDevice.current.userInterfaceIdiom == .phone else { return .all }
        if allowsFreeRotation(for: window) { return .allButUpsideDown }
        return players > 0 ? .allButUpsideDown : .portrait
    }

    static func playerAppeared() { players += 1; if players == 1 { apply() } }
    static func playerDisappeared() { players = max(0, players - 1); if players == 0 { apply() } }
    /// Called when the root window's size classes change (e.g. folding/unfolding iPhone Duo).
    static func traitsChanged() { apply() }

    private static func apply() {
        guard UIDevice.current.userInterfaceIdiom == .phone else { return }
        for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
            for window in scene.windows {
                var controller = window.rootViewController
                while let current = controller {
                    current.setNeedsUpdateOfSupportedInterfaceOrientations()
                    controller = current.presentedViewController
                }
            }
            // Leaving the player sideways puts a compact phone upright again, but leaves an
            // unfolded Duo in whatever orientation the user is holding it.
            let keyWindow = scene.keyWindow ?? scene.windows.first
            if players == 0 && !allowsFreeRotation(for: keyWindow) {
                scene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait)) { _ in }
            }
        }
    }
}

/// Player key commands take priority over focus navigation, but never over editing or an open
/// panel. The player enables this only while those are closed.
struct VideoPlayerKeyCommands: UIViewRepresentable {
    let enabled: Bool
    let seek: (Int) -> Void
    let previousSubtitle: () -> Void
    func makeUIView(context: Context) -> KeyView { KeyView() }
    func updateUIView(_ view: KeyView, context: Context) {
        view.seek = seek
        view.previousSubtitle = previousSubtitle
        view.enabled = enabled
        view.updateFocus()
    }
    static func dismantleUIView(_ view: KeyView, coordinator: ()) {
        view.enabled = false; view.seek = nil; view.previousSubtitle = nil; view.resignFirstResponder()
    }
    final class KeyView: UIView {
        var enabled = false
        var seek: ((Int) -> Void)?
        var previousSubtitle: (() -> Void)?
        override var canBecomeFirstResponder: Bool { enabled }
        override func didMoveToWindow() { super.didMoveToWindow(); updateFocus() }
        func updateFocus() {
            if enabled {
                if !isFirstResponder, window?.isKeyWindow == true, !menuIsActive { becomeFirstResponder() }
            } else if isFirstResponder {
                resignFirstResponder()
            }
        }
        private var menuIsActive: Bool {
            // SwiftUI's native menus do not set the player's sheet bindings. UIKit's
            // button isHeld flag explicitly reports that its menu is being presented.
            func containsMenu(_ view: UIView) -> Bool {
                (view as? UIButton)?.isHeld == true || view.subviews.contains(where: containsMenu)
            }
            return window.map(containsMenu) ?? false
        }
        override var keyCommands: [UIKeyCommand]? {
            guard enabled, window?.isKeyWindow == true, !menuIsActive else { return nil }
            return [UIKeyCommand.inputLeftArrow, UIKeyCommand.inputRightArrow, "b"].map { input in
                let command = UIKeyCommand(input: input, modifierFlags: [], action: #selector(playerKey(_:)))
                command.wantsPriorityOverSystemBehavior = true
                command.allowsAutomaticMirroring = false
                return command
            }
        }
        @objc private func playerKey(_ command: UIKeyCommand) {
            guard enabled, window?.isKeyWindow == true, !menuIsActive else { return }
            switch command.input {
            case "b": previousSubtitle?()
            case UIKeyCommand.inputLeftArrow: seek?(-1)
            case UIKeyCommand.inputRightArrow: seek?(1)
            default: break
            }
        }
    }
}

extension View {
    /// Keeps player controls comfortable to tap, including the empty space around their label.
    func videoTouchTarget() -> some View {
        frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
    }

    /// SwiftUI may appear the replacement before disappearing the previous view. Opening owns
    /// replacement and teardown; a stale disappearance must not close the newly opened session.
    func videoPlayerSession<ID: Hashable>(id: ID, currentID: @escaping () -> ID?, open: @escaping () -> Void, close: @escaping () -> Void) -> some View {
        // SwiftUI onAppear can run while a cover is still being presented (or its presentation
        // is rejected by another controller). Start VLC only after UIKit displays the player.
        background(VideoPlayerAppearanceObserver(open: { if currentID() != id { open() } }).id(id).frame(width: 0, height: 0))
            .onDisappear { if currentID() == id { close() } }
    }

    func videoPlayerPresentation<Item: Identifiable, Content: View>(item: Binding<Item?>, @ViewBuilder content: @escaping (Item) -> Content) -> some View {
        fullScreenCover(item: item) { value in
            content(value).id(value.id).environment(\.closeVideoPlayer, { item.wrappedValue = nil })
                .onAppear { VideoOrientation.playerAppeared() }
                .onDisappear { VideoOrientation.playerDisappeared() }
        }
    }
}

private struct VideoPlayerAppearanceObserver: UIViewControllerRepresentable {
    let open: () -> Void
    func makeUIViewController(context: Context) -> Observer { Observer(open: open) }
    func updateUIViewController(_ controller: Observer, context: Context) { controller.open = open }

    final class Observer: UIViewController {
        var open: () -> Void
        init(open: @escaping () -> Void) { self.open = open; super.init(nibName: nil, bundle: nil) }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            Diagnostics.record("player.uikit_did_appear", ["in_window": .flag(view.window != nil)])
            open()
        }
        override func viewDidDisappear(_ animated: Bool) {
            super.viewDidDisappear(animated)
            Diagnostics.record("player.uikit_did_disappear")
        }
    }
}
