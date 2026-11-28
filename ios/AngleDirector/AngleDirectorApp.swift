import SwiftUI

@main
struct AngleDirectorApp: App {
    init() {
        UIApplication.shared.isIdleTimerDisabled = true // a camera app should not dim mid-shoot
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .preferredColorScheme(.dark)
                .statusBarHidden()
        }
    }
}
