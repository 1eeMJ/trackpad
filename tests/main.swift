import Foundation

// MouseFingers 점검. CI에서 swiftc로 바로 빌드해 돌린다.
typealias Frame = MouseFingers.Frame

func run(_ m: inout MouseFingers, _ n: Int) -> [Frame] { (0..<n).compactMap { _ in m.next() } }
func down(_ f: Frame) -> Int { f.fingers.filter { $0?.down == true }.count }
func check(_ ok: Bool, _ what: String) {
    print(ok ? "통과" : "실패", what)
    if !ok { exit(1) }
}
/// 연속으로 닿아 있던 손가락의 이동량 합
func drift(_ fs: [Frame], _ axis: (MouseFingers.Finger) -> Double) -> Double {
    zip(fs, fs.dropFirst()).reduce(0) { sum, p in
        guard let i = (0..<2).first(where: { p.0.fingers[$0]?.down == true && p.1.fingers[$0] != nil }) else { return sum }
        return sum + axis(p.1.fingers[i]!) - axis(p.0.fingers[i]!)
    }
}

do {
    var m = MouseFingers()
    var fs: [Frame] = []
    for _ in 0..<200 { m.push(.init(dx: 40, dy: -3)); if let f = m.next() { fs.append(f) } }
    fs += run(&m, 30)
    check(abs(fs.map(\.moved).reduce(0, +) - 8000) < 1, "길게 밀어도 이동량이 보존된다")
    check(abs(drift(fs) { $0.x } - 8000) < 1, "보고된 손가락 이동량도 같다")
    check(fs.allSatisfy { $0.fingers.compactMap { $0 }.allSatisfy { (0...2000).contains($0.x) && (0...2000).contains($0.y) } }, "패드를 벗어나지 않는다")
    check(fs.allSatisfy { !$0.pressed }, "이동만으로 눌리지 않는다")
    check(run(&m, 400).last.map(down) == 0 && !m.busy, "쉬면 손가락을 뗀다")
}
do {
    var m = MouseFingers()
    for b: UInt8 in [1, 0, 1, 0] { m.push(.init(buttons: b)) }
    let fs = run(&m, 60)
    let presses = zip(fs, fs.dropFirst()).filter { !$0.pressed && $1.pressed }.count
    check(presses == 2, "빠른 더블클릭이 두 번 다 나간다")
    check(fs.filter(\.pressed).allSatisfy { down($0) == 1 }, "왼쪽 클릭은 손가락 하나")
}
do {
    var m = MouseFingers()
    m.push(.init(buttons: 2, dx: 5)); m.push(.init(buttons: 0, dx: 5))
    let fs = run(&m, 120)
    check(fs.contains(where: \.pressed) && fs.filter(\.pressed).allSatisfy { down($0) == 2 }, "오른쪽 클릭은 손가락 둘")
    check(fs.last?.pressed == false && !m.isHolding, "오른쪽 버튼이 풀린다")
}
do {
    var m = MouseFingers()
    m.push(.init(buttons: 1))
    var fs = run(&m, 5)
    for _ in 0..<100 { m.push(.init(buttons: 1, dx: 50)); if let f = m.next() { fs.append(f) } }
    fs += run(&m, 30)
    let held = fs.drop { !$0.pressed }
    check(held.allSatisfy { $0.pressed && down($0) >= 1 }, "끄는 동안 손가락과 버튼이 끊기지 않는다")
    check(abs(fs.map(\.moved).reduce(0, +) - 5000) < 1, "끈 거리가 보존된다")
}
do {
    var m = MouseFingers()
    m.push(.init(dx: 20)); _ = run(&m, 10)
    m.push(.init(scrollY: 80))
    let fs = run(&m, 120)
    let pairs = fs.filter { down($0) == 2 }
    check(abs(drift(pairs) { $0.y } - 80) < 1, "휠 한 칸만큼 두 손가락이 민다")
    check(pairs.count >= 10 && fs.allSatisfy { !$0.pressed }, "스크롤이 탭으로 끝나지 않는다")
    m.push(.init(dx: 30))
    check(abs(run(&m, 60).map(\.moved).reduce(0, +) - 30) < 1, "스크롤 뒤에 다시 움직인다")
}
