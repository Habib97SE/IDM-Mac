import AppKit
import Foundation
@preconcurrency import UserNotifications

/// Tells the user when downloads finish or fail: system notifications (only in a
/// bundled app, since `UNUserNotificationCenter` needs a bundle identifier) and the
/// optional "Download complete" window.
@MainActor
final class Notifier: NSObject {
    private let settings: AppSettings
    /// Opens the completion window for a download; set by the UI.
    var showCompletionWindow: ((UUID) -> Void)?

    /// False under `swift run`, which produces an executable with no bundle.
    static var systemNotificationsAvailable: Bool {
        Bundle.main.bundleIdentifier != nil && Bundle.main.bundleURL.pathExtension == "app"
    }

    init(settings: AppSettings) {
        self.settings = settings
        super.init()
        guard Self.systemNotificationsAvailable else { return }
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    func downloadFinished(_ item: DownloadItem) {
        if settings.showCompletionDialog {
            showCompletionWindow?(item.id)
        }
        guard settings.notifyOnCompletion, let file = item.completedFile else { return }
        var detail = item.totalBytes.map { $0.formatted(.byteCount(style: .file)) } ?? ""
        if let speed = item.averageSpeed { detail += " · " + DownloadItem.speed(speed) }
        post(title: "Download complete", body: "\(item.fileName)\n\(detail)", file: file)
    }

    func downloadFailed(_ item: DownloadItem) {
        guard settings.notifyOnFailure else { return }
        post(title: "Download failed", body: "\(item.fileName)\n\(item.errorMessage ?? "")", file: nil)
    }

    private func post(title: String, body: String, file: URL?) {
        guard Self.systemNotificationsAvailable else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        if let file { content.userInfo = ["file": file.path] }
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }
}

extension Notifier: UNUserNotificationCenterDelegate {
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }

    /// Clicking a completion notification reveals the file in Finder.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        guard let path = response.notification.request.content.userInfo["file"] as? String else { return }
        await MainActor.run {
            NSWorkspace.shared.activateFileViewerSelecting([URL(filePath: path)])
        }
    }
}
