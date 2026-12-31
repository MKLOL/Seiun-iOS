//
//  CSSEditorView.swift
//  Hoshi Reader
//
//  Copyright © 2026 Manhhao.
//  SPDX-License-Identifier: GPL-3.0-or-later
//

import SwiftUI
import UIKit

struct CSSEditorView: View {
    let dictionaryManager = DictionaryManager.shared
    @Binding var text: String
    @State private var isFocused = false
    
    var body: some View {
        VStack(spacing: 0) {
            toolbar
            CodeTextView(text: $text, isFocused: $isFocused)
        }
    }
    
    @ViewBuilder
    private var toolbar: some View {
        if #available(iOS 26, *) {
            HStack {
                dictionaryMenu
                    .glassEffect(.regular.interactive())
                Spacer()
                if isFocused {
                    Button {
                        isFocused = false
                    } label: {
                        Image(systemName: "keyboard.chevron.compact.down")
                            .font(.system(size: 20))
                            .foregroundStyle(.primary)
                            .frame(width: 44, height: 44)
                            .glassEffect(.regular.interactive())
                    }
                    .accessibilityLabel("Dismiss keyboard")
                    .buttonStyle(.plain)
                }
            }
            .padding(8)
        } else {
            HStack {
                dictionaryMenu
                    .background(.ultraThinMaterial, in: Capsule())
                Spacer()
                if isFocused {
                    Button {
                        isFocused = false
                    } label: {
                        Image(systemName: "keyboard.chevron.compact.down")
                            .font(.system(size: 20))
                            .foregroundStyle(.primary)
                            .frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("Dismiss keyboard")
                    .buttonStyle(.plain)
                }
            }
            .padding(8)
        }
    }
    
    private var dictionaryMenu: some View {
        Menu {
            ForEach(dictionaryManager.termDictionaries) { dict in
                Button(dict.index.title) {
                    text += """
                    [data-dictionary="\(dict.index.title)"] {
                        
                    }
                    
                    """
                }
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "character.book.closed.ja")
                Text("Insert Selector")
            }
            .font(.callout)
            .foregroundStyle(.primary)
            .frame(minHeight: 44)
            .padding(.horizontal, 12)
        }
        .buttonStyle(.plain)
    }
}

/// Native `UITextView` wrapper that disables smart quotes/dashes reliably across all iOS versions
/// (including iOS 27+, where version-pinned SwiftUI introspection no-ops).
private struct CodeTextView: UIViewRepresentable {
    @Binding var text: String
    @Binding var isFocused: Bool

    func makeCoordinator() -> Coordinator { Coordinator(text: $text, isFocused: $isFocused) }

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.font = .monospacedSystemFont(ofSize: UIFont.preferredFont(forTextStyle: .body).pointSize, weight: .regular)
        view.adjustsFontForContentSizeCategory = true
        view.backgroundColor = .clear
        view.autocorrectionType = .no
        view.autocapitalizationType = .none
        view.spellCheckingType = .no
        view.smartQuotesType = .no
        view.smartDashesType = .no
        view.smartInsertDeleteType = .no
        view.textContainerInset = UIEdgeInsets(top: 8, left: 10, bottom: 12, right: 10)
        view.delegate = context.coordinator
        view.text = text
        return view
    }

    func updateUIView(_ uiView: UITextView, context: Context) {
        context.coordinator.text = $text
        context.coordinator.isFocused = $isFocused
        if uiView.markedTextRange == nil && uiView.text != text {
            uiView.text = text
        }
        if !isFocused && uiView.isFirstResponder {
            uiView.resignFirstResponder()
        }
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var text: Binding<String>
        var isFocused: Binding<Bool>

        init(text: Binding<String>, isFocused: Binding<Bool>) {
            self.text = text
            self.isFocused = isFocused
        }

        func textViewDidBeginEditing(_ textView: UITextView) {
            if !isFocused.wrappedValue { isFocused.wrappedValue = true }
        }

        func textViewDidEndEditing(_ textView: UITextView) {
            if isFocused.wrappedValue { isFocused.wrappedValue = false }
            if text.wrappedValue != textView.text { text.wrappedValue = textView.text }
        }

        func textViewDidChange(_ textView: UITextView) {
            if textView.markedTextRange == nil && text.wrappedValue != textView.text {
                text.wrappedValue = textView.text
            }
        }
    }
}
