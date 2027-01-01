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

nonisolated enum VideoPlayerChrome {
    static let iconSize: CGFloat = 44
    static let expandedControlTop: CGFloat = 8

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
    /// Tracks whether we previously locked a compact scene to portrait so we can release that
    /// preference cleanly when unfolding onto a wide display or opening a video player.
    private static var lockedScenes: Set<ObjectIdentifier> = []

    /// Returns whether `scene` (or `window`) is on a large canvas (iPad or unfolded iPhone Duo)
    /// that should rotate freely outside video playback.
    static func allowsFreeRotation(for window: UIWindow?) -> Bool {
        guard UIDevice.current.userInterfaceIdiom == .phone else { return true }
        let targetWindow = window ?? UIApplication.activeKeyWindow
        if let scene = targetWindow?.windowScene ?? UIApplication.activeWindowScene {
            return allowsFreeRotation(for: scene, window: targetWindow)
        }
        if let targetWindow {
            let size = targetWindow.bounds.size
            if size.width > 0 && size.height > 0 {
                return min(size.width, size.height) >= 600
            }
            let traits = targetWindow.traitCollection
            if traits.horizontalSizeClass == .regular && traits.verticalSizeClass == .regular {
                return true
            }
        }
        return false
    }

    static func allowsFreeRotation(for scene: UIWindowScene, window: UIWindow? = nil) -> Bool {
        guard UIDevice.current.userInterfaceIdiom == .phone else { return true }
        if #available(iOS 26.0, *) {
            let effective = scene.effectiveGeometry.coordinateSpace.bounds.size
            if effective.width > 0 && effective.height > 0 {
                return min(effective.width, effective.height) >= 600
            }
        }
        if let target = window ?? scene.keyWindow ?? scene.windows.first {
            let size = target.bounds.size
            if size.width > 0 && size.height > 0 {
                return min(size.width, size.height) >= 600
            }
            let traits = target.traitCollection
            if traits.horizontalSizeClass == .regular && traits.verticalSizeClass == .regular {
                return true
            }
        }
        let screenSize = scene.screen.bounds.size
        if screenSize.width > 0 && screenSize.height > 0 {
            return min(screenSize.width, screenSize.height) >= 600
        }
        return false
    }

    /// What the app / scene delegate tells UIKit this window may turn to.
    static func allowed(for window: UIWindow?) -> UIInterfaceOrientationMask {
        guard UIDevice.current.userInterfaceIdiom == .phone else { return .all }
        if allowsFreeRotation(for: window) { return .allButUpsideDown }
        return players > 0 ? .allButUpsideDown : .portrait
    }

    static func allowed(for scene: UIWindowScene) -> UIInterfaceOrientationMask {
        guard UIDevice.current.userInterfaceIdiom == .phone else { return .all }
        if allowsFreeRotation(for: scene) { return .allButUpsideDown }
        return players > 0 ? .allButUpsideDown : .portrait
    }

    static func playerAppeared() { players += 1; if players == 1 { apply() } }
    static func playerDisappeared() { players = max(0, players - 1); if players == 0 { apply() } }
    /// Called when the root window's size classes or scene geometry change (e.g. folding/unfolding iPhone Duo).
    static func traitsChanged() { apply() }

    private static func apply() {
        guard UIDevice.current.userInterfaceIdiom == .phone else { return }
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let liveIDs = Set(scenes.map(ObjectIdentifier.init))
        lockedScenes.formIntersection(liveIDs)
        for scene in scenes {
            for window in scene.windows {
                var controller = window.rootViewController
                while let current = controller {
                    current.setNeedsUpdateOfSupportedInterfaceOrientations()
                    controller = current.presentedViewController
                }
            }
            let sceneID = ObjectIdentifier(scene)
            let free = players > 0 || allowsFreeRotation(for: scene)
            if !free {
                // Leaving the player sideways (or folding Duo while sideways) puts a compact
                // phone upright again, without setting a sticky portrait preference when already upright.
                if scene.effectiveGeometry.interfaceOrientation.isLandscape {
                    lockedScenes.insert(sceneID)
                    scene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait)) { _ in }
                }
            } else if lockedScenes.remove(sceneID) != nil {
                // Release any prior portrait geometry preference so an unfolded Duo or video player
                // rotates freely with the device.
                scene.requestGeometryUpdate(.iOS(interfaceOrientations: [])) { _ in }
            }
        }
    }
}

