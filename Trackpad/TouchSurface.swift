import SwiftUI
import UIKit

/// 손가락 입력을 마우스 동작으로 바꾸는 터치 영역.
///
/// - 한 손가락으로 밀기: 커서 이동
/// - 한 손가락 탭: 클릭
/// - 탭 한 번 하고 바로 다시 눌러서 움직이기: 드래그 (그냥 두 번 탭하면 더블클릭)
/// - 두 손가락 탭: 오른쪽 클릭
/// - 두 손가락으로 밀기: 위아래·좌우 스크롤
/// - 두 손가락 벌리기/모으기: 확대/축소 (Command + / Command -)
/// - 세 손가락 위로 밀기: 홈 화면 (Control+H)
/// - 세 손가락 좌우로 밀기: 이전/다음 앱 (Control+←/→)
///   아이패드 설정 > 일반 > 키보드 > 하드웨어 키보드 > 보조 키에서 Control을 Globe로
///   바꿔 두면 Globe+H, Globe+←/→ 로 동작한다.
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

    private enum Mode { case undecided, move, scroll, pinch, three, done }

    private var last: [UITouch: CGPoint] = [:]
    private var mode: Mode = .undecided
    private var gestureStart = Date()
    private var maxFingers = 0
    private var travel: CGFloat = 0           // 손가락 중심이 움직인 총거리
    private var threeTotal = CGPoint.zero     // 세 손가락 누적 이동
    private var pinchStartDistance: CGFloat = 0
    private var pinchLastStep: CGFloat = 0
    private var twoStart: [UITouch: CGPoint] = [:]
    private var dragging = false
    private var lastTapEnd = Date.distantPast

    private let tapMaxDuration: TimeInterval = 0.22
    private let tapMaxTravel: CGFloat = 10
    private let doubleTapWindow: TimeInterval = 0.3
    private let pinchStep: CGFloat = 45
    private let threeFingerDistance: CGFloat = 60
    private let haptic = UIImpactFeedbackGenerator(style: .light)

    override init(frame: CGRect) {
        super.init(frame: frame)
        isMultipleTouchEnabled = true
        backgroundColor = UIColor(white: 0.13, alpha: 1)
        layer.cornerRadius = 22
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    // MARK: - 도우미

    private func centroid() -> CGPoint {
        guard !last.isEmpty else { return .zero }
        let sum = last.values.reduce(CGPoint.zero) { CGPoint(x: $0.x + $1.x, y: $0.y + $1.y) }
        return CGPoint(x: sum.x / CGFloat(last.count), y: sum.y / CGFloat(last.count))
    }

    private func twoFingerDistance() -> CGFloat {
        let pts = Array(last.values)
        guard pts.count == 2 else { return 0 }
        return hypot(pts[0].x - pts[1].x, pts[0].y - pts[1].y)
    }

    // MARK: - 터치

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        IdleDimmer.shared.wake()
        let freshGesture = last.isEmpty
        if freshGesture {
            gestureStart = Date()
            maxFingers = 0
            travel = 0
            threeTotal = .zero
            mode = .undecided
        }
        for t in touches { last[t] = t.location(in: self) }
        maxFingers = max(maxFingers, last.count)

        // 탭 직후 다시 누르면 버튼을 누른 채로 시작한다 (드래그 또는 더블클릭).
        if freshGesture, last.count == 1,
           Date().timeIntervalSince(lastTapEnd) < doubleTapWindow {
            dragging = true
            mouse?.setButton(0x01, down: true)
        }

        if last.count == 2 {
            pinchStartDistance = twoFingerDistance()
            pinchLastStep = 0
            twoStart = last
        }
        if last.count >= 2 && mode == .move { mode = .undecided }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        let before = centroid()
        for t in touches where last[t] != nil { last[t] = t.location(in: self) }
        let after = centroid()
        let dx = after.x - before.x
        let dy = after.y - before.y
        travel += hypot(dx, dy)

        switch last.count {
        case 1:
            if mode == .undecided || mode == .move {
                mode = .move
                mouse?.move(dx: Double(dx), dy: Double(dy))
            }
        case 2:
            handleTwoFingers(dx: dx, dy: dy)
        default:
            handleThreeFingers(dx: dx, dy: dy)
        }
    }

    private func handleTwoFingers(dx: CGFloat, dy: CGFloat) {
        if mode == .undecided || mode == .move {
            // 각 손가락이 처음 닿은 곳에서 얼마나, 어느 방향으로 움직였는지 본다.
            // 서로 반대 방향이면 확대/축소, 같은 방향이면 스크롤.
            let moves: [CGPoint] = last.compactMap { t, p in
                guard let s0 = twoStart[t] else { return nil }
                return CGPoint(x: p.x - s0.x, y: p.y - s0.y)
            }
            if moves.count == 2 {
                let a = moves[0], b = moves[1]
                let longest = max(hypot(a.x, a.y), hypot(b.x, b.y))
                if longest > 8 {
                    let dot = a.x * b.x + a.y * b.y
                    let spreadNow = twoFingerDistance() - pinchStartDistance
                    if dot < 0 && abs(spreadNow) > 6 {
                        mode = .pinch
                        pinchStartDistance = twoFingerDistance()
                        pinchLastStep = 0
                    } else {
                        mode = .scroll
                    }
                }
            }
        }
        let spread = twoFingerDistance() - pinchStartDistance

        switch mode {
        case .scroll:
            mouse?.scroll(dx: Double(dx), dy: Double(dy))
        case .pinch:
            let steps = (spread / pinchStep).rounded(.towardZero)
            if steps != pinchLastStep {
                let zoomIn = steps > pinchLastStep
                pinchLastStep = steps
                mouse?.pressKey(zoomIn ? HID.keyEqual : HID.keyMinus, mod: HID.modCommand)
                haptic.impactOccurred()
            }
        default:
            break
        }
    }

    private func handleThreeFingers(dx: CGFloat, dy: CGFloat) {
        guard mode != .done else { return }
        mode = .three
        threeTotal.x += dx
        threeTotal.y += dy
        if -threeTotal.y > threeFingerDistance && -threeTotal.y > abs(threeTotal.x) {
            mouse?.pressKey(HID.keyH, mod: HID.modControl)        // Globe+H = 홈
            haptic.impactOccurred()
            mode = .done
        } else if abs(threeTotal.x) > threeFingerDistance && abs(threeTotal.x) > abs(threeTotal.y) {
            // Globe+← / → = 이전/다음 앱
            mouse?.pressKey(threeTotal.x < 0 ? HID.keyRight : HID.keyLeft, mod: HID.modControl)
            haptic.impactOccurred()
            mode = .done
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

        if dragging {
            dragging = false
            mouse?.setButton(0x01, down: false)
            lastTapEnd = .distantPast
            return
        }
        guard !cancelled else { return }

        let quick = Date().timeIntervalSince(gestureStart) < tapMaxDuration
        guard quick && travel < tapMaxTravel else { return }
        switch maxFingers {
        case 1:
            mouse?.click(0x01)
            lastTapEnd = Date()
        case 2:
            mouse?.click(0x02)
        default:
            break
        }
    }
}
