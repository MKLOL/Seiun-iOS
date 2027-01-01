// SPDX-License-Identifier: GPL-3.0-or-later

import Intents
import MessageUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

@MainActor
struct BugReportMailComposer: UIViewControllerRepresentable {
    let subject: String
    let message: String
    let jpeg: Data?
    let onFinish: (MFMailComposeResult) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onFinish: onFinish) }

    func makeUIViewController(context: Context) -> MFMailComposeViewController {
        let mail = MFMailComposeViewController()
        mail.mailComposeDelegate = context.coordinator
        mail.setToRecipients([BugReportDraft.recipient])
        mail.setSubject(subject)
        mail.setMessageBody(message, isHTML: false)
        if let jpeg {
            mail.addAttachmentData(jpeg, mimeType: "image/jpeg", fileName: "screenshot.jpg")
        }
        return mail
    }

    func updateUIViewController(_ controller: MFMailComposeViewController, context: Context) {
        // Keep edits made in Mail intact while SwiftUI updates the presenting view.
        context.coordinator.onFinish = onFinish
    }

    final class Coordinator: NSObject, @MainActor MFMailComposeViewControllerDelegate {
        var onFinish: (MFMailComposeResult) -> Void

        init(onFinish: @escaping (MFMailComposeResult) -> Void) {
            self.onFinish = onFinish
        }

        func mailComposeController(_ controller: MFMailComposeViewController,
                                   didFinishWith result: MFMailComposeResult, error: Error?) {
            onFinish(result)
        }
    }
}

@MainActor
struct BugReportShareSheet: UIViewControllerRepresentable {
    let subject: String
    let message: String
    let jpeg: Data?
    let video: BugReportVideo?

    func makeUIViewController(context: Context) -> UIActivityViewController {
        var items: [Any] = [ReportMessage(subject: subject, text: message, recipient: BugReportDraft.recipient)]
        if let jpeg { items.append(ReportScreenshot(jpeg)) }
        if let video { items.append(video.url) }
        return UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

/// Mail extensions can use the subject and recipient hints, but may ignore either.
private nonisolated final class ReportMessage: NSObject, UIActivityItemSource {
    let subject: String
    let text: String
    let recipient: String

    init(subject: String, text: String, recipient: String) {
        self.subject = subject
        self.text = text
        self.recipient = recipient
    }

    func activityViewControllerPlaceholderItem(_ controller: UIActivityViewController) -> Any { text }

    func activityViewController(_ controller: UIActivityViewController,
                                itemForActivityType type: UIActivity.ActivityType?) -> Any? { text }

    func activityViewController(_ controller: UIActivityViewController,
                                subjectForActivityType type: UIActivity.ActivityType?) -> String { subject }

    func activityViewControllerShareRecipients(_ controller: UIActivityViewController) -> [INPerson] {
        let handle = INPersonHandle(value: recipient, type: .emailAddress)
        return [INPerson(personHandle: handle, nameComponents: nil, displayName: "Seiun Support",
                         image: nil, contactIdentifier: nil, customIdentifier: nil)]
    }
}

/// Pass the reviewed JPEG bytes directly, without creating a temporary file.
private nonisolated final class ReportScreenshot: NSObject, UIActivityItemSource {
    let jpeg: Data

    init(_ jpeg: Data) { self.jpeg = jpeg }

    func activityViewControllerPlaceholderItem(_ controller: UIActivityViewController) -> Any { jpeg }

    func activityViewController(_ controller: UIActivityViewController,
                                itemForActivityType type: UIActivity.ActivityType?) -> Any? { jpeg }

    func activityViewController(_ controller: UIActivityViewController,
                                dataTypeIdentifierForActivityType type: UIActivity.ActivityType?) -> String {
        UTType.jpeg.identifier
    }
}
