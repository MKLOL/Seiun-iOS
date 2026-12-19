//
//  CustomSearchField.swift
//  Hoshi Reader
//
//  Copyright © 2026 Manhhao.
//  SPDX-License-Identifier: GPL-3.0-or-later
//

import UIKit
import SwiftUI

class SearchField: UITextField {
    var targetLanguage: String?
    var onTransitionComplete: (() -> Void)?
    
    override var intrinsicContentSize: CGSize {
        let size = super.intrinsicContentSize
        return CGSize(width: UIView.noIntrinsicMetric, height: size.height)
    }
    
    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil else { return }
        let transitionCoordinator = self.parentViewController?.transitionCoordinator
        if let transitionCoordinator {
            transitionCoordinator.animate(alongsideTransition: nil) { _ in
                self.onTransitionComplete?()
            }
        } else {
            self.onTransitionComplete?()
        }
    }
    
    override var textInputMode: UITextInputMode? {
        guard let targetLanguage else {
            return super.textInputMode
        }
        
        for inputMode in UITextInputMode.activeInputModes {
            if let lang = inputMode.primaryLanguage, lang.hasPrefix(targetLanguage) {
                return inputMode
            }
        }
        
        return super.textInputMode
    }
}

struct CustomSearchField: UIViewRepresentable {
    @Binding var searchText: String
    @Binding var isFocused: Bool
    let onSubmit: () -> Void
    
    func makeUIView(context: Context) -> UITextField {
        let searchField = SearchField()
        searchField.text = searchText
        searchField.targetLanguage = "ja"
        searchField.autocapitalizationType = .none
        searchField.autocorrectionType = .no
        searchField.returnKeyType = .search
        searchField.setContentHuggingPriority(.defaultHigh, for: .vertical)
        searchField.delegate = context.coordinator
        searchField.addTarget(context.coordinator, action: #selector(Coordinator.editingChanged(_:)), for: .editingChanged)
        searchField.onTransitionComplete = { [weak searchField] in
            if context.coordinator.isFocused, let searchField, !searchField.isFirstResponder {
                searchField.becomeFirstResponder()
                if !(searchField.text?.isEmpty ?? true) {
                    searchField.selectAll(nil)
                }
            }
        }
        return searchField
    }
    
    func updateUIView(_ uiView: UITextField, context: Context) {
        let wasFocused = context.coordinator.lastAppliedFocus
        context.coordinator.updateSelf(searchText: $searchText, isFocused: $isFocused)
        
        if uiView.markedTextRange == nil && uiView.text != searchText {
            uiView.text = searchText
        }
        
        if uiView.window != nil {
            if isFocused && !wasFocused {
                if !uiView.isFirstResponder {
                    uiView.becomeFirstResponder()
                }
                if !(uiView.text?.isEmpty ?? true) {
                    uiView.selectAll(nil)
                }
            } else if !isFocused && uiView.isFirstResponder {
                uiView.resignFirstResponder()
            }
            context.coordinator.lastAppliedFocus = isFocused
        }
    }
    
    func makeCoordinator() -> Coordinator {
        Coordinator(searchText: $searchText, isFocused: $isFocused, onSubmit: onSubmit)
    }
    
    class Coordinator: NSObject, UITextFieldDelegate {
        @Binding var searchText: String
        @Binding var isFocused: Bool
        let onSubmit: () -> Void
        var lastAppliedFocus = false
        private var shouldSubmit = false
        
        @objc func editingChanged(_ textField: UITextField) {
            guard textField.markedTextRange == nil else { return }
            let updated = textField.text ?? ""
            if searchText != updated {
                searchText = updated
            }
        }
        
        func textFieldDidBeginEditing(_ textField: UITextField) {
            lastAppliedFocus = true
            if !isFocused {
                isFocused = true
            }
        }
        
        func textFieldShouldReturn(_ textField: UITextField) -> Bool {
            shouldSubmit = true
            textField.resignFirstResponder()
            lastAppliedFocus = false
            isFocused = false
            return true
        }
        
        func textFieldDidEndEditing(_ textField: UITextField) {
            searchText = textField.text ?? ""
            lastAppliedFocus = false
            isFocused = false
            if shouldSubmit {
                shouldSubmit = false
                onSubmit()
            }
        }
        
        init(searchText: Binding<String>, isFocused: Binding<Bool>, onSubmit: @escaping () -> Void) {
            self._searchText = searchText
            self._isFocused = isFocused
            self.onSubmit = onSubmit
        }
        
        func updateSelf(searchText: Binding<String>, isFocused: Binding<Bool>) {
            self._searchText = searchText
            self._isFocused = isFocused
        }
    }
}

extension UIView {
    var parentViewController: UIViewController? {
        var responder: UIResponder? = self
        while let r = responder {
            if let vc = responder as? UIViewController {
                return vc
            }
            responder = r.next
        }
        return nil
    }
}
