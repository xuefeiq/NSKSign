import SwiftUI

@main
struct NSKSignApp: App {

    @StateObject private var state = AppState()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(state)
                .onAppear { state.bootstrap() }
        }
    }
}
