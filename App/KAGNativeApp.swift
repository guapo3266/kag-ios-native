import SwiftUI

/// SwiftUI lifecycle entry point. The whole runtime is native (SpriteKit + JavaScriptCore +
/// AVFoundation); no web view is used anywhere.
@main
struct KAGNativeApp: App {
    @UIApplicationDelegateAdaptor(Orientation.self) private var orientation

    var body: some Scene {
        WindowGroup {
            PAKBootstrapView()
                .preferredColorScheme(.dark)
                .statusBarHidden(true)
        }
    }
}

/// Keeps the app in landscape when something else launches it. Info.plist is enough when iOS does,
/// but inside another app (LiveContainer) the window starts the way that app was, and can stay in
/// portrait until the phone is turned.
final class Orientation: NSObject, UIApplicationDelegate {
    private var observer: NSObjectProtocol?

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        observer = NotificationCenter.default.addObserver(forName: UIScene.didActivateNotification, object: nil,
                                                          queue: .main) { note in
            guard let scene = note.object as? UIWindowScene else { return }
            Task { @MainActor in await Orientation.turn(scene) }
        }
        return true
    }

    func application(_ application: UIApplication,
                     supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        .landscape
    }

    /// iOS can turn down a request made while the window is still appearing, so it is repeated.
    @MainActor
    private static func turn(_ scene: UIWindowScene) async {
        for _ in 0..<5 {
            guard scene.traitCollection.userInterfaceIdiom == .phone, scene.interfaceOrientation.isPortrait else { return }
            for window in scene.windows {
                window.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
            }
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: .landscape)) { _ in }
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
    }
}
