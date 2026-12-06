import SwiftUI

@main
struct MatchLabApp: App {
    @State private var store = MatchLabStore()

    var body: some Scene {
        WindowGroup {
            MatchLabCanvasView(store: store)
                .preferredColorScheme(.light)
        }
    }
}
