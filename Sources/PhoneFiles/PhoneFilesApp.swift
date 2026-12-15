import SwiftUI

@main
struct PhoneFilesApp: App {
    @StateObject private var viewModel = FTPViewModel()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(viewModel)
                .frame(minWidth: 880, minHeight: 560)
        }
        .windowToolbarStyle(.unified)
    }
}
