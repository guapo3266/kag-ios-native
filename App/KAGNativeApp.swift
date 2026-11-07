import SwiftUI

/// SwiftUI lifecycle entry point. The whole runtime is native (SpriteKit + JavaScriptCore +
/// AVFoundation); no web view is used anywhere.
@main
struct KAGNativeApp: App {
    var body: some Scene {
        WindowGroup {
            PAKBootstrapView()
                .preferredColorScheme(.dark)
                .statusBarHidden(true)
        }
    }
}
