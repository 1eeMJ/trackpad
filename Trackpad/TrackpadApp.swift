import SwiftUI

@main
struct TrackpadApp: App {
    @StateObject private var mouse = HIDMouse()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(mouse)
                .onAppear {
                    // 앱이 화면에 떠 있어야만 블루투스 광고가 유지되므로 화면이 꺼지지 않게 한다.
                    UIApplication.shared.isIdleTimerDisabled = true
                    mouse.start()
                    IdleDimmer.shared.start()
                }
        }
    }
}
