import Foundation

extension Notification.Name {
    /// Books or shelves changed on disk outside the Books tab: a sync, a cloud book download or
    /// a restored backup. The Books and Statistics tabs reload when they see it.
    static let hoshiLibraryChanged = Notification.Name("HoshiLibraryChanged")
}
