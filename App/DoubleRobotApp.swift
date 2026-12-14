import DoubleKit
import SwiftUI

@main
struct DoubleRobotApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup {
            PlaceholderView()
                .statusBarHidden()
                .persistentSystemOverlays(.hidden)
        }
    }
}

// TODO: replace with RootView once AppModel exists.
private struct PlaceholderView: View {
    var body: some View {
        VStack(spacing: 12) {
            Text("Double Robot")
                .font(.largeTitle.bold())
            Text("DoubleKit \(DoubleKitInfo.version) · robot: \(RobotStatus.disconnected.kickstand.rawValue)")
                .font(.headline)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black)
        .foregroundStyle(.white)
    }
}
