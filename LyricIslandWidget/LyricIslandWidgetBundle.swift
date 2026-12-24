import SwiftUI
import WidgetKit

@main
struct LyricIslandWidgetBundle: WidgetBundle {
    var body: some Widget {
        LyricHomeWidget()
        LyricLiveActivityView()
    }
}
