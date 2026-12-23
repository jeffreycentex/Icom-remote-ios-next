// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI
import UIKit

final class IcomRemoteAppDelegate: NSObject, UIApplicationDelegate {
    func applicationWillTerminate(_ application: UIApplication) {
        MainActor.assumeIsolated {
            RadioAppModel.shared.handleApplicationWillTerminate()
        }
    }
}

@main
struct IcomRemoteApp: App {
    @UIApplicationDelegateAdaptor(IcomRemoteAppDelegate.self) private var appDelegate
    @State private var model = RadioAppModel.shared
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RadioView(model: model)
                .onOpenURL { _ in
                    model.markLogRead()
                }
        }
        .onChange(of: scenePhase) { _, newPhase in
            Task {
                await model.handleScenePhase(newPhase)
            }
        }
    }
}
