#if canImport(SwiftUI)
import AppKit
import SwiftUI
import SwirlKit

@main
struct SwirlApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    init() {
        // Before any window reads a setting.
        EarlierBundleID.bringOverSettings()
    }

    var body: some Scene {
        // Every window is its own connection; File > New Window (⌘N) opens another.
        // A window opened from the Bookmarks menu carries that bookmark's id.
        WindowGroup("Swirl", for: UUID.self) { $bookmarkID in
            ServerWindow(bookmarkID: bookmarkID)
        }
        .commands {
            CommandGroup(before: .toolbar) {
                TextSizeCommands()
            }
            CommandMenu("Bookmarks") {
                BookmarksMenu()
            }
        }

        Settings {
            SettingsView()
        }
    }
}

/// Swirl.app was com.swirl.client before it was nf.free.emily-elizabeth.swirl.
/// Settings and bookmarks are kept per bundle id, so the ones saved under the
/// old id are copied over once. Passwords are in the Keychain under a name of
/// their own and need nothing.
enum EarlierBundleID {
    static let id = "com.swirl.client"
    private static let doneKey = "broughtOverSettingsFromEarlierBundleID"

    static func bringOverSettings() {
        let defaults = UserDefaults.standard
        guard Bundle.main.bundleIdentifier != id, !defaults.bool(forKey: doneKey) else { return }
        // Anything already set under the new id stays as it is.
        for (key, value) in defaults.persistentDomain(forName: id) ?? [:] where defaults.object(forKey: key) == nil {
            defaults.set(value, forKey: key)
        }
        defaults.set(true, forKey: doneKey)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Needed when launched with `swift run` (no app bundle) so the app gets
        // a Dock icon, a menu bar and keyboard focus.
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}

/// One window: the connect form until logged in, then the server.
struct ServerWindow: View {
    let bookmarkID: UUID?
    @StateObject private var model = SessionModel()

    var body: some View {
        Group {
            // Reconnecting still shows the server, with a banner, rather than the connect form.
            if model.session.isOnline {
                ServerView(model: model)
            } else {
                ConnectView(model: model)
            }
        }
        .alert(model.alert?.title ?? "", isPresented: Binding(
            get: { model.alert != nil },
            set: { if !$0 { model.alert = nil } }
        ), presenting: model.alert) { _ in
            Button("OK") { model.alert = nil }
        } message: { alert in
            Text(alert.message)
        }
        .alert("Private Chat Invitation", isPresented: Binding(
            get: { model.invitation != nil && model.alert == nil },
            set: { if !$0 { model.invitation = nil } }
        ), presenting: model.invitation) { invitation in
            Button("Join") { model.accept(invitation) }
            Button("Decline", role: .cancel) { model.decline(invitation) }
        } message: { invitation in
            Text("\(invitation.fromNick) invited you to a private chat.")
        }
        .sheet(item: $model.userInfo) { item in
            UserInfoView(model: model, info: item.info)
        }
        .focusedSceneObject(model)
        .onAppear {
            if let bookmarkID, let bookmark = BookmarkStore.shared.bookmark(bookmarkID), model.canConnectHere {
                model.connect(to: bookmark)
            }
        }
        .onDisappear { model.session.disconnect() }
    }
}
#else
// The app is macOS-only; on other platforms only SwirlKit is useful.
@main
struct SwirlStub {
    static func main() {
        print("Swirl's app needs macOS. SwirlKit builds everywhere.")
    }
}
#endif
