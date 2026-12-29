import SwiftUI
import ARKit

@main struct DarkMeshApp: App {
    var body: some Scene {
        WindowGroup {
            Text(ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) ? "LiDAR" : "需要支持 LiDAR 的 iPhone")
                .foregroundStyle(.mint).frame(maxWidth: .infinity,maxHeight: .infinity).background(.black)
        }
    }
}
