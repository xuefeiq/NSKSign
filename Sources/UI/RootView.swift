import SwiftUI

struct RootView: View {
    @EnvironmentObject var state: AppState

    var body: some View {
        TabView {
            SignScreen()
                .tabItem { Label("签名", systemImage: "signature") }

            CertScreens()
                .tabItem { Label("证书", systemImage: "key.fill") }

            SignedListView()
                .tabItem { Label("已签名", systemImage: "shippingbox.fill") }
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
