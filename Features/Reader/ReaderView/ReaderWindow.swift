//
//  ReaderWindow.swift
//  Hoshi Reader
//
//  Copyright © 2026 Manhhao.
//  SPDX-License-Identifier: GPL-3.0-or-later
//

import SwiftUI

private struct DismissReaderKey: EnvironmentKey {
    static let defaultValue: (() -> Void)? = nil
}

/// A full-screen reading mode hides its presenting view without ending the reader session.
/// Cleanup belongs to the containing window, including when it closes with a mode still open.
@MainActor final class ReaderWindowLifetime {
    var onDismiss: (() -> Void)?
    private(set) var isClosed = false
    func close() {
        guard !isClosed else { return }
        isClosed = true
        let action = onDismiss
        onDismiss = nil
        action?()
    }
}

private struct ReaderWindowLifetimeKey: EnvironmentKey {
    static let defaultValue: ReaderWindowLifetime? = nil
}

extension EnvironmentValues {
    var dismissReader: (() -> Void)? {
        get { self[DismissReaderKey.self] }
        set { self[DismissReaderKey.self] = newValue }
    }
    var readerWindowLifetime: ReaderWindowLifetime? {
        get { self[ReaderWindowLifetimeKey.self] }
        set { self[ReaderWindowLifetimeKey.self] = newValue }
    }
}

/// Reports when the reader's controller is gone, however that came about.
private final class ReaderHostingController: UIHostingController<AnyView> {
    var onEnd: (() -> Void)?
    isolated deinit { onEnd?() }
}

@Observable @MainActor
final class ReaderWindow {
    @ObservationIgnored private weak var hostController: UIViewController?
    private var isDismissing = false
    private var pendingPresentation: (() -> Void)?
    private(set) var lifetime: ReaderWindowLifetime?
    var isPresenting: Bool { lifetime != nil || isDismissing }
    
    func present<Content: View>(@ViewBuilder content: () -> Content, onDismiss: @escaping () -> Void) {
        if isDismissing {
            let builtView = AnyView(content())
            pendingPresentation = { [weak self] in
                self?.present(content: { builtView }, onDismiss: onDismiss)
            }
            return
        }
        guard hostController == nil,
              let presenter = topPresenter() else { return }
        
        // The shelf section that owns this window can leave the screen while its reader is open:
        // its last book was finished, moved or removed by a sync. The reader must still be able
        // to close, so its own back action keeps the window alive. Nothing here retains that
        // action in return; the host is held weakly.
        let dismiss: () -> Void = { self.dismiss(onDismiss: onDismiss) }
        let lifetime = ReaderWindowLifetime()
        self.lifetime = lifetime
        let host = ReaderHostingController(rootView: AnyView(content()
            .environment(\.openURL, OpenURLAction { _ in .discarded })
            .environment(\.dismissReader, dismiss)
            .environment(\.readerWindowLifetime, lifetime)))
        host.modalPresentationStyle = .overFullScreen
        host.modalPresentationCapturesStatusBarAppearance = true
        host.view.alpha = 0
        // UIKit refuses to present over a sheet that is still closing, and nobody then dismisses
        // this reader. It must not count as open, or Open In files wait for it forever.
        host.onEnd = { [weak self, weak lifetime] in
            guard let self, let lifetime, self.lifetime === lifetime else { return }
            ScreenAwake.readerClosed()
            lifetime.close()
            self.lifetime = nil
        }
        self.hostController = host
        ScreenAwake.readerOpened()
        
        presenter.present(host, animated: false) {
            UIView.animate(withDuration: 0.2, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction, .curveEaseOut]) {
                host.view.alpha = 1
            }
        }
    }
    
    func dismiss(onDismiss: (() -> Void)? = nil) {
        pendingPresentation = nil
        guard let host = hostController, !isDismissing else { return }
        isDismissing = true
        self.hostController = nil
        ScreenAwake.readerClosed()
        lifetime?.close()
        lifetime = nil
        UIView.animate(withDuration: 0.18, delay: 0, options: [.beginFromCurrentState, .curveEaseIn]) {
            host.view.alpha = 0
        } completion: { [weak self] _ in
            // Dismiss the whole reader stack even if the host is presenting sentence mode.
            (host.presentingViewController ?? host).dismiss(animated: false) {
                WebViewPreloader.shared.warmup()
                onDismiss?()
                guard let self else { return }
                self.isDismissing = false
                if let pending = self.pendingPresentation {
                    self.pendingPresentation = nil
                    pending()
                }
            }
        }
    }
    
    private func topPresenter() -> UIViewController? {
        guard let root = UIApplication.activeKeyWindow?.rootViewController else { return nil }
        var top = root
        while let presented = top.presentedViewController {
            top = presented
        }
        return top
    }
}
