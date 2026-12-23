import SwiftUI

@main
struct ArgusRemoteApp: App {
    @StateObject private var client = ArgusClient()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            ContentView(client: client)
                .onChange(of: scenePhase) { phase in
                    if phase == .active {
                        client.handleScenePhaseActive()
                    }
                }
        }
    }
}
