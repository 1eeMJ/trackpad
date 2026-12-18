import UIKit

/// 한동안 터치가 없으면 화면 밝기를 낮추고, 다시 만지면 원래대로 돌린다.
/// 블루투스 광고를 유지하려고 화면은 끄지 않는다.
final class IdleDimmer {
    static let shared = IdleDimmer()

    var enabled: Bool = UserDefaults.standard.object(forKey: "dimWhenIdle") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(enabled, forKey: "dimWhenIdle")
            if !enabled { wake() }
        }
    }
    var idleSeconds: TimeInterval = 20
    /// 설정 화면을 보는 동안은 어둡게 하지 않는다.
    var paused = false {
        didSet { if paused { wake() } else { lastTouch = Date() } }
    }

    private var lastTouch = Date()
    private var savedBrightness: CGFloat?
    private var timer: Timer?

    func start() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            self?.check()
        }
    }

    /// 터치가 들어올 때마다 부른다.
    func wake() {
        lastTouch = Date()
        if let b = savedBrightness {
            UIScreen.main.brightness = b
            savedBrightness = nil
        }
    }

    private func check() {
        guard enabled, !paused, savedBrightness == nil,
              Date().timeIntervalSince(lastTouch) > idleSeconds else { return }
        savedBrightness = UIScreen.main.brightness
        UIScreen.main.brightness = 0.02
    }
}
