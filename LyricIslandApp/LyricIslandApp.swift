import SwiftUI

@main
struct LyricIslandApp: App {
    @StateObject private var engine = LyricEngine()
    @StateObject private var pipController = PiPLyricController()
    @StateObject private var locationService = BackgroundLocationService()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(engine)
                .environmentObject(pipController)
                .environmentObject(locationService)
                .preferredColorScheme(.dark)
        }
    }
}
