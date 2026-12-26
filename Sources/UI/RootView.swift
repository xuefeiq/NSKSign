import SwiftUI

struct RootView: View {
    @EnvironmentObject var state: AppState

    var body: some View {
        TabView(selection: $state.selectedTab) {
            LibraryView()
                .tabItem { Label("资源", systemImage: "tray.full.fill") }
                .tag(0)

            SignedListView()
                .tabItem { Label("已签名", systemImage: "shippingbox.fill") }
                .tag(1)

            CertScreens()
                .tabItem { Label("证书", systemImage: "checkmark.seal.fill") }
                .tag(2)

            SettingsView()
                .tabItem { Label("设置", systemImage: "gearshape.fill") }
                .tag(3)
        }
        .alert("出错了", isPresented: Binding(
            get: { state.errorMessage != nil },
            set: { if !$0 { state.errorMessage = nil } }
        )) {
            Button("知道了", role: .cancel) { state.errorMessage = nil }
        } message: {
            Text(state.errorMessage ?? "")
        }
    }
}
