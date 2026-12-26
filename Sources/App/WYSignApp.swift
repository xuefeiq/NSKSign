import SwiftUI

@main
struct WYSignApp: App {

    @StateObject private var state = AppState()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(state)
                .onAppear { state.bootstrap() }
        }
    }
}
