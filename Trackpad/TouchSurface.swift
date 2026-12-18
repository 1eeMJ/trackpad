import SwiftUI
import UIKit

/// 손가락 입력을 마우스 동작으로 바꾸는 터치 영역.
///
/// - 한 손가락으로 밀기: 커서 이동
/// - 한 손가락 탭: 왼쪽 클릭
/// - 두 손가락 탭: 오른쪽 클릭
/// - 두 손가락으로 밀기: 스크롤
/// - 한 손가락을 잠깐 누르고 있다가 움직이기: 드래그 (손을 떼면 놓음)
struct TouchSurface: UIViewRepresentable {
    let mouse: HIDMouse

    func makeUIView(context: Context) -> SurfaceView {
        let v = SurfaceView()
        v.mouse = mouse
        return v
    }

    func updateUIView(_ uiView: SurfaceView, context: Context) {
        uiView.mouse = mouse
    }
}

final class SurfaceView: UIView {
    weak var mouse: HIDMouse?

    private var last: [UITouch: CGPoint] = [:]
    private var gestureStart = Date()
    private var maxFingers = 0
    private var travel: CGFloat = 0
    private var dragging = false
    private var holdTimer: Timer?

    private let tapMaxDuration: TimeInterval = 0.22
    private let tapMaxTravel: CGFloat = 10
    private let holdDelay: TimeInterval = 0.45
    private let haptic = UIImpactFeedbackGenerator(style: .medium)

    override init(frame: CGRect) {
        super.init(frame: frame)
        isMultipleTouchEnabled = true
        backgroundColor = UIColor(white: 0.13, alpha: 1)
        layer.cornerRadius = 22
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        if last.isEmpty {
            gestureStart = Date()
            maxFingers = 0
            travel = 0
        }
        for t in touches { last[t] = t.location(in: self) }
        maxFingers = max(maxFingers, last.count)

        holdTimer?.invalidate()
        if last.count == 1 && !dragging {
            holdTimer = Timer.scheduledTimer(withTimeInterval: holdDelay, repeats: false) { [weak self] _ in
                self?.beginDragIfStill()
            }
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        var dx: CGFloat = 0
        var dy: CGFloat = 0
        var n: CGFloat = 0
        for t in touches {
            guard let prev = last[t] else { continue }
            let p = t.location(in: self)
            dx += p.x - prev.x
            dy += p.y - prev.y
            n += 1
            last[t] = p
        }
        guard n > 0 else { return }
        dx /= n
        dy /= n
        travel += hypot(dx, dy)
        if travel > tapMaxTravel && !dragging { holdTimer?.invalidate() }

        if last.count >= 2 {
            mouse?.scroll(dy: Double(dy))
        } else {
            mouse?.move(dx: Double(dx), dy: Double(dy))
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        finish(touches, cancelled: false)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        finish(touches, cancelled: true)
    }

    private func finish(_ touches: Set<UITouch>, cancelled: Bool) {
        for t in touches { last[t] = nil }
        guard last.isEmpty else { return }
        holdTimer?.invalidate()

        if dragging {
            dragging = false
            mouse?.setButton(0x01, down: false)
            return
        }
        guard !cancelled else { return }

        let quick = Date().timeIntervalSince(gestureStart) < tapMaxDuration
        if quick && travel < tapMaxTravel {
            if maxFingers >= 2 {
                mouse?.click(0x02)   // 오른쪽 클릭
            } else {
                mouse?.click(0x01)   // 왼쪽 클릭
            }
        }
    }

    private func beginDragIfStill() {
        guard last.count == 1, travel < tapMaxTravel, !dragging else { return }
        dragging = true
        haptic.impactOccurred()
        mouse?.setButton(0x01, down: true)
    }
}
