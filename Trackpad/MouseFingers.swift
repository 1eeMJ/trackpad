import Foundation

/// PC 마우스의 움직임을 트랙패드 위의 가상 손가락으로 바꾼다.
///
/// 아이패드에는 이 앱이 "트랙패드 달린 키보드"로 붙어 있어서 마우스 움직임을 그대로 보낼 수 없다.
/// 마우스 항목을 설명서에 더하면 아이패드와 PC를 모두 다시 페어링해야 하므로, 대신 손가락 흉내를 낸다.
///
/// - 이동: 손가락 하나가 밀린다. 가상 패드 끝에 닿으면 손가락을 떼고 반대쪽에 다시 놓는다.
/// - 왼쪽 버튼: 손가락 하나 + 패드 누르기. 누른 채 끝에 닿으면 두 번째 손가락으로 이어받아 드래그가 안 끊긴다.
/// - 오른쪽 버튼: 손가락 둘 + 패드 누르기 (아이패드의 두 손가락 보조 클릭)
/// - 휠: 손가락 둘이 같이 밀린다.
///
/// next()를 화면 갱신(초당 60번)마다 한 번 부른다.
struct MouseFingers {
    struct Packet {
        var buttons: UInt8 = 0   // 1 왼쪽, 2 오른쪽
        var dx = 0.0             // 이미 배율을 곱한 패드 단위(0.1mm)
        var dy = 0.0
        var scrollX = 0.0        // 손가락이 밀려야 하는 거리
        var scrollY = 0.0
    }

    struct Finger: Equatable {
        var x: Double
        var y: Double
        var down = true
    }

    struct Frame {
        var fingers: [Finger?]   // 항상 2칸
        var pressed: Bool
        var moved = 0.0          // 이번에 커서를 가로로 민 양 (화면 끝 추정용)
    }

    static let size = 2000.0
    static let low = 150.0, high = size - 150
    static let maxStep = 300.0
    /// 이보다 빨리 떼면 아이패드가 탭(클릭)으로 읽을 수 있다.
    static let minTouchFrames = 21
    static let minTravel = 60.0
    static let restFrames = 180

    private enum Posture { case none, single, pair }
    private var posture: Posture = .none
    private var fingers: [Finger?] = [nil, nil]
    private var inbox: [Packet] = []
    private var buttons: UInt8 = 0
    private var shown = 2          // 지금 버튼 상태를 몇 프레임 내보냈는지
    private var moveX = 0.0, moveY = 0.0
    private var scrollX = 0.0, scrollY = 0.0
    private var age = 0            // 지금 자세로 바뀐 뒤 지난 프레임
    private var travel = 0.0       // 지금 자세로 바뀐 뒤 움직인 거리
    private var idle = 0
    private var gap = 0            // 손가락을 뗀 뒤 비워 둘 프레임
    private var main = 0           // 손가락 하나일 때 쓰는 칸

    private var left: Bool { buttons & 1 != 0 }
    private var right: Bool { buttons & 2 != 0 }
    var isHolding: Bool { buttons != 0 }
    var isTouching: Bool { posture != .none || gap > 0 }

    /// 내보낼 것이 남아 있는지
    var busy: Bool {
        isTouching || !inbox.isEmpty || buttons != 0
            || moveX != 0 || moveY != 0 || scrollX != 0 || scrollY != 0
    }

    mutating func push(_ p: Packet) {
        if let last = inbox.indices.last, inbox[last].buttons == p.buttons {
            inbox[last].dx += p.dx
            inbox[last].dy += p.dy
            inbox[last].scrollX += p.scrollX
            inbox[last].scrollY += p.scrollY
        } else {
            inbox.append(p)
        }
    }

    /// 움직임은 버리고 버튼 상태만 남긴다 (커서를 화면 끝에 붙이는 동안).
    mutating func dropMotion() {
        moveX = 0; moveY = 0; scrollX = 0; scrollY = 0
        for i in inbox.indices {
            inbox[i].dx = 0; inbox[i].dy = 0
            inbox[i].scrollX = 0; inbox[i].scrollY = 0
        }
    }

    mutating func reset() { self = MouseFingers() }

    /// 다음 보고서. 보낼 것이 없으면 nil.
    mutating func next() -> Frame? {
        drain()
        age += 1

        if right { scrollX = 0; scrollY = 0 }
        if left && !right { scrollX = 0; scrollY = 0 }   // 드래그 중에는 휠을 쉰다
        let scrolling = scrollX != 0 || scrollY != 0
        // 손가락 둘이 닿아 있을 때 밀면 스크롤이 된다. 그동안 마우스가 흔들린 만큼은 버린다.
        if right || scrolling { moveX = 0; moveY = 0 }
        let wantPair = scrolling || right
        let wantSingle = moveX != 0 || moveY != 0 || left

        switch posture {
        case .none:
            if gap > 0 {
                gap -= 1
                return frame(pressed: false)
            }
            if wantPair { placePair() } else if wantSingle { placeSingle() } else {
                if buttons == 0 { shown += 1 }
                return nil
            }
            return frame(pressed: false)
        case .single: return single(wantPair: wantPair && !left)
        case .pair: return pair(scrolling: scrolling, waiting: wantSingle)
        }
    }

    // MARK: - 자세별

