import SwiftUI

@main
struct LyricIslandApp: App {
    @StateObject private var engine = LyricEngine()
    @StateObject private var pipController = PiPLyricController()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(engine)
                .environmentObject(pipController)
                .preferredColorScheme(.dark)
        }
    }
}