/// Player key commands take priority over focus navigation, but never over editing or an open
/// panel. The player enables this only while those are closed.
struct VideoPlayerKeyCommands: UIViewRepresentable {
    struct PlayerActions {
        let toggle: () -> Void
        let translate: () -> Void
        let step: (Int) -> Void
        let dismissLookup: (() -> Void)?
    }
    let enabled: Bool
    let seek: (Int) -> Void
    let previousSubtitle: () -> Void
    var player: PlayerActions? = nil
    var translationClose: (() -> Void)? = nil
    var translationPlay: (() -> Void)? = nil
    #if SEIUN_MAC_BUILD
    var windowStep: ((Int) -> Void)? = nil
    var windowTransport = true
    #endif
    func makeUIView(context: Context) -> KeyView { KeyView() }
    func updateUIView(_ view: KeyView, context: Context) {
        view.seek = seek
        view.previousSubtitle = previousSubtitle
        view.player = player
        view.translationClose = translationClose
        view.translationPlay = translationPlay
        #if SEIUN_MAC_BUILD
        view.windowStep = windowStep
        view.windowTransport = windowTransport
        #endif
        view.enabled = enabled
        view.updateFocus()
    }
    static func dismantleUIView(_ view: KeyView, coordinator: ()) {
        view.enabled = false; view.seek = nil; view.previousSubtitle = nil; view.resignFirstResponder()
        #if SEIUN_MAC_BUILD
        view.windowStep = nil
        #endif
        view.player = nil; view.translationClose = nil; view.translationPlay = nil
    }
    final class KeyView: UIView {
        var enabled = false
        var seek: ((Int) -> Void)?
        var previousSubtitle: (() -> Void)?
        var player: PlayerActions?
        var translationClose: (() -> Void)?
        var translationPlay: (() -> Void)?
        #if SEIUN_MAC_BUILD
        var windowStep: ((Int) -> Void)?
        var windowTransport = true
        #endif
        @objc private func didBecomeKey(_ note: Notification) { updateFocus() }
        override var canBecomeFirstResponder: Bool { enabled }
        override func didMoveToWindow() {
            super.didMoveToWindow()
            // A paused movie may not redraw when an iPad window becomes key again.
            let center = NotificationCenter.default
            center.removeObserver(self, name: UIWindow.didBecomeKeyNotification, object: nil)
            if let window {
                center.addObserver(self, selector: #selector(didBecomeKey(_:)),
                                   name: UIWindow.didBecomeKeyNotification, object: window)
            }
            updateFocus()
        }
        func updateFocus() {
            if enabled {
                guard !isFirstResponder, let window, window.isKeyWindow, !menuIsActive else { return }
                // Leave text input and explicit text selections in control on all devices.
                func editing(_ view: UIView) -> Bool {
                    if view is VideoCaptionWebView { return false }
                    if view.isFirstResponder, let text = view as? UITextView {
                        return text.isEditable || text.selectedRange.length > 0
                    }
                    if view.isFirstResponder, view is UITextInput { return true }
                    return view.subviews.contains(where: editing)
                }
                guard !editing(window) else { return }
                becomeFirstResponder()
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
        private var inputs: [String] {
            guard translationClose != nil else {
                // The detached study window has its own Space binding.
                var keys = [UIKeyCommand.inputLeftArrow, UIKeyCommand.inputRightArrow, "b"]
                guard let player else { return keys }
                if player.dismissLookup != nil { return ["x", " ", UIKeyCommand.inputEscape] }
                keys += ["x", " ", UIKeyCommand.inputUpArrow, UIKeyCommand.inputDownArrow]
                return keys
            }
            var inputs = [UIKeyCommand.inputUpArrow, UIKeyCommand.inputDownArrow, "x", "\r", "\n", "\u{3}", " ", UIKeyCommand.inputEscape]
            #if SEIUN_MAC_BUILD
            if windowStep != nil {
                // Space belongs to the window's native play/pause button.
                inputs.removeAll { $0 == " " }
                if windowTransport {
                    inputs += [UIKeyCommand.inputLeftArrow, UIKeyCommand.inputRightArrow, "b"]
                } else {
                    inputs.removeAll { ["\r", "\n", "\u{3}"].contains($0) }
                }
            }
            #endif
            return inputs
        }
        override var keyCommands: [UIKeyCommand]? {
            guard enabled, window?.isKeyWindow == true, isFirstResponder, !menuIsActive else { return nil }
            return inputs.map { input in
                let command = UIKeyCommand(input: input, modifierFlags: [], action: #selector(playerKey(_:)))
                command.wantsPriorityOverSystemBehavior = true
                command.allowsAutomaticMirroring = false
                return command
            }
        }
        // UIKit can deliver hardware presses directly instead of resolving a command,
        // especially with a non-Latin input source. Keep the same modal routing either way.
        static func hardwareInput(_ key: UIKeyboardHIDUsage, modifiers: UIKeyModifierFlags) -> String? {
            guard modifiers.intersection([.command, .control, .alternate, .shift]).isEmpty else { return nil }
            switch key {
            case .keyboardUpArrow: return UIKeyCommand.inputUpArrow
            case .keyboardDownArrow: return UIKeyCommand.inputDownArrow
            case .keyboardLeftArrow: return UIKeyCommand.inputLeftArrow
            case .keyboardRightArrow: return UIKeyCommand.inputRightArrow
            case .keyboardX: return "x"
            case .keyboardB: return "b"
            case .keyboardSpacebar: return " "
            case .keyboardEscape: return UIKeyCommand.inputEscape
            case .keyboardReturnOrEnter, .keypadEnter: return "\r"
            default: return nil
            }
        }
        override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            for press in presses {
                if let key = press.key, let input = Self.hardwareInput(key.keyCode, modifiers: key.modifierFlags),
                   accepts(input) {
                    performKey(input)
                    return
                }
            }
            super.pressesBegan(presses, with: event)
        }
        private func accepts(_ input: String) -> Bool {
            // UIKit can send a previously registered command after a lookup or modal opens.
            enabled && isFirstResponder && window?.isKeyWindow == true && inputs.contains(input) && !menuIsActive
        }
        @objc private func playerKey(_ command: UIKeyCommand) {
            guard let input = command.input, accepts(input) else { return }
            performKey(input)
        }
        private func performKey(_ input: String) {
            #if SEIUN_MAC_BUILD
            if let windowStep {
                switch input {
                case UIKeyCommand.inputUpArrow: windowStep(-1); return
                case UIKeyCommand.inputDownArrow: windowStep(1); return
                case UIKeyCommand.inputLeftArrow: if windowTransport { seek?(-1) }; return
                case UIKeyCommand.inputRightArrow: if windowTransport { seek?(1) }; return
                case "b": if windowTransport { previousSubtitle?() }; return
                case "\r", "\n", "\u{3}": if windowTransport { translationPlay?() }; return
                default: break
                }
            }
            #endif
            if let translationClose {
                switch input {
                case UIKeyCommand.inputUpArrow: seek?(-1)
                case UIKeyCommand.inputDownArrow: seek?(1)
                case "\r", "\n", "\u{3}": translationPlay?()
                case "x", " ", UIKeyCommand.inputEscape: translationClose()
                default: break
                }
                return
            }
            switch input {
            case "x": player?.translate()
            case " ": player?.toggle()
            case UIKeyCommand.inputEscape: player?.dismissLookup?()
            case UIKeyCommand.inputUpArrow: player?.step(-1)
            case UIKeyCommand.inputDownArrow: player?.step(1)
            case "b": previousSubtitle?()
            case UIKeyCommand.inputLeftArrow: seek?(-1)
            case UIKeyCommand.inputRightArrow: seek?(1)
            default: break
            }
        }
    }
}

extension View {
    /// Keep the edge visible over black letterboxing and the glyph clear on bright footage.
    func videoOverlayControl() -> some View {
        foregroundStyle(.white)
            .background(Color(white: 0.18).opacity(0.84), in: Circle())
            .overlay {
                Circle().strokeBorder(.white.opacity(0.45), lineWidth: 1).allowsHitTesting(false)
            }
            .contentShape(Rectangle())
    }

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