    private mutating func single(wantPair: Bool) -> Frame {
        // 이어받기: 앞 프레임에 두 손가락이 같이 닿아 있었으면 먼저 있던 손가락을 뗀다.
        let other = 1 - main
        if let f = fingers[other] {
            fingers[other] = f.down ? Finger(x: f.x, y: f.y, down: false) : nil
            return frame(pressed: left)
        }
        guard let f = fingers[main] else { posture = .none; return frame(pressed: false) }

        let offCentre = max(abs(f.x - Self.size / 2), abs(f.y - Self.size / 2)) > 500
        if wantPair {
            // 가장자리에서 두 손가락을 시작하면 금방 끝에 닿아 짧은 탭(우클릭)으로 읽힌다. 가운데에서 새로 놓는다.
            if offCentre { lift(); return frame(pressed: false) }
            let x = f.x < Self.size / 2 ? f.x + 250 : f.x - 250
            fingers[other] = Finger(x: x, y: f.y)
            begin(.pair)
            return frame(pressed: false)
        }

        let sx = clamp(moveX, Self.maxStep), sy = clamp(moveY, Self.maxStep)
        if sx == 0 && sy == 0 {
            idle += 1
            // 쉬는 틈에 가운데로 옮겨 놓으면 다음에 움직이다 끊길 일이 준다.
            if !left && canLift && (idle > Self.restFrames || (idle > 24 && offCentre)) { lift() }
            return frame(pressed: left)
        }
        idle = 0
        // 버튼이 막 바뀐 프레임에는 움직이지 않는다. 누른 자리가 밀리면 엉뚱한 곳이 눌린다.
        if shown == 0 { return frame(pressed: left) }
        let nx = f.x + sx, ny = f.y + sy
        if nx < Self.low || nx > Self.high || ny < Self.low || ny > Self.high {
            if left {
                let p = startPoint()
                fingers[other] = p
                main = other
            } else {
                lift()
            }
            return frame(pressed: left)
        }
        fingers[main] = Finger(x: nx, y: ny)
        moveX -= sx
        moveY -= sy
        travel += hypot(sx, sy)
        // 아주 빠르게 휘두른 나머지가 나중에 몰려 나오지 않게 한다.
        moveX = clamp(moveX, Self.maxStep * 2)
        moveY = clamp(moveY, Self.maxStep * 2)
        return frame(pressed: left, moved: sx)
    }

    private mutating func pair(scrolling: Bool, waiting: Bool) -> Frame {
        if right {
            idle = 0
            return frame(pressed: age >= 2)
        }
        guard scrolling, let a = fingers[0], let b = fingers[1] else {
            idle += 1
            if canLift && idle >= (waiting ? 2 : 6) { lift() }
            return frame(pressed: false)
        }
        idle = 0
        let sx = ease(scrollX), sy = ease(scrollY)
        let xs = [a.x + sx, b.x + sx], ys = [a.y + sy, b.y + sy]
        if xs.min()! < Self.low || xs.max()! > Self.high || ys.min()! < Self.low || ys.max()! > Self.high {
            lift()
            return frame(pressed: false)
        }
        fingers = [Finger(x: xs[0], y: ys[0]), Finger(x: xs[1], y: ys[1])]
        scrollX -= sx
        scrollY -= sy
        travel += hypot(sx, sy)
        return frame(pressed: false)
    }

    // MARK: - 도우미

    /// 받은 묶음을 옮겨 담는다. 버튼이 바뀐 상태는 적어도 두 프레임 내보낸 뒤에 다음 것으로 넘어간다.
    private mutating func drain() {
        while let p = inbox.first {
            if p.buttons != buttons {
                // 앞선 움직임을 다 보낸 뒤에 눌러야 누르려던 자리에서 눌린다.
                if shown < 2 || moveX != 0 || moveY != 0 { return }
                buttons = p.buttons
                shown = 0
            }
            moveX += p.dx
            moveY += p.dy
            scrollX += p.scrollX
            scrollY += p.scrollY
            inbox.removeFirst()
        }
    }

    private var canLift: Bool { age >= Self.minTouchFrames || travel >= Self.minTravel }

    private mutating func begin(_ p: Posture) {
        posture = p
        age = 0
        travel = 0
        idle = 0
    }

    /// 움직일 방향의 반대쪽으로 치우친 시작점. 그만큼 길게 밀 수 있다.
    private func startPoint() -> Finger {
        Finger(x: Self.size / 2 - clamp(moveX * 8, 500), y: Self.size / 2 - clamp(moveY * 8, 500))
    }

    private mutating func placeSingle() {
        main = 0
        fingers = [startPoint(), nil]
        begin(.single)
    }

    private mutating func placePair() {
        let x = Self.size / 2 - clamp(scrollX * 8, 500), y = Self.size / 2 - clamp(scrollY * 8, 500)
        fingers = [Finger(x: x - 125, y: y), Finger(x: x + 125, y: y)]
        begin(.pair)
    }

    /// 이번 프레임에 "뗐음"을 보내고 다음 프레임은 비운다.
    private mutating func lift() {
        for i in 0..<2 { fingers[i]?.down = false }
        posture = .none
        gap = 1
    }

    private mutating func frame(pressed: Bool, moved: Double = 0) -> Frame {
        let f = Frame(fingers: fingers, pressed: pressed, moved: moved)
        if pressed == (buttons != 0) { shown += 1 }
        if posture == .none && gap > 0 { fingers = [nil, nil] }
        return f
    }

    private func clamp(_ v: Double, _ limit: Double) -> Double { max(-limit, min(limit, v)) }

    /// 휠 한 칸을 여러 프레임에 나눠 부드럽게 민다.
    private func ease(_ rest: Double) -> Double {
        if abs(rest) <= 8 { return rest }
        let step = max(8, min(Self.maxStep / 2, abs(rest) * 0.3))
        return rest < 0 ? -step : step
    }
}
