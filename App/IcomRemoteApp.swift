// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI

@main
struct IcomRemoteApp: App {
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
