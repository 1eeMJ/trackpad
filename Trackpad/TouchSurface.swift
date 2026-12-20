import SwiftUI
import UIKit

/// 손가락 입력을 마우스 동작으로 바꾸는 터치 영역.
///
/// - 한 손가락으로 밀기: 커서 이동
/// - 한 손가락 탭: 클릭
/// - 탭 한 번 하고 바로 다시 눌러서 움직이기: 드래그 (그냥 두 번 탭하면 더블클릭)
/// - 한 손가락으로 가만히 누르고 있기: 클릭한 채로 유지 (영상 길게 눌러 2배속 같은 것)
/// - 두 손가락 탭: 오른쪽 클릭
/// - 두 손가락으로 밀기: 위아래·좌우 스크롤
/// - 두 손가락 벌리기/모으기: 확대/축소 (Command + / Command -)
/// - 세 손가락 위아래: 확대/축소 (Command + / Command -)
/// - 세 손가락 좌우: 뒤로/앞으로 (Command [ / Command ])
/// - 네 손가락 위로: 홈 (Command H, Globe 설정 시 Globe H)
/// - 네 손가락 좌우: 앱 전환 (Command Tab, Globe 설정 시 Globe ←/→)
/// 윈도우 모드에서는 Ctrl +/-, Alt ←/→, Win D, Alt Tab 으로 바꿔 보낸다.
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

    private enum Mode { case undecided, move, scroll, pinch, threeZoom, threeNav, four, done }

    private var last: [UITouch: CGPoint] = [:]
    private var mode: Mode = .undecided
    private var gestureStart = Date()
    private var maxFingers = 0
    private var travel: CGFloat = 0           // 손가락 중심이 움직인 총거리
    private var threeTotal = CGPoint.zero     // 세·네 손가락 누적 이동
    private var zoomLastStep: CGFloat = 0
    private var twoFingerOrigin: CGFloat = 0  // 두 손가락이 처음 닿았을 때 사이 거리
    private let zoomStep: CGFloat = 40
    private var pinchStartDistance: CGFloat = 0
    private var pinchLastStep: CGFloat = 0
    private var twoStart: [UITouch: CGPoint] = [:]
    private var dragging = false
    private var lastTapEnd = Date.distantPast
    private var holdTimer: DispatchWorkItem?
    private let holdDelay: TimeInterval = 0.45

    private let tapMaxDuration: TimeInterval = 0.22
    private let tapMaxTravel: CGFloat = 10
    private let doubleTapWindow: TimeInterval = 0.3
    private let pinchStep: CGFloat = 45
    private let threeFingerDistance: CGFloat = 60
    private let haptics: [UIImpactFeedbackGenerator] = [
        UIImpactFeedbackGenerator(style: .light),
        UIImpactFeedbackGenerator(style: .medium),
        UIImpactFeedbackGenerator(style: .heavy)
    ]
    private var lastFingerDown = Date()

    /// 설정의 진동 세기(0 끔, 1 약, 2 중, 3 강)에 맞춰 진동한다.
    private func buzz() {
        let level = UserDefaults.standard.object(forKey: "hapticLevel") as? Int ?? 1
        guard level > 0 else { return }
        haptics[min(level, 3) - 1].impactOccurred()
    }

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

    // MARK: - 진짜 트랙패드 모드: 손가락 좌표를 그대로 보낸다

    private var slots: [UITouch: Int] = [:]
    private var rawStart: [UITouch: CGPoint] = [:]
    private var rawMoved = false

    private var rawMode: Bool { mouse?.touchpadMode == true }

    private func sendRaw(_ t: UITouch, down: Bool) {
        guard let slot = slots[t], bounds.width > 0, bounds.height > 0 else { return }
        let p = t.location(in: self)
        // 아이폰 1pt는 약 0.167mm. 0.1mm 단위로 바꿔서 가운데 기준 거리로 보낸다.
        let mmPerPoint = 1.67
        mouse?.setContact(slot: slot,
                          dx: Double(p.x - bounds.midX) * mmPerPoint,
                          dy: Double(p.y - bounds.midY) * mmPerPoint,
                          down: down)
    }

    // 오른쪽 끝 볼륨 막대
    private var volumeTouch: UITouch?
    private var volumeLastY: CGFloat = 0
    private let volumeStripWidth: CGFloat = 28
    private let volumeStep: CGFloat = 22

    private var volumeStripOn: Bool {
        UserDefaults.standard.object(forKey: "volumeStrip") as? Bool ?? true
    }

    private func rawBegan(_ touches: Set<UITouch>) {
        var touches = touches
        // 손가락이 하나도 없을 때 오른쪽 끝에서 시작한 터치는 볼륨 막대로 쓴다.
        if volumeStripOn, slots.isEmpty, volumeTouch == nil, touches.count == 1,
           let t = touches.first, t.location(in: self).x > bounds.maxX - volumeStripWidth {
            volumeTouch = t
            volumeLastY = t.location(in: self).y
            return
        }
        if let v = volumeTouch { touches.remove(v) }
        let fresh = slots.isEmpty
        for t in touches {
            let used = Set(slots.values)
            guard let free = (0..<HID.maxContacts).first(where: { !used.contains($0) }) else { continue }
            slots[t] = free
            rawStart[t] = t.location(in: self)
            sendRaw(t, down: true)
        }
        holdTimer?.cancel()
        holdTimer = nil
        if fresh && slots.count == 1 {
            rawMoved = false
            // 가만히 누르고 있으면 트랙패드를 꾹 누른 것처럼 버튼을 누른다.
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.slots.count == 1, !self.rawMoved, !self.dragging else { return }
                self.dragging = true
                self.mouse?.setButton(0x01, down: true)
                self.buzz()
            }
            holdTimer = work
            DispatchQueue.main.asyncAfter(deadline: .now() + holdDelay, execute: work)
        } else {
            rawMoved = true
        }
    }

    private func rawMovedTouches(_ touches: Set<UITouch>) {
        if let v = volumeTouch, touches.contains(v) {
            let y = v.location(in: self).y
            while volumeLastY - y >= volumeStep {
                volumeLastY -= volumeStep
                mouse?.pressConsumer(HID.consumerVolumeUp)
                buzz()
            }
            while y - volumeLastY >= volumeStep {
                volumeLastY += volumeStep
                mouse?.pressConsumer(HID.consumerVolumeDown)
                buzz()
            }
        }
        for t in touches where t !== volumeTouch {
            if let s0 = rawStart[t] {
                let p = t.location(in: self)
                if hypot(p.x - s0.x, p.y - s0.y) > tapMaxTravel { rawMoved = true }
            }
            sendRaw(t, down: true)
        }
    }

    private func rawEnded(_ touches: Set<UITouch>) {
        if let v = volumeTouch, touches.contains(v) { volumeTouch = nil }
        for t in touches where slots[t] != nil {
            sendRaw(t, down: false)
            slots[t] = nil
            rawStart[t] = nil
        }
        holdTimer?.cancel()
        holdTimer = nil
        if slots.isEmpty && dragging {
            dragging = false
            mouse?.setButton(0x01, down: false)
        }
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        IdleDimmer.shared.wake()
        mouse?.userTouched()
        if rawMode { rawBegan(touches); return }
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
        lastFingerDown = Date()

        // 탭 직후 다시 누르면 버튼을 누른 채로 시작한다 (드래그 또는 더블클릭).
        if freshGesture, last.count == 1,
           Date().timeIntervalSince(lastTapEnd) < doubleTapWindow {
            dragging = true
            mouse?.setButton(0x01, down: true)
        }

        // 한 손가락으로 가만히 누르고 있으면 버튼을 누른 채로 둔다.
        holdTimer?.cancel()
        holdTimer = nil
        if freshGesture, last.count == 1, !dragging {
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.last.count == 1, self.maxFingers == 1,
                      !self.dragging, self.travel < self.tapMaxTravel else { return }
                self.dragging = true
                self.mouse?.setButton(0x01, down: true)
                self.buzz()
            }
            holdTimer = work
            DispatchQueue.main.asyncAfter(deadline: .now() + holdDelay, execute: work)
        }

        if last.count == 2 {
            pinchStartDistance = twoFingerDistance()
            pinchLastStep = 0
            twoStart = last
            twoFingerOrigin = pinchStartDistance
        }
        if last.count >= 3 && mode != .done {
            // 손가락 수가 늘면 누적값을 새로 센다.
            threeTotal = .zero
            mode = .undecided
        }
        if last.count >= 2 && mode == .move { mode = .undecided }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        if rawMode { rawMovedTouches(touches); return }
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
        case 3 where maxFingers < 4:
            handleThreeFingers(dx: dx, dy: dy)
        case 3:
            break   // 네 손가락 중 하나를 뗀 경우. 세 손가락 동작으로 넘어가지 않는다.
        default:
            handleFourFingers(dx: dx, dy: dy)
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
        // 스크롤로 시작했어도 손가락 사이가 크게 벌어지거나 좁혀지면 확대/축소로 바꾼다.
        if mode == .scroll && abs(twoFingerDistance() - twoFingerOrigin) > 45 {
            mode = .pinch
            pinchStartDistance = twoFingerDistance()
            pinchLastStep = 0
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
                sendZoom(zoomIn)
                buzz()
            }
        default:
            break
        }
    }

    private var globeRemapped: Bool {
        UserDefaults.standard.bool(forKey: "globeRemapped")
    }

    /// 설정에서 연결 대상을 윈도우로 골랐는지
    private var windowsHost: Bool {
        UserDefaults.standard.string(forKey: "host") == "windows"
    }

    private func sendZoom(_ zoomIn: Bool) {
        let mod = windowsHost ? HID.modControl : HID.modCommand
        mouse?.pressKey(zoomIn ? HID.keyEqual : HID.keyMinus, mod: mod)
    }

    /// back이 true면 뒤로, false면 앞으로
    private func sendBackForward(back: Bool) {
        if windowsHost {
            mouse?.pressKey(back ? HID.keyLeft : HID.keyRight, mod: HID.modAlt)
        } else {
            mouse?.pressKey(back ? HID.keyBracketLeft : HID.keyBracketRight, mod: HID.modCommand)
        }
    }

    private func sendHome() {
        if windowsHost {
            mouse?.pressKey(HID.keyD, mod: HID.modGUI)            // Win+D 바탕화면
        } else if globeRemapped {
            mouse?.pressKey(HID.keyH, mod: HID.modControl)        // Globe+H
        } else {
            mouse?.pressKey(HID.keyH, mod: HID.modCommand)        // Command+H
        }
    }

    /// next가 true면 다음 앱, false면 이전 앱
    private func sendAppSwitch(next: Bool) {
        if windowsHost {
            mouse?.pressKey(HID.keyTab, mod: HID.modAlt)          // Alt+Tab 직전 창
        } else if globeRemapped {
            mouse?.pressKey(next ? HID.keyRight : HID.keyLeft, mod: HID.modControl)
        } else {
            mouse?.pressKey(HID.keyTab, mod: HID.modCommand)      // Command+Tab 직전 앱
        }
    }

    private func handleThreeFingers(dx: CGFloat, dy: CGFloat) {
        guard mode != .done else { return }
        // 네 번째 손가락이 곧 닿을 수 있으니 마지막 손가락이 닿고 잠깐은 판단을 미룬다.
        guard Date().timeIntervalSince(lastFingerDown) > 0.12 else { return }
        threeTotal.x += dx
        threeTotal.y += dy

        if mode != .threeZoom && mode != .threeNav {
            guard hypot(threeTotal.x, threeTotal.y) > 18 else { return }
            if abs(threeTotal.y) >= abs(threeTotal.x) {
                mode = .threeZoom
                threeTotal = .zero
                zoomLastStep = 0
            } else {
                mode = .threeNav
            }
        }

        switch mode {
        case .threeZoom:
            // 위로 밀면 확대, 아래로 밀면 축소. 밀어 올린 거리만큼 여러 번 보낸다.
            let steps = (-threeTotal.y / zoomStep).rounded(.towardZero)
            if steps != zoomLastStep {
                let zoomIn = steps > zoomLastStep
                zoomLastStep = steps
                sendZoom(zoomIn)
                buzz()
            }
        case .threeNav:
            if abs(threeTotal.x) > threeFingerDistance {
                // 오른쪽으로 밀면 뒤로, 왼쪽으로 밀면 앞으로 (페이지를 넘기는 느낌)
                sendBackForward(back: threeTotal.x > 0)
                buzz()
                mode = .done
            }
        default:
            break
        }
    }

    private func handleFourFingers(dx: CGFloat, dy: CGFloat) {
        guard mode != .done else { return }
        mode = .four
        threeTotal.x += dx
        threeTotal.y += dy
        if -threeTotal.y > threeFingerDistance && -threeTotal.y > abs(threeTotal.x) {
            sendHome()
            buzz()
            mode = .done
        } else if abs(threeTotal.x) > threeFingerDistance && abs(threeTotal.x) > abs(threeTotal.y) {
            sendAppSwitch(next: threeTotal.x < 0)
            buzz()
            mode = .done
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        if rawMode { rawEnded(touches); return }
        finish(touches, cancelled: false)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        if rawMode { rawEnded(touches); return }
        finish(touches, cancelled: true)
    }

    private func finish(_ touches: Set<UITouch>, cancelled: Bool) {
        for t in touches { last[t] = nil }
        holdTimer?.cancel()
        holdTimer = nil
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
