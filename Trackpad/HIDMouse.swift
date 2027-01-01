import Foundation
import CoreBluetooth
import QuartzCore
import UIKit

/// 아이폰을 블루투스 LE 마우스(HID over GATT)로 광고하는 클래스.
///
/// 핵심 우회: CoreBluetooth는 앱이 HID 서비스를 16비트 UUID "1812"로 등록하면
/// "The specified UUID is not allowed" 오류로 거부한다. 같은 UUID를 128비트 전체
/// 표기(00001812-0000-1000-8000-00805F9B34FB)로 등록하면 통과하고, 상대 기기는
/// 이를 표준 HID 서비스로 읽는다. 애플이 공식 지원하지 않는 동작이라 iOS 업데이트로
/// 막힐 수 있다.
///
/// 광고 패킷에는 16비트 UUID를 넣는다. 아이패드 블루투스 목록은 16비트 서비스
/// UUID로 기기 종류를 판단하기 때문이다.
final class HIDMouse: NSObject, ObservableObject {

    enum State: Equatable {
        case idle
        case bluetoothOff
        case unauthorized
        case unsupported
        case serviceRejected(String)
        case advertising
        case connected
    }

    @Published private(set) var state: State = .idle
    @Published private(set) var log: [String] = []

    /// 트랙패드 모드에서 동시에 붙어 있는 기기들. 둘 이상이면 하나만 골라서 보낸다.
    struct Host: Identifiable {
        let id: UUID
        let central: CBCentral
        var isWindows: Bool
        var name: String { isWindows ? "PC" : "아이패드" }
    }
    @Published private(set) var hosts: [Host] = []
    @Published private(set) var activeHostID: UUID? {
        didSet {
            if oldValue != activeHostID {
                notifyHelperActive()
                if activeHost?.isWindows == false { republishClip(final: true) }
                if mouseOnPad, activeHost?.isWindows != false { endMouse() }
            }
        }
    }

    // MARK: - PC 도우미 (윈도우 트레이 프로그램과 주고받는 통로)
    //
    // 도우미 → 아이폰 (cmd 쓰기)
    //   [0x01, edge]            커서가 PC 화면 끝에 닿았는지. 0 없음, 1 왼쪽 끝, 2 오른쪽 끝
    //   [0x02, flags, utf8...]  PC 클립보드 글자 조각. flags 1 = 처음, 2 = 마지막
    //   [0x07, op, edge]        PC 마우스. op 1 = 아이패드로 넘겨 달라(edge 0 = 단축키), 0 = PC로 돌아오기
    //   [0x08, buttons, dx, dy, wheel, pan]  마우스 움직임. 각 값은 2바이트, 작은 쪽 먼저
    // 아이폰 → 도우미 (evt 알림)
    //   [0x07, on]              PC 마우스가 아이패드에 가 있는지. 가 있는 동안 1초마다 다시 보낸다
    //   [0x01, pcActive]        지금 PC로 보내고 있는지
    //   [0x02, flags, utf8...]  아이폰 클립보드 글자 조각
    private var helperCmdChar: CBMutableCharacteristic?
    private var helperEvtChar: CBMutableCharacteristic?
    private var helperCentral: CBCentral?
    @Published private(set) var helperConnected = false
    private var pcEdge: UInt8 = 0
    private var edgePush: Double = 0
    private var clipIn = Data()
    private var lastFromPC: String?
    private var lastPasteboardChange = UIPasteboard.general.changeCount
    private var clipTimer: Timer?
    /// PC에서 받은 글자. 아이폰을 한동안 안 만지면 iOS가 유니버설 클립보드로 안 내보내서,
    /// 다음에 화면을 만질 때와 아이패드로 넘어갈 때 한 번 더 써 준다.
    private enum Clip { case text(String), image(Data, String) }
    private var pendingClip: Clip?
    private var pendingClipAt = Date.distantPast
    private var pendingClipNoted = false
    private var lastRepublish = Date.distantPast

    private func republishClip(final: Bool) {
        guard let clip = pendingClip else { return }
        // 그 사이 다른 걸 복사했거나 너무 오래됐으면 덮어쓰지 않는다
        if UIPasteboard.general.changeCount != lastPasteboardChange
            || Date().timeIntervalSince(pendingClipAt) > 600 {
            pendingClip = nil
            return
        }
        write(clip)
        if final { pendingClip = nil }
    }

    /// 화면을 만질 때마다 불린다.
    func userTouched() {
        guard pendingClip != nil, Date().timeIntervalSince(lastRepublish) > 20 else { return }
        lastRepublish = Date()
        republishClip(final: false)
        if pendingClip != nil, !pendingClipNoted {
            pendingClipNoted = true
            note("PC 클립보드를 아이패드 쪽으로 다시 내보냄")
        }
    }

    private func write(_ clip: Clip) {
        switch clip {
        case .text(let t): UIPasteboard.general.string = t
        case .image(let d, let type): UIPasteboard.general.setData(d, forPasteboardType: type)
        }
        lastPasteboardChange = UIPasteboard.general.changeCount
    }

    private func receivedFromPC(_ clip: Clip) {
        write(clip)
        pendingClip = clip
        pendingClipAt = Date()
        pendingClipNoted = false
        lastRepublish = Date()
    }

    // MARK: 사진 (와이파이)

    private lazy var photoLink: PhotoLink = {
        let l = PhotoLink(onReceive: { [weak self] kind, data in
            self?.photoReceived(kind, data)
        }, onLog: { [weak self] text in self?.note(text) })
        l.onReady = { [weak self] port in self?.sendPhotoEndpoint(port) }
        return l
    }()

    private func sendPhotoEndpoint(_ port: UInt16) {
        guard let c = helperCentral, let evt = helperEvtChar else { return }
        guard let ip = PhotoLink.wifiAddress() else {
            note("와이파이가 꺼져 있어 사진 공유는 쉬어요")
            return
        }
        var d = Data([0x06])
        d.append(contentsOf: ip)
        d.append(contentsOf: [UInt8(port >> 8), UInt8(port & 0xFF)])
        send(d, on: evt, to: [c])
    }

    private func photoReceived(_ kind: UInt8, _ data: Data) {
        guard kind == PhotoLink.kindImage,
              UserDefaults.standard.object(forKey: "clipShare") as? Bool ?? true else { return }
        let isPNG = data.starts(with: [0x89, 0x50, 0x4E, 0x47])
        receivedFromPC(.image(data, isPNG ? "public.png" : "public.jpeg"))
        note("PC 사진 받음 (\(data.count / 1024)KB)")
    }

    /// PC 커서를 크게 ↔ 원래대로 (PC 도우미가 바꾼다)
    func togglePCBigCursor() {
        guard let c = helperCentral, let evt = helperEvtChar else { return }
        send(Data([0x04, 0]), on: evt, to: [c])
    }

    /// PC 큰 커서 크기(윈도우 설정 슬라이더 값 2~15)를 정하고 바로 적용
    func setPCBigCursorLevel(_ level: Int) {
        guard let c = helperCentral, let evt = helperEvtChar else { return }
        send(Data([0x05, UInt8(max(2, min(15, level)))]), on: evt, to: [c])
    }

    private func notifyHelperActive() {
        guard let c = helperCentral, let evt = helperEvtChar else { return }
        let pcActive: UInt8 = activeHost?.isWindows == true ? 1 : 0
        send(Data([0x01, pcActive]), on: evt, to: [c])
    }

    private func handleHelper(_ data: Data, from central: CBCentral) {
        guard let kind = data.first else { return }
        switch kind {
        case 0x01 where data.count >= 2:
            pcEdge = data[data.startIndex + 1]
            if pcEdge == 0 { edgePush = 0 }
        case 0x02 where data.count >= 2:
            let flags = data[data.startIndex + 1]
            if flags & 0x01 != 0 { clipIn = Data() }
            clipIn.append(data.dropFirst(2))
            if flags & 0x02 != 0, let text = String(data: clipIn, encoding: .utf8) {
                clipIn = Data()
                guard UserDefaults.standard.object(forKey: "clipShare") as? Bool ?? true else { return }
                lastFromPC = text
                receivedFromPC(.text(text))
                note("PC 클립보드 받음 (\(text.count)자)")
            }
        case 0x07 where data.count >= 3:
            let edge = data[data.startIndex + 2]
            if data[data.startIndex + 1] == 1 { beginMouse(edge: edge) } else { returnMouse() }
        case 0x08 where data.count >= 10:
            guard mouseOnPad else { return }
            pushMouse([UInt8](data))
        default:
            break
        }
    }

    // MARK: PC 마우스로 아이패드 조작

    /// PC 마우스가 지금 아이패드를 움직이는지
    @Published private(set) var mouseOnPad = false
    private var mouseFingers = MouseFingers()

    private func sendMouseState() {
        guard let c = helperCentral, let evt = helperEvtChar else { return }
        send(Data([0x07, mouseOnPad ? 1 : 0]), on: evt, to: [c])
    }

    private func beginMouse(edge: UInt8) {
        if mouseOnPad { sendMouseState(); return }
        guard let pad = hosts.first(where: { !$0.isWindows }) else {
            note("PC 마우스: 연결된 아이패드가 없어요")
            return
        }
        let d = UserDefaults.standard
        let padIsLeft = d.object(forKey: "padIsLeft") as? Bool ?? true
        if edge != 0 {
            // 화면 끝으로 넘어왔으면 돌아갈 때도 화면 끝을 알아야 한다. trackCursor와 같은 조건.
            guard hosts.count == 2, hosts.contains(where: { $0.isWindows }),
                  d.object(forKey: "autoSwitch") as? Bool ?? true,
                  edge == (padIsLeft ? 1 : 2) else { return }
        }
        let side: Double = padIsLeft ? 1 : 0
        if activeHost?.id != pad.id {
            jump(to: pad, enterAt: side)
        } else {
            if d.object(forKey: "homePointer") as? Bool ?? true { homePointer(toRight: padIsLeft) }
            estX = side
            overflow = 0
        }
        mouseFingers.reset()
        mouseOnPad = true
        note("PC 마우스가 아이패드로 넘어옴")
        sendMouseState()
    }

    /// PC에서 단축키로 불러들였을 때
    private func returnMouse() {
        guard mouseOnPad else { return }
        if let pc = hosts.first(where: { $0.isWindows }) {
            jump(to: pc, enterAt: UserDefaults.standard.object(forKey: "padIsLeft") as? Bool ?? true ? 0 : 1)
        }
        if mouseOnPad { endMouse() }
    }

    private func endMouse() {
        guard mouseOnPad else { return }
        mouseOnPad = false
        if mouseFingers.isTouching, let pad = hosts.first(where: { !$0.isWindows }) { liftAll(on: pad) }
        mouseFingers.reset()
        note("PC 마우스가 PC로 돌아감")
        sendMouseState()
    }

    /// 손가락과 버튼을 모두 뗀 보고서
    private func liftAll(on host: Host) {
        guard let tp = tpChar else { return }
        send(Data(repeating: 0, count: HID.touchpadReportLength + (unifiedPad ? 1 : 0)), on: tp, to: [host.central])
    }

    private func pushMouse(_ b: [UInt8]) {
        func value(_ i: Int) -> Double { Double(Int16(bitPattern: UInt16(b[i]) | UInt16(b[i + 1]) << 8)) }
        let d = UserDefaults.standard
        let id = activeHost?.id.uuidString
        // 손가락과 같은 가로·세로 비율을 써야 대각선이 똑바로 간다.
        let k = (d.object(forKey: "pcMouseSpeed") as? Double ?? 0.4) * HostSettings.speed(id)
        // 휠 한 칸(120)에 손가락 8mm. 휠을 위로 굴리면 손가락은 아래로 민다(자연스러운 스크롤 기준).
        let w = (d.object(forKey: "pcWheelSpeed") as? Double ?? 1.0) * 80 / 120
            * (d.bool(forKey: "pcWheelInvert") ? -1 : 1)
        mouseFingers.push(.init(buttons: b[1] & 0x03,
                                dx: value(2) * k * HostSettings.gainX(id),
                                dy: value(4) * k * HostSettings.gainY(id),
                                scrollX: -value(8) * w,
                                scrollY: value(6) * w))
    }

    /// 마우스 차례였으면 true. 진짜 손가락이 닿으면 손가락이 먼저다.
    private func flushMouse(_ tp: CBMutableCharacteristic) -> Bool {
        guard mouseOnPad, let pad = activeHost, !pad.isWindows else { return false }
        if contacts.contains(where: { $0 != nil }) {
            guard mouseFingers.isTouching else { mouseFingers.reset(); return false }
            mouseFingers.reset()
            liftAll(on: pad)
            return true
        }
        // 앞 보고서가 밀려 있으면 이번은 쉰다. 마우스 보고서는 하나라도 빠지면 손가락을 뗀 걸 놓칠 수 있다.
        guard canSend, queued.isEmpty else { return true }
        guard let f = mouseFingers.next() else { return false }
        var out: [Contact?] = Array(repeating: nil, count: HID.maxContacts)
        for (i, finger) in f.fingers.enumerated() {
            guard let finger else { continue }
            out[i] = Contact(x: UInt16(finger.x), y: UInt16(finger.y), down: finger.down, reported: true)
        }
        let flip = HostSettings.flipY(pad.id.uuidString, isWindows: false)
        send(encodeTouchpad(flip: flip, contacts: out, pressed: f.pressed ? 1 : 0), on: tp, to: targets)
        if f.moved != 0 { trackCursor(dx: f.moved, canJump: !mouseFingers.isHolding) }
        return true
    }

    /// 아이폰 클립보드가 바뀌었으면(아이패드에서 복사한 것도 유니버설 클립보드로 들어온다) PC로 보낸다.
    private func checkPasteboard() {
        guard helperConnected, let c = helperCentral, let evt = helperEvtChar,
              UserDefaults.standard.object(forKey: "clipShare") as? Bool ?? true,
              UIApplication.shared.applicationState == .active else { return }
        let pb = UIPasteboard.general
        guard pb.changeCount != lastPasteboardChange else { return }
        lastPasteboardChange = pb.changeCount
        if pb.hasImages && !pb.hasStrings {
            sendImageToPC(pb)
            return
        }
        guard pb.hasStrings, let text = pb.string, text != lastFromPC else { return }
        let bytes = Data(text.utf8.prefix(20_000))
        let chunk = 180
        var i = 0
        while i < bytes.count || i == 0 {
            let end = min(i + chunk, bytes.count)
            var flags: UInt8 = 0
            if i == 0 { flags |= 0x01 }
            if end >= bytes.count { flags |= 0x02 }
            var d = Data([0x02, flags])
            d.append(bytes.subdata(in: i..<end))
            send(d, on: evt, to: [c])
            i = end
            if bytes.isEmpty { break }
        }
        lastFromPC = text
        note("클립보드를 PC로 보냄 (\(text.count)자)")
    }

    private func sendImageToPC(_ pb: UIPasteboard) {
        guard photoLink.isConnected else {
            note("사진은 PC와 같은 와이파이에 있어야 보내져요")
            return
        }
        let data: Data?
        if let png = pb.data(forPasteboardType: "public.png") {
            data = png
        } else if let jpg = pb.data(forPasteboardType: "public.jpeg") {
            data = jpg
        } else {
            data = pb.image?.jpegData(compressionQuality: 0.92)   // HEIC 등은 JPEG로 바꿔 보낸다
        }
        guard let data, data.count <= PhotoLink.maxBytes else { return }
        photoLink.send(kind: PhotoLink.kindImage, data)
        note("사진을 PC로 보냄 (\(data.count / 1024)KB)")
    }

    /// 한 번이라도 붙었던 기기 순서 (1, 2, 3번 버튼). 기기 고유 ID를 저장해 둔다.
    @Published private(set) var knownHostIDs: [String] =
        UserDefaults.standard.stringArray(forKey: "knownHosts") ?? []
    private var hostNames: [String: String] =
        UserDefaults.standard.dictionary(forKey: "hostNames") as? [String: String] ?? [:]

    func hostName(_ id: String) -> String {
        hosts.first { $0.id.uuidString == id }?.name ?? hostNames[id] ?? "기기"
    }

    func isConnected(_ id: String) -> Bool {
        hosts.contains { $0.id.uuidString == id }
    }

    /// 번호 버튼으로 기기를 고른다.
    func selectHost(_ id: String) {
        guard let target = hosts.first(where: { $0.id.uuidString == id }),
              target.id != activeHost?.id else { return }
        if let cur = activeHost, let tp = tpChar {
            send(Data(repeating: 0, count: HID.touchpadReportLength + (unifiedPad ? 1 : 0)), on: tp, to: [cur.central])
        }
        activeHostID = target.id
        estX = 0.5
        overflow = 0
        note("\(target.name)(으)로 전환")
    }

    /// + 버튼: 새 기기 연결 대기. 1분 동안 화면에 표시한다.
    @Published private(set) var waitingForNewHost = false
    private var waitWork: DispatchWorkItem?

    func waitForNewHost() {
        start()
        advertise()
        waitingForNewHost = true
        note("새 기기 연결 대기 중. 새 기기에서 Trackpad를 찾아 연결하세요")
        waitWork?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.waitingForNewHost = false }
        waitWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 60, execute: w)
    }

    func cancelWaiting() {
        waitWork?.cancel()
        waitingForNewHost = false
    }

    func forgetHosts() {
        knownHostIDs = hosts.map { $0.id.uuidString }
        UserDefaults.standard.set(knownHostIDs, forKey: "knownHosts")
    }

    private func remember(_ h: Host) {
        let id = h.id.uuidString
        if !knownHostIDs.contains(id) {
            knownHostIDs.append(id)
            if knownHostIDs.count > 3 { knownHostIDs.removeFirst(knownHostIDs.count - 3) }
            UserDefaults.standard.set(knownHostIDs, forKey: "knownHosts")
        }
        hostNames[id] = h.name
        UserDefaults.standard.set(hostNames, forKey: "hostNames")
    }

    var activeHost: Host? {
        hosts.first { $0.id == activeHostID } ?? hosts.first
    }

    /// 다음 기기로 넘긴다. 넘기기 전 기기에는 손가락을 다 뗀 보고서를 보내 둔다.
    func switchHost() {
        guard hosts.count > 1, let cur = activeHost,
              let i = hosts.firstIndex(where: { $0.id == cur.id }) else { return }
        if let tp = tpChar {
            send(Data(repeating: 0, count: HID.touchpadReportLength + (unifiedPad ? 1 : 0)), on: tp, to: [cur.central])
        }
        let next = hosts[(i + 1) % hosts.count]
        activeHostID = next.id
        note("\(next.name)(으)로 전환")
    }

    private func markWindows(_ central: CBCentral) {
        guard let i = hosts.firstIndex(where: { $0.id == central.identifier }), !hosts[i].isWindows else { return }
        hosts[i].isWindows = true
        remember(hosts[i])
        note("이 기기는 윈도우로 확인됨")
    }

    /// 지금 보낼 대상. 기기가 하나뿐이면 nil(전부).
    private var targets: [CBCentral]? {
        guard hosts.count > 1, let h = activeHost else { return nil }
        return [h.central]
    }

    // MARK: 설정값 (ContentView에서 바꿈)
    var sensitivity: Double = 1.6
    var scrollSpeed: Double = 1.0
    var invertScroll: Bool = false
    /// 키보드 단축키(확대·축소, 홈, 앱 전환)를 보내려면 HID 맵에 키보드를 같이 넣는다.
    /// 아이패드가 이 구성을 거부하면 끄고 다시 페어링한다. 바꾸면 다시 페어링해야 한다.
    var keyboardEnabled: Bool = UserDefaults.standard.object(forKey: "keyboardEnabled") as? Bool ?? true
    /// 진짜 트랙패드 모드(실험). 마우스 대신 "트랙패드 달린 키보드"로 붙어서
    /// 손가락 좌표를 그대로 보내고, 제스처는 아이패드가 직접 판단한다.
    /// 애플 액세서리 설계 가이드 14.2 "Keyboards Integrating a Trackpad" 형식.
    private(set) var touchpadMode: Bool = UserDefaults.standard.bool(forKey: "touchpadMode")

    // MARK: 내부 상태
    private var manager: CBPeripheralManager?
    private var reportChar: CBMutableCharacteristic?
    private var bootChar: CBMutableCharacteristic?
    // 트랙패드 모드용
    private var kbChar: CBMutableCharacteristic?
    private var tpChar: CBMutableCharacteristic?
    private var tpFeatureChar: CBMutableCharacteristic?
    private var kbSubscribed = false
    // 윈도우 겸용(정밀 터치패드) 기능 보고서
    private var maxCountChar: CBMutableCharacteristic?
    private var hqaChar: CBMutableCharacteristic?
    private var inputModeChar: CBMutableCharacteristic?
    private var switchChar: CBMutableCharacteristic?
    private var inputMode: UInt8 = 0
    /// 윈도우 정밀 터치패드 항목까지 넣은 겸용 설명서를 쓰는지 (설정 "padFormat")
    private var unifiedPad: Bool { UserDefaults.standard.string(forKey: "padFormat") == "unified" }
    private var tpSubscribed = false
    private var surfaceOn = true
    private var contacts: [Contact?] = Array(repeating: nil, count: HID.maxContacts)
    private var tpDirty = false
    private var keyDirty = false

    private struct Contact {
        var x: UInt16
        var y: UInt16
        var down: Bool
        var reported = false      // tip=1로 한 번이라도 보냈는지
        var liftAfterSend = false // 보내기 전에 손을 뗀 아주 짧은 탭
    }
    private var pendingServices: [CBMutableService] = []
    private var reportSubscribed = false
    private var bootSubscribed = false
    private var protocolMode: UInt8 = 1   // 1 = Report, 0 = Boot
    private var canSend = true
    private var queued: [(Data, CBMutableCharacteristic, [CBCentral]?)] = []

    private var link: CADisplayLink?
    private var accX: Double = 0
    private var accY: Double = 0
    private var accWheel: Double = 0
    private var accPan: Double = 0
    private var buttons: UInt8 = 0
    private var buttonsDirty = false
    private var keyMod: UInt8 = 0
    private var keyCode: UInt8 = 0
    private var consumer: UInt16 = 0

    // MARK: - 시작 / 정지

    func start() {
        if manager == nil {
            manager = CBPeripheralManager(delegate: self, queue: nil)
            note("블루투스 준비 중")
        } else if manager?.state == .poweredOn {
            advertise()
        }
        if link == nil {
            let l = CADisplayLink(target: self, selector: #selector(tick))
            l.preferredFramesPerSecond = 60
            clipTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
                self?.checkPasteboard()
                if self?.mouseOnPad == true { self?.sendMouseState() }
            }
            l.add(to: .main, forMode: .common)
            link = l
        }
    }

    func stopAdvertising() {
        manager?.stopAdvertising()
        if state == .advertising { state = .idle }
        note("광고 중지")
    }

    // MARK: - 입력 (제스처에서 호출)

    func move(dx: Double, dy: Double) {
        accX += dx * sensitivity
        accY += dy * sensitivity
    }

    func scroll(dx: Double, dy: Double) {
        let sign: Double = invertScroll ? -1 : 1
        accWheel += dy * 0.12 * scrollSpeed * sign
        accPan -= dx * 0.12 * scrollSpeed * sign
    }

    /// 단축키 한 번 누르고 떼기. mod: 0x08 = Command
    func pressKey(_ key: UInt8, mod: UInt8 = 0) {
        guard keyboardEnabled || touchpadMode, keyQueue.count < 24 else { return }
        // 수정키를 먼저 누르고, 키를 누르고, 키를 떼고, 수정키를 뗀다.
        // 한 보고서에 몰아 보내면 아이패드가 놓치는 경우가 있어서 프레임을 나눠 보낸다.
        if mod != 0 { keyQueue.append(KeyFrame(mod: mod, key: 0, consumer: 0, ticks: 2)) }
        keyQueue.append(KeyFrame(mod: mod, key: key, consumer: 0, ticks: 3))
        if mod != 0 { keyQueue.append(KeyFrame(mod: mod, key: 0, consumer: 0, ticks: 2)) }
        keyQueue.append(KeyFrame(mod: 0, key: 0, consumer: 0, ticks: 2))
    }

    /// 홈 같은 시스템 키(Consumer Control) 한 번 누르고 떼기.
    func pressConsumer(_ usage: UInt16) {
        // 윈도우는 키보드 안에 섞인 볼륨 키를 무시한다. PC 도우미가 붙어 있으면 그쪽으로 볼륨 키를 누르게 한다.
        if activeHost?.isWindows == true,
           usage == HID.consumerVolumeUp || usage == HID.consumerVolumeDown {
            if let c = helperCentral, let evt = helperEvtChar {
                send(Data([0x03, usage == HID.consumerVolumeUp ? 1 : 2]), on: evt, to: [c])
            } else {
                note("PC 볼륨은 PC 도우미가 켜져 있어야 바뀌어요")
            }
            return
        }
        guard keyboardEnabled || touchpadMode, keyQueue.count < 24 else { return }
        keyQueue.append(KeyFrame(mod: 0, key: 0, consumer: usage, ticks: 5))
        keyQueue.append(KeyFrame(mod: 0, key: 0, consumer: 0, ticks: 2))
    }

    private struct KeyFrame {
        let mod: UInt8
        let key: UInt8
        let consumer: UInt16
        let ticks: Int
    }
    private var keyQueue: [KeyFrame] = []
    private var keyHoldTicks = 0

    /// 화면 갱신마다 키 상태를 한 단계씩 진행한다.
    private func advanceKeys() {
        if keyHoldTicks > 0 { keyHoldTicks -= 1; return }
        guard !keyQueue.isEmpty else { return }
        let f = keyQueue.removeFirst()
        keyMod = f.mod
        keyCode = f.key
        consumer = f.consumer
        keyHoldTicks = f.ticks - 1
        buttonsDirty = true
        keyDirty = true
    }

    /// 키보드 포함 여부를 바꾼 뒤 서비스를 다시 등록한다.
    func setKeyboardEnabled(_ on: Bool) {
        guard on != keyboardEnabled else { return }
        keyboardEnabled = on
        UserDefaults.standard.set(on, forKey: "keyboardEnabled")
        note(on ? "제스처 단축키 켬. 아이패드에서 기기를 지우고 다시 페어링하세요"
                : "제스처 단축키 끔. 아이패드에서 기기를 지우고 다시 페어링하세요")
        rebuild()
    }

    /// 진짜 트랙패드 모드를 켜고 끈다. 설명서가 바뀌므로 다시 페어링해야 한다.
    func setTouchpadMode(_ on: Bool) {
        guard on != touchpadMode else { return }
        touchpadMode = on
        UserDefaults.standard.set(on, forKey: "touchpadMode")
        note(on ? "트랙패드 모드 켬. 아이패드에서 기기를 지우고 다시 페어링하세요"
                : "트랙패드 모드 끔. 아이패드에서 기기를 지우고 다시 페어링하세요")
        rebuild()
    }

    /// 패드 형식(아이패드 전용 / 윈도우 겸용)을 바꾼 뒤 부른다.
    func padFormatChanged() {
        guard touchpadMode else { return }
        note("패드 형식 바뀜. 연결한 기기에서 이 아이폰을 지우고 다시 연결하세요")
        rebuild()
    }

    private func rebuild() {
        guard let manager = manager, manager.state == .poweredOn else { return }
        manager.stopAdvertising()
        manager.removeAllServices()
        reportSubscribed = false
        bootSubscribed = false
        kbSubscribed = false
        tpSubscribed = false
        queued.removeAll()
        hosts.removeAll()
        activeHostID = nil
        canSend = true
        state = .idle
        pendingServices = buildServices()
        addNextService()
    }

    // MARK: - 트랙패드 모드 입력

    /// 손가락 하나의 위치. dx, dy는 터치 영역 가운데에서 떨어진 거리(0.1mm 단위).
    /// 설정의 가로·세로 배율을 곱해서 넓게 잡아 둔 가상 패드 가운데 기준으로 보낸다.
    func setContact(slot: Int, dx: Double, dy: Double, down: Bool) {
        guard slot >= 0, slot < HID.maxContacts else { return }
        let h = activeHost
        let sp = HostSettings.speed(h?.id.uuidString)
        let gx = HostSettings.gainX(h?.id.uuidString) * sp
        let gy = HostSettings.gainY(h?.id.uuidString) * sp
        let mx = Double(HID.touchpadMaxX), my = Double(HID.touchpadMaxY)
        let cx = UInt16(max(0, min(mx, mx / 2 + dx * gx)))
        let cy = UInt16(max(0, min(my, my / 2 + dy * gy)))
        if down {
            if var c = contacts[slot] {
                // 한 손가락으로 커서를 움직일 때만 커서 위치를 추정한다.
                if contacts.filter({ $0 != nil }).count == 1 {
                    trackCursor(dx: Double(Int(cx) - Int(c.x)))
                }
                c.x = cx; c.y = cy
                contacts[slot] = c
            } else {
                contacts[slot] = Contact(x: cx, y: cy, down: true)
            }
        } else if let c = contacts[slot] {
            if c.reported {
                // 뗀 손가락은 한 번 더 tip=0, confidence=1로 보낸 뒤 지운다.
                contacts[slot]?.down = false
            } else {
                // 아직 닿았다고 한 번도 못 보냈으면, 닿음을 먼저 보내고 다음에 뗀다.
                contacts[slot]?.liftAfterSend = true
            }
        }
        tpDirty = true
    }

    // MARK: - 화면 끝 자동 전환 (커서 위치 추정)

    /// 지금 기기 화면에서 커서가 있을 것 같은 가로 위치. 0 = 왼쪽 끝, 1 = 오른쪽 끝.
    private var estX: Double = 0.5
    /// 끝에 닿은 뒤 더 밀어붙인 양 (화면 폭 비율)
    private var overflow: Double = 0

    /// canJump가 false면(끌어 옮기는 중) 위치만 따라가고 넘기지는 않는다.
    private func trackCursor(dx: Double, canJump: Bool = true) {
        let d = UserDefaults.standard
        guard hosts.count == 2, d.object(forKey: "autoSwitch") as? Bool ?? true,
              let cur = activeHost,
              let pc = hosts.first(where: { $0.isWindows }),
              let pad = hosts.first(where: { !$0.isWindows }) else { return }
        // 화면 폭 하나를 가로지르는 데 필요한 패드 이동량. 클수록 끝에 닿기 어렵다.
        let padIsLeftEarly = d.object(forKey: "padIsLeft") as? Bool ?? true
        // PC 도우미가 있으면 PC 쪽은 추정 대신 실제 커서 위치(끝에 닿았는지)를 쓴다.
        if helperConnected && cur.isWindows {
            let towardPad = padIsLeftEarly ? dx < 0 : dx > 0
            let edgeNeeded: UInt8 = padIsLeftEarly ? 1 : 2
            if pcEdge == edgeNeeded && towardPad {
                edgePush += abs(dx)
                if edgePush > 60 { jump(to: pad, enterAt: padIsLeftEarly ? 1 : 0) }
            } else if !towardPad && dx != 0 {
                edgePush = 0
            }
            return
        }
        let width = d.object(forKey: "autoSwitchWidth") as? Double ?? 2500
        // 빠르게 밀수록 커서가 더 많이 가는 가속을 대충 흉내 낸다.
        let accel = 1 + min(abs(dx) / 40, 1.5)
        estX += dx * accel / width
        let padIsLeft = d.object(forKey: "padIsLeft") as? Bool ?? true
        let leftHost = padIsLeft ? pad : pc
        let rightHost = padIsLeft ? pc : pad

        if estX < 0 {
            overflow += -estX
            estX = 0
            if canJump && cur.id == rightHost.id && overflow > 0.15 { jump(to: leftHost, enterAt: 1) }
        } else if estX > 1 {
            overflow += estX - 1
            estX = 1
            if canJump && cur.id == leftHost.id && overflow > 0.15 { jump(to: rightHost, enterAt: 0) }
        } else if dx != 0 {
            overflow = 0
        }
        if !canJump { overflow = 0 }
    }

    /// 화면 끝으로 커서를 보내는 가짜 손가락 프레임들 (한 프레임 = 손가락 배열)
    private var homingFrames: [[Contact?]] = []

    /// 아이패드는 절대 위치를 받지 않아서 커서를 원하는 곳에 바로 둘 수 없다.
    /// 대신 가짜 손가락으로 빠르게 두 번 휙 밀어 커서를 화면 끝에 붙인다.
    /// 그러면 커서가 정말 그 끝에 있으니 추정도 그 자리에서 정확하게 시작한다.
    private func homePointer(toRight: Bool) {
        var frames: [[Contact?]] = []
        let empty: [Contact?] = Array(repeating: nil, count: HID.maxContacts)
        let y = UInt16(HID.touchpadMaxY / 2)
        for _ in 0..<2 {
            for step in 0...8 {
                let t = Double(step) / 8
                let xv = toRight ? 300 + t * 1400 : 1700 - t * 1400
                var f = empty
                f[0] = Contact(x: UInt16(xv), y: y, down: true, reported: true)
                frames.append(f)
            }
            var lift = empty
            lift[0] = Contact(x: toRight ? 1700 : 300, y: y, down: false, reported: true)
            frames.append(lift)
            frames.append(empty)
            frames.append(empty)
        }
        homingFrames = frames
        tpDirty = true
    }

    private func jump(to host: Host, enterAt x: Double) {
        guard host.id != activeHost?.id else { return }
        switchHost()
        if activeHost?.id != host.id { switchHost() }
        if !host.isWindows && UserDefaults.standard.object(forKey: "homePointer") as? Bool ?? true {
            homePointer(toRight: x >= 0.5)
        }
        estX = x
        overflow = 0
        edgePush = 0
        pcEdge = 0
        hostJumped &+= 1
    }

    /// 자동 전환이 일어날 때마다 1씩 오른다 (화면에서 진동 주려고).
    @Published private(set) var hostJumped = 0

    func setButton(_ mask: UInt8, down: Bool) {
        if down { buttons |= mask } else { buttons &= ~mask }
        buttonsDirty = true
        tpDirty = true
        flush(force: true)
    }

    func click(_ mask: UInt8 = 0x01) {
        setButton(mask, down: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) { [weak self] in
            self?.setButton(mask, down: false)
        }
    }

    // MARK: - 전송

    @objc private func tick() {
        advanceKeys()
        flush(force: false)
    }

    private var activeChar: CBMutableCharacteristic? {
        if protocolMode == 0, bootSubscribed { return bootChar }
        if reportSubscribed { return reportChar }
        if bootSubscribed { return bootChar }
        return nil
    }

    private func flush(force: Bool) {
        if touchpadMode { flushTouchpad(); return }
        let x = Int8(clamping: Int(accX.rounded(.towardZero)))
        let y = Int8(clamping: Int(accY.rounded(.towardZero)))
        let w = Int8(clamping: Int(accWheel.rounded(.towardZero)))
        let pan = Int8(clamping: Int(accPan.rounded(.towardZero)))
        guard force || buttonsDirty || x != 0 || y != 0 || w != 0 || pan != 0 else { return }
        accX -= Double(x)
        accY -= Double(y)
        accWheel -= Double(w)
        accPan -= Double(pan)
        buttonsDirty = false

        guard let ch = activeChar else { return }
        let packet: Data
        if ch === bootChar {
            packet = Data([buttons, UInt8(bitPattern: x), UInt8(bitPattern: y)])
        } else {
            var d = Data([buttons, UInt8(bitPattern: x), UInt8(bitPattern: y),
                          UInt8(bitPattern: w), UInt8(bitPattern: pan)])
            if keyboardEnabled {
                d.append(contentsOf: [keyMod, 0, keyCode, 0, 0, 0, 0, 0,
                                      UInt8(consumer & 0xFF), UInt8(consumer >> 8)])
            }
            packet = d
        }
        send(packet, on: ch)
    }

    private func flushTouchpad() {
        if keyDirty {
            keyDirty = false
            if kbSubscribed, let kb = kbChar {
                let osk: UInt8 = consumer == HID.consumerKeyboardToggle ? 0x01
                    : consumer == HID.consumerVolumeUp ? 0x02
                    : consumer == HID.consumerVolumeDown ? 0x04 : 0
                send(Data([keyMod, 0, keyCode, 0, 0, 0, 0, 0, osk]), on: kb, to: targets)
            }
        }
        let anyContact = contacts.contains { $0 != nil }
        // 손가락이 닿아 있는 동안은 움직이지 않아도 계속 보낸다 (가이드 예시는 60Hz).
        guard tpDirty || anyContact || (mouseOnPad && mouseFingers.busy) else { return }
        tpDirty = false

        // 커서를 화면 끝으로 보내는 가짜 손가락이 남아 있으면 그걸 먼저 보내고, 진짜 손가락은 쉰다.
        if !homingFrames.isEmpty, tpSubscribed, let tp = tpChar {
            let frame = homingFrames.removeFirst()
            mouseFingers.dropMotion()
            send(encodeTouchpad(flip: false, contacts: frame, pressed: buttons), on: tp, to: targets)
            if !homingFrames.isEmpty { tpDirty = true }
            // 가짜 손가락이 끝나면 지금 닿아 있는 진짜 손가락은 새로 닿은 것처럼 다시 시작한다.
            if homingFrames.isEmpty {
                for i in 0..<HID.maxContacts { contacts[i]?.reported = false }
            }
            return
        }

        if tpSubscribed, let tp = tpChar, flushMouse(tp) { return }

        // 아이패드는 이 형식에서 위아래를 반대로 읽어서 기본으로 뒤집는다.
        if tpSubscribed, surfaceOn || buttons != 0, let tp = tpChar {
            let h = activeHost
            let flip = HostSettings.flipY(h?.id.uuidString, isWindows: h?.isWindows ?? false)
            send(encodeTouchpad(flip: flip), on: tp, to: targets)
        }

        // 뗀 손가락 정리
        for i in 0..<HID.maxContacts {
            guard let c = contacts[i] else { continue }
            if !c.down {
                contacts[i] = nil
            } else {
                contacts[i]?.reported = true
                if c.liftAfterSend { contacts[i]?.down = false }
            }
        }
        // 마지막 손가락을 뗀 뒤 빈 보고서를 한 번 더 보내서 정리한다.
        if !contacts.contains(where: { $0 != nil }) && anyContact { tpDirty = true }
    }

    /// 지금 손가락 상태를 보고서 바이트로. flip이면 위아래를 뒤집는다.
    private func encodeTouchpad(flip: Bool) -> Data {
        encodeTouchpad(flip: flip, contacts: contacts, pressed: buttons)
    }

    private func encodeTouchpad(flip: Bool, contacts: [Contact?], pressed: UInt8) -> Data {
        let scan = UInt16(truncatingIfNeeded: Int(CACurrentMediaTime() * 10_000))
        var d = Data([UInt8(scan & 0xFF), UInt8(scan >> 8), pressed & 0x03])
        // 겸용 형식은 윈도우가 앞에서부터 contact count개만 읽으므로 닿은 손가락을 앞으로 모은다.
        let order: [Int] = unifiedPad
            ? (0..<HID.maxContacts).filter { contacts[$0] != nil } + (0..<HID.maxContacts).filter { contacts[$0] == nil }
            : Array(0..<HID.maxContacts)
        let count = UInt8(contacts.filter { $0 != nil }.count)
        for i in order {
            guard let c = contacts[i] else {
                d.append(contentsOf: [0, 0, 0, 0])
                continue
            }
            let y = flip ? UInt16(HID.touchpadMaxY) - c.y : c.y
            let tip: UInt8 = c.down ? 1 : 0
            let flags = tip | (1 << 1) | (UInt8(i) << 2)   // tip, confidence, 손가락 번호
            d.append(flags)
            d.append(UInt8(c.x & 0xFF))
            d.append(UInt8((c.x >> 8) & 0x0F) | UInt8((y & 0x0F) << 4))
            d.append(UInt8((y >> 4) & 0xFF))
        }
        if unifiedPad { d.append(count) }
        return d
    }

    private func send(_ data: Data, on ch: CBMutableCharacteristic, to centrals: [CBCentral]? = nil) {
        guard let manager = manager, manager.state == .poweredOn else { return }
        guard canSend else { enqueue(data, ch, centrals); return }
        canSend = manager.updateValue(data, for: ch, onSubscribedCentrals: centrals)
        if !canSend { enqueue(data, ch, centrals) }
    }

    /// 보내지 못한 보고서를 쌓는다. 같은 특성의 마지막 값만 남기되,
    /// 키 입력은 순서가 중요해서 몇 개까지는 그대로 둔다.
    private func enqueue(_ data: Data, _ ch: CBMutableCharacteristic, _ centrals: [CBCentral]?) {
        if ch === tpChar {
            // 손가락 위치는 최신 것 하나만 의미가 있다. 밀린 옛 위치를 다 버려서
            // 두 기기에 붙어 있을 때 커서가 늦게 따라오는 걸 막는다.
            // 다른 기기로 갈 것은 남긴다. 넘어가기 직전의 "손가락 뗌"이 지워지면 그 기기에 손가락이 남는다.
            queued.removeAll { $0.1 === tpChar && $0.2?.first?.identifier == centrals?.first?.identifier }
            queued.append((data, ch, centrals))
        } else {
            queued.append((data, ch, centrals))
            if queued.count > 16 { queued.removeFirst(queued.count - 16) }
        }
    }

    // MARK: - GATT 구성

    private func makeChar(_ uuid: CBUUID,
                          _ props: CBCharacteristicProperties,
                          _ perms: CBAttributePermissions) -> CBMutableCharacteristic {
        // 값은 nil로 두고 읽기 요청 때 돌려준다. 값을 미리 넣으면 읽기 전용만 허용돼서
        // notify/write 속성과 함께 쓰면 add(service)에서 앱이 바로 죽는다.
        CBMutableCharacteristic(type: uuid, properties: props, value: nil, permissions: perms)
    }

    private func buildServices() -> [CBMutableService] {
        let encRead: CBAttributePermissions = [.readable, .readEncryptionRequired]
        let encRW: CBAttributePermissions = [.readable, .writeable,
                                             .readEncryptionRequired, .writeEncryptionRequired]

        let info = makeChar(HID.hidInformation, [.read], encRead)
        let control = makeChar(HID.controlPoint, [.write, .writeWithoutResponse], [.writeable, .writeEncryptionRequired])
        let map = makeChar(HID.reportMap, [.read], encRead)
        let mode = makeChar(HID.protocolMode, [.read, .write], encRW)

        let hid = CBMutableService(type: HID.service, primary: true)
        if touchpadMode {
            let kb = makeChar(HID.report, [.read, .notify], encRead)
            kb.descriptors = [CBMutableDescriptor(type: HID.reportReference, value: Data([0x01, 0x01]))]
            let tp = makeChar(HID.report, [.read, .notify], encRead)
            tp.descriptors = [CBMutableDescriptor(type: HID.reportReference, value: Data([0x03, 0x01]))]
            let feat = makeChar(HID.report, [.read, .write], encRW)
            feat.descriptors = [CBMutableDescriptor(type: HID.reportReference, value: Data([0x03, 0x03]))]
            kbChar = kb
            tpChar = tp
            tpFeatureChar = feat
            reportChar = nil
            bootChar = nil
            hid.characteristics = [info, control, map, mode, kb, tp, feat]
            if unifiedPad {
                func feature(_ id: UInt8) -> CBMutableCharacteristic {
                    let c = makeChar(HID.report, [.read, .write], encRW)
                    c.descriptors = [CBMutableDescriptor(type: HID.reportReference, value: Data([id, 0x03]))]
                    return c
                }
                let maxC = feature(HID.ridMaxCount), hqa = feature(HID.ridHQA)
                let im = feature(HID.ridInputMode), sw = feature(HID.ridSwitch)
                maxCountChar = maxC; hqaChar = hqa; inputModeChar = im; switchChar = sw
                hid.characteristics = [info, control, map, mode, kb, tp, feat, maxC, hqa, im, sw]
            } else {
                maxCountChar = nil; hqaChar = nil; inputModeChar = nil; switchChar = nil
            }
        } else {
            let report = makeChar(HID.report, [.read, .notify], encRead)
            report.descriptors = [CBMutableDescriptor(type: HID.reportReference,
                                                      value: HID.reportReferenceValue)]
            let boot = makeChar(HID.bootMouseInput, [.read, .notify], encRead)
            reportChar = report
            bootChar = boot
            kbChar = nil
            tpChar = nil
            tpFeatureChar = nil
            hid.characteristics = [info, control, map, mode, report, boot]
        }

        let dis = CBMutableService(type: HID.deviceInformation, primary: true)
        dis.characteristics = [
            makeChar(HID.manufacturerName, [.read], [.readable]),
            makeChar(HID.modelNumber, [.read], [.readable]),
            makeChar(HID.firmwareRevision, [.read], [.readable]),
            makeChar(HID.pnpID, [.read], [.readable])
        ]

        let bas = CBMutableService(type: HID.batteryService, primary: true)
        bas.characteristics = [makeChar(HID.batteryLevel, [.read, .notify], [.readable])]

        var services = [hid, dis, bas]
        if touchpadMode {
            let cmd = makeChar(HID.helperCmd, [.write, .writeWithoutResponse],
                               [.writeable, .writeEncryptionRequired])
            let evt = makeChar(HID.helperEvt, [.notify], encRead)
            helperCmdChar = cmd
            helperEvtChar = evt
            let helper = CBMutableService(type: HID.helperService, primary: true)
            helper.characteristics = [cmd, evt]
            services.append(helper)
        } else {
            helperCmdChar = nil
            helperEvtChar = nil
        }
        return services
    }

    private func addNextService() {
        guard let manager = manager else { return }
        if pendingServices.isEmpty {
            advertise()
            return
        }
        manager.add(pendingServices.removeFirst())
    }

    private func advertise() {
        guard let manager = manager, manager.state == .poweredOn else { return }
        if case .serviceRejected = state { return }
        manager.stopAdvertising()
        manager.startAdvertising([
            CBAdvertisementDataLocalNameKey: "Trackpad",
            CBAdvertisementDataServiceUUIDsKey: HID.advertisedUUIDs
        ])
    }

    private func readValue(_ ch: CBCharacteristic) -> Data? {
        if touchpadMode {
            if ch === kbChar { return Data(repeating: 0, count: 9) }
            if ch === tpChar { return Data(repeating: 0, count: HID.touchpadReportLength + (unifiedPad ? 1 : 0)) }
            if ch === tpFeatureChar { return HID.touchpadFeature(surfaceOn: surfaceOn) }
            if ch === maxCountChar { return Data([UInt8(HID.maxContacts) | (0 << 4)]) }  // 패드 종류 0 = 누르는 클릭패드
            if ch === hqaChar { return HID.ptpCertificationBlob }
            if ch === inputModeChar { return Data([inputMode]) }
            if ch === switchChar { return Data([0x03]) }
            if HID.short(ch.uuid) == "2A4B" {
                return HID.keyboardReportMapWithID + (unifiedPad ? HID.unifiedTouchpadReportMap : HID.touchpadReportMap)
            }
        }
        switch HID.short(ch.uuid) {
        case "2A4A": return HID.hidInformationValue
        case "2A4B": return keyboardEnabled
            ? HID.mouseReportMap + HID.keyboardReportMap + HID.consumerReportMap
            : HID.mouseReportMap
        case "2A4E": return Data([protocolMode])
        case "2A4D": return Data(repeating: 0, count: keyboardEnabled ? 15 : 5)
        case "2A33": return Data([0, 0, 0])
        case "2A29": return Data("Trackpad".utf8)
        case "2A24": return Data("TP-01".utf8)
        case "2A26": return Data("0.1.1".utf8)
        case "2A50": return HID.pnpIDValue
        case "2A19": return Data([100])
        default: return nil
        }
    }

    private func note(_ text: String) {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        log.append("\(f.string(from: Date()))  \(text)")
        if log.count > 60 { log.removeFirst(log.count - 60) }
    }
}

// MARK: - CBPeripheralManagerDelegate

extension HIDMouse: CBPeripheralManagerDelegate {

    func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        switch peripheral.state {
        case .poweredOn:
            note("블루투스 켜짐, 서비스 등록 시작")
            peripheral.removeAllServices()
            pendingServices = buildServices()
            addNextService()
        case .poweredOff:
            state = .bluetoothOff
            note("블루투스 꺼짐")
        case .unauthorized:
            state = .unauthorized
            note("블루투스 권한 없음")
        case .unsupported:
            state = .unsupported
            note("이 기기는 BLE 주변기기 모드를 지원하지 않음")
        default:
            break
        }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didAdd service: CBService, error: Error?) {
        let id = HID.short(service.uuid)
        if let error = error {
            note("서비스 \(id) 등록 실패: \(error.localizedDescription)")
            if id == "1812" {
                state = .serviceRejected(error.localizedDescription)
                pendingServices.removeAll()
                return
            }
        } else {
            note("서비스 \(id) 등록됨")
        }
        addNextService()
    }

    func peripheralManagerDidStartAdvertising(_ peripheral: CBPeripheralManager, error: Error?) {
        if let error = error {
            note("광고 실패: \(error.localizedDescription)")
            return
        }
        if state != .connected { state = .advertising }
        note("광고 시작. 아이패드 설정 > 블루투스에서 이 아이폰을 고르세요")
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveRead request: CBATTRequest) {
        note("읽기 요청 \(HID.short(request.characteristic.uuid)) offset \(request.offset)")
        guard let full = readValue(request.characteristic) else {
            peripheral.respond(to: request, withResult: .attributeNotFound)
            return
        }
        // 보고서 맵은 기본 MTU보다 길어서 offset을 나눠 읽는다. offset을 무시하면
        // 아이패드가 깨진 맵을 받고 마우스로 인정하지 않는다.
        guard request.offset <= full.count else {
            peripheral.respond(to: request, withResult: .invalidOffset)
            return
        }
        request.value = full.subdata(in: request.offset..<full.count)
        peripheral.respond(to: request, withResult: .success)
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]) {
        for r in requests where r.characteristic === helperCmdChar {
            if let v = r.value { handleHelper(v, from: r.central) }
        }
        for r in requests where r.characteristic === inputModeChar {
            markWindows(r.central)
            if let v = r.value?.first {
                inputMode = v
                note("윈도우 입력 모드 \(v) (3이면 정밀 터치패드)")
            }
        }
        for r in requests where r.characteristic === tpFeatureChar {
            if let v = r.value?.first {
                surfaceOn = (v & 0x01) != 0
                note("트랙패드 표면 \(surfaceOn ? "켜짐" : "꺼짐(클릭만)")")
            }
        }
        for r in requests where HID.short(r.characteristic.uuid) == "2A4E" {
            if let v = r.value?.first {
                protocolMode = v == 0 ? 0 : 1
                note("프로토콜 모드: \(protocolMode == 0 ? "Boot" : "Report")")
            }
        }
        if let first = requests.first, first.characteristic.properties.contains(.write) {
            peripheral.respond(to: first, withResult: .success)
        }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral,
                           didSubscribeTo characteristic: CBCharacteristic) {
        if characteristic === reportChar { reportSubscribed = true }
        if characteristic === bootChar { bootSubscribed = true }
        if characteristic === kbChar { kbSubscribed = true }
        if characteristic === helperEvtChar {
            helperCentral = central
            helperConnected = true
            markWindows(central)
            note("PC 도우미 연결됨")
            notifyHelperActive()
            if UserDefaults.standard.object(forKey: "clipShare") as? Bool ?? true { photoLink.start() }
            return
        }
        if characteristic === tpChar {
            tpSubscribed = true
            if !hosts.contains(where: { $0.id == central.identifier }) {
                let h = Host(id: central.identifier, central: central,
                             isWindows: hostNames[central.identifier.uuidString] == "PC")
                let isNew = !knownHostIDs.contains(h.id.uuidString)
                hosts.append(h)
                remember(h)
                if isNew && waitingForNewHost {
                    cancelWaiting()
                    activeHostID = h.id
                    note("새 기기 연결됨")
                }
                if activeHostID == nil { activeHostID = central.identifier }
            }
        }
        state = .connected
        let which = characteristic === tpChar ? "트랙패드" : characteristic === kbChar ? "키보드" : HID.short(characteristic.uuid)
        note("연결됨 (\(which) 구독, 한 번에 \(central.maximumUpdateValueLength)바이트)")
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral,
                           didUnsubscribeFrom characteristic: CBCharacteristic) {
        if characteristic === reportChar { reportSubscribed = false }
        if characteristic === bootChar { bootSubscribed = false }
        if characteristic === kbChar { kbSubscribed = false }
        if characteristic === helperEvtChar {
            helperConnected = false
            helperCentral = nil
            pcEdge = 0
            endMouse()
            note("PC 도우미 끊김")
            return
        }
        if characteristic === tpChar {
            hosts.removeAll { $0.id == central.identifier }
            if activeHostID == central.identifier { activeHostID = hosts.first?.id }
            tpSubscribed = !hosts.isEmpty
        }
        if !reportSubscribed && !bootSubscribed && !kbSubscribed && !tpSubscribed {
            state = .advertising
            note("연결 끊김")
        }
    }

    func peripheralManagerIsReady(toUpdateSubscribers peripheral: CBPeripheralManager) {
        canSend = true
        while canSend, !queued.isEmpty {
            let q = queued.removeFirst()
            send(q.0, on: q.1, to: q.2)
        }
    }
}

// MARK: - HID 규격 값

enum HID {
    static func sig(_ hex: String) -> CBUUID {
        CBUUID(string: "0000\(hex)-0000-1000-8000-00805F9B34FB")
    }

    static func short(_ uuid: CBUUID) -> String {
        let s = uuid.uuidString.uppercased()
        if s.count == 4 { return s }
        if s.hasPrefix("0000"), s.hasSuffix("-0000-1000-8000-00805F9B34FB") {
            let start = s.index(s.startIndex, offsetBy: 4)
            let end = s.index(s.startIndex, offsetBy: 8)
            return String(s[start..<end])
        }
        return s
    }

    // GATT 등록용 (128비트)
    static let service = sig("1812")
    static let deviceInformation = sig("180A")
    static let batteryService = sig("180F")

    static let hidInformation = sig("2A4A")
    static let reportMap = sig("2A4B")
    static let controlPoint = sig("2A4C")
    static let report = sig("2A4D")
    static let protocolMode = sig("2A4E")
    static let bootMouseInput = sig("2A33")
    static let reportReference = sig("2908")
    static let manufacturerName = sig("2A29")
    static let modelNumber = sig("2A24")
    static let firmwareRevision = sig("2A26")
    static let pnpID = sig("2A50")
    static let batteryLevel = sig("2A19")

    // PC 도우미용 자체 서비스
    static let helperService = CBUUID(string: "7A1C0001-5A4E-4F3B-9C2D-6B8E1F2A3C4D")
    static let helperCmd = CBUUID(string: "7A1C0002-5A4E-4F3B-9C2D-6B8E1F2A3C4D")
    static let helperEvt = CBUUID(string: "7A1C0003-5A4E-4F3B-9C2D-6B8E1F2A3C4D")

    // 광고용 (16비트)
    static let advertisedUUIDs: [CBUUID] = [CBUUID(string: "1812"), CBUUID(string: "180F"), CBUUID(string: "180A")]

    /// HID 1.11, 국가코드 0, 플래그 RemoteWake|NormallyConnectable
    static let hidInformationValue = Data([0x11, 0x01, 0x00, 0x02])
    /// Report ID 0, Input
    static let reportReferenceValue = Data([0x00, 0x01])
    /// USB 벤더 ID 소스, 임의 VID/PID, 버전 1.0
    static let pnpIDValue = Data([0x02, 0x34, 0x12, 0x01, 0x00, 0x00, 0x01])

    /// 버튼 3개 + X + Y + 세로 휠 + 가로 휠(AC Pan). Report ID 없음, 5바이트.
    static let mouseReportMap = Data([
        0x05, 0x01,       // Usage Page (Generic Desktop)
        0x09, 0x02,       // Usage (Mouse)
        0xA1, 0x01,       // Collection (Application)
        0x09, 0x01,       //   Usage (Pointer)
        0xA1, 0x00,       //   Collection (Physical)
        0x05, 0x09,       //     Usage Page (Button)
        0x19, 0x01,       //     Usage Minimum (1)
        0x29, 0x03,       //     Usage Maximum (3)
        0x15, 0x00,       //     Logical Minimum (0)
        0x25, 0x01,       //     Logical Maximum (1)
        0x95, 0x03,       //     Report Count (3)
        0x75, 0x01,       //     Report Size (1)
        0x81, 0x02,       //     Input (Data, Var, Abs)
        0x95, 0x01,       //     Report Count (1)
        0x75, 0x05,       //     Report Size (5)
        0x81, 0x03,       //     Input (Const) padding
        0x05, 0x01,       //     Usage Page (Generic Desktop)
        0x09, 0x30,       //     Usage (X)
        0x09, 0x31,       //     Usage (Y)
        0x09, 0x38,       //     Usage (Wheel)
        0x15, 0x81,       //     Logical Minimum (-127)
        0x25, 0x7F,       //     Logical Maximum (127)
        0x75, 0x08,       //     Report Size (8)
        0x95, 0x03,       //     Report Count (3)
        0x81, 0x06,       //     Input (Data, Var, Rel)
        0x05, 0x0C,       //     Usage Page (Consumer)
        0x0A, 0x38, 0x02, //     Usage (AC Pan)
        0x15, 0x81,       //     Logical Minimum (-127)
        0x25, 0x7F,       //     Logical Maximum (127)
        0x75, 0x08,       //     Report Size (8)
        0x95, 0x01,       //     Report Count (1)
        0x81, 0x06,       //     Input (Data, Var, Rel)
        0xC0,             //   End Collection
        0xC0              // End Collection
    ])

    /// 단축키용 키보드. Report ID 없이 마우스 5바이트 뒤에 8바이트가 이어진다:
    /// [modifier, reserved, key1..key6]
    static let keyboardReportMap = Data([
        0x05, 0x01,       // Usage Page (Generic Desktop)
        0x09, 0x06,       // Usage (Keyboard)
        0xA1, 0x01,       // Collection (Application)
        0x05, 0x07,       //   Usage Page (Keyboard)
        0x19, 0xE0,       //   Usage Minimum (Left Control)
        0x29, 0xE7,       //   Usage Maximum (Right GUI)
        0x15, 0x00,       //   Logical Minimum (0)
        0x25, 0x01,       //   Logical Maximum (1)
        0x75, 0x01,       //   Report Size (1)
        0x95, 0x08,       //   Report Count (8)
        0x81, 0x02,       //   Input (Data, Var, Abs) modifiers
        0x95, 0x01,       //   Report Count (1)
        0x75, 0x08,       //   Report Size (8)
        0x81, 0x01,       //   Input (Const) reserved
        0x95, 0x06,       //   Report Count (6)
        0x75, 0x08,       //   Report Size (8)
        0x15, 0x00,       //   Logical Minimum (0)
        0x25, 0x65,       //   Logical Maximum (101)
        0x05, 0x07,       //   Usage Page (Keyboard)
        0x19, 0x00,       //   Usage Minimum (0)
        0x29, 0x65,       //   Usage Maximum (101)
        0x81, 0x00,       //   Input (Data, Array) keys
        0xC0              // End Collection
    ])

    /// 홈 같은 시스템 키. 키보드 8바이트 뒤에 16비트 usage 하나(2바이트)가 이어진다.
    static let consumerReportMap = Data([
        0x05, 0x0C,       // Usage Page (Consumer)
        0x09, 0x01,       // Usage (Consumer Control)
        0xA1, 0x01,       // Collection (Application)
        0x15, 0x00,       //   Logical Minimum (0)
        0x26, 0xFF, 0x03, //   Logical Maximum (1023)
        0x19, 0x00,       //   Usage Minimum (0)
        0x2A, 0xFF, 0x03, //   Usage Maximum (1023)
        0x75, 0x10,       //   Report Size (16)
        0x95, 0x01,       //   Report Count (1)
        0x81, 0x00,       //   Input (Data, Array)
        0xC0              // End Collection
    ])

    static let consumerHome: UInt16 = 0x0223   // AC Home

    // MARK: 트랙패드 모드 (애플 액세서리 설계 가이드 14.2, 14.3.2 예시를 따름)

    /// 보고서 길이 제한(기본 20바이트) 안에 들어가게 손가락 4개까지만 보낸다.
    static let maxContacts = 4
    /// 좌표 단위 0.1mm. 200mm x 200mm 가상 패드. 아이폰 터치 영역은 가운데에
    /// 설정 배율만큼 늘려서 놓는다 (배율은 다시 페어링 없이 바꿀 수 있다).
    static let touchpadMaxX = 2000
    static let touchpadMaxY = 2000
    /// 스캔 시간 2 + 버튼 1 + 손가락당 4
    static let touchpadReportLength = 3 + maxContacts * 4

    // 윈도우 겸용 형식의 Report ID
    static let ridMaxCount: UInt8 = 4
    static let ridHQA: UInt8 = 5
    static let ridInputMode: UInt8 = 6
    static let ridSwitch: UInt8 = 7

    /// 마이크로소프트가 인증 전 장치용으로 공개한 기본 인증 데이터(256바이트).
    /// 윈도우 10 이상은 값이 서명되지 않아도 이 보고서가 있기만 하면 된다.
    static let ptpCertificationBlob = Data([
        0xfc, 0x28, 0xfe, 0x84, 0x40, 0xcb, 0x9a, 0x87, 0x0d, 0xbe, 0x57, 0x3c, 0xb6, 0x70, 0x09, 0x88, 0x07,
        0x97, 0x2d, 0x2b, 0xe3, 0x38, 0x34, 0xb6, 0x6c, 0xed, 0xb0, 0xf7, 0xe5, 0x9c, 0xf6, 0xc2, 0x2e, 0x84,
        0x1b, 0xe8, 0xb4, 0x51, 0x78, 0x43, 0x1f, 0x28, 0x4b, 0x7c, 0x2d, 0x53, 0xaf, 0xfc, 0x47, 0x70, 0x1b,
        0x59, 0x6f, 0x74, 0x43, 0xc4, 0xf3, 0x47, 0x18, 0x53, 0x1a, 0xa2, 0xa1, 0x71, 0xc7, 0x95, 0x0e, 0x31,
        0x55, 0x21, 0xd3, 0xb5, 0x1e, 0xe9, 0x0c, 0xba, 0xec, 0xb8, 0x89, 0x19, 0x3e, 0xb3, 0xaf, 0x75, 0x81,
        0x9d, 0x53, 0xb9, 0x41, 0x57, 0xf4, 0x6d, 0x39, 0x25, 0x29, 0x7c, 0x87, 0xd9, 0xb4, 0x98, 0x45, 0x7d,
        0xa7, 0x26, 0x9c, 0x65, 0x3b, 0x85, 0x68, 0x89, 0xd7, 0x3b, 0xbd, 0xff, 0x14, 0x67, 0xf2, 0x2b, 0xf0,
        0x2a, 0x41, 0x54, 0xf0, 0xfd, 0x2c, 0x66, 0x7c, 0xf8, 0xc0, 0x8f, 0x33, 0x13, 0x03, 0xf1, 0xd3, 0xc1, 0x0b,
        0x89, 0xd9, 0x1b, 0x62, 0xcd, 0x51, 0xb7, 0x80, 0xb8, 0xaf, 0x3a, 0x10, 0xc1, 0x8a, 0x5b, 0xe8, 0x8a,
        0x56, 0xf0, 0x8c, 0xaa, 0xfa, 0x35, 0xe9, 0x42, 0xc4, 0xd8, 0x55, 0xc3, 0x38, 0xcc, 0x2b, 0x53, 0x5c,
        0x69, 0x52, 0xd5, 0xc8, 0x73, 0x02, 0x38, 0x7c, 0x73, 0xb6, 0x41, 0xe7, 0xff, 0x05, 0xd8, 0x2b, 0x79,
        0x9a, 0xe2, 0x34, 0x60, 0x8f, 0xa3, 0x32, 0x1f, 0x09, 0x78, 0x62, 0xbc, 0x80, 0xe3, 0x0f, 0xbd, 0x65,
        0x20, 0x08, 0x13, 0xc1, 0xe2, 0xee, 0x53, 0x2d, 0x86, 0x7e, 0xa7, 0x5a, 0xc5, 0xd3, 0x7d, 0x98, 0xbe,
        0x31, 0x48, 0x1f, 0xfb, 0xda, 0xaf, 0xa2, 0xa8, 0x6a, 0x89, 0xd6, 0xbf, 0xf2, 0xd3, 0x32, 0x2a, 0x9a,
        0xe4, 0xcf, 0x17, 0xb7, 0xb8, 0xf4, 0xe1, 0x33, 0x08, 0x24, 0x8b, 0xc4, 0x43, 0xa5, 0xe5, 0x24, 0xc2
    ])

    /// 아이패드용 터치패드 설명서에 윈도우 정밀 터치패드가 요구하는 항목을 더한 겸용 설명서.
    /// - 입력 보고서 끝에 Contact Count(1바이트)
    /// - 손가락 번호를 Contact Identifier(0x51)로
    /// - 기능 보고서: 최대 손가락 수·패드 종류(4), 인증 데이터(5)
    /// - 설정 컬렉션: 입력 모드(6), 표면·버튼 스위치(7)
    static let unifiedTouchpadReportMap: Data = {
        var d = [UInt8](touchpadReportMap)
        // 손가락 번호 usage를 Transducer Index(0x38)에서 Contact Identifier(0x51)로 바꾼다.
        var i = 0
        while i + 1 < d.count {
            if d[i] == 0x09 && d[i + 1] == 0x38 { d[i + 1] = 0x51 }
            i += 1
        }
        d.removeLast()   // Touch Pad 컬렉션의 End Collection을 잠시 뺀다
        d += [
            0x05, 0x0D,                   //   Usage Page (Digitizer)
            0x15, 0x00,                   //   Logical Minimum (0)
            0x25, 0x7F,                   //   Logical Maximum (127)
            0x45, 0x00,                   //   Physical Maximum (0)
            0x55, 0x00,                   //   Unit Exponent (0)
            0x65, 0x00,                   //   Unit (None)
            0x09, 0x54,                   //   Usage (Contact Count)
            0x75, 0x08,                   //   Report Size (8)
            0x95, 0x01,                   //   Report Count (1)
            0x81, 0x02,                   //   Input (Data, Var, Abs)
            0x85, ridMaxCount,            //   Report ID (4)
            0x09, 0x55,                   //   Usage (Contact Count Maximum)
            0x09, 0x59,                   //   Usage (Pad Type)
            0x75, 0x04,                   //   Report Size (4)
            0x95, 0x02,                   //   Report Count (2)
            0x25, 0x0F,                   //   Logical Maximum (15)
            0xB1, 0x02,                   //   Feature (Data, Var, Abs)
            0x06, 0x00, 0xFF,             //   Usage Page (Vendor Defined)
            0x85, ridHQA,                 //   Report ID (5)
            0x09, 0xC5,                   //   Usage (0xC5) 인증 상태
            0x26, 0xFF, 0x00,             //   Logical Maximum (255)
            0x75, 0x08,                   //   Report Size (8)
            0x96, 0x00, 0x01,             //   Report Count (256)
            0xB1, 0x02,                   //   Feature (Data, Var, Abs)
            0xC0,                         // End Collection
            0x05, 0x0D,                   // Usage Page (Digitizer)
            0x09, 0x0E,                   // Usage (Configuration)
            0xA1, 0x01,                   // Collection (Application)
            0x85, ridInputMode,           //   Report ID (6)
            0x09, 0x22,                   //   Usage (Finger)
            0xA1, 0x02,                   //   Collection (Logical)
            0x09, 0x52,                   //     Usage (Input Mode)
            0x15, 0x00,                   //     Logical Minimum (0)
            0x25, 0x0A,                   //     Logical Maximum (10)
            0x75, 0x08,                   //     Report Size (8)
            0x95, 0x01,                   //     Report Count (1)
            0xB1, 0x02,                   //     Feature (Data, Var, Abs)
            0xC0,                         //   End Collection
            0x09, 0x22,                   //   Usage (Finger)
            0xA1, 0x00,                   //   Collection (Physical)
            0x85, ridSwitch,              //     Report ID (7)
            0x09, 0x57,                   //     Usage (Surface Switch)
            0x09, 0x58,                   //     Usage (Button Switch)
            0x75, 0x01,                   //     Report Size (1)
            0x95, 0x02,                   //     Report Count (2)
            0x25, 0x01,                   //     Logical Maximum (1)
            0xB1, 0x02,                   //     Feature (Data, Var, Abs)
            0x95, 0x06,                   //     Report Count (6)
            0xB1, 0x03,                   //     Feature (Const)
            0xC0,                         //   End Collection
            0xC0                          // End Collection
        ]
        return Data(d)
    }()

    /// 화면 키보드 켜고 끄기 (AL Keyboard Layout, 애플 가이드 표 14-3)
    static let consumerKeyboardToggle: UInt16 = 0x01AE
    static let consumerVolumeUp: UInt16 = 0x00E9
    static let consumerVolumeDown: UInt16 = 0x00EA

    /// Report ID 1을 붙인 키보드. 가이드는 모든 보고서에 Report ID를 요구한다.
    /// 끝에 화면 키보드 토글·볼륨 업·볼륨 다운 3비트 + 패딩 5비트를 붙여 9바이트가 된다.
    static let keyboardReportMapWithID: Data = {
        var d = keyboardReportMap
        d.insert(contentsOf: [0x85, 0x01], at: 6)   // Collection(Application) 바로 뒤
        d.removeLast()                              // End Collection 잠시 빼기
        d.append(contentsOf: [
            0x05, 0x0C,       //   Usage Page (Consumer)
            0x15, 0x00,       //   Logical Minimum (0)
            0x25, 0x01,       //   Logical Maximum (1)
            0x0A, 0xAE, 0x01, //   Usage (AL Keyboard Layout) 화면 키보드 토글
            0x09, 0xE9,       //   Usage (Volume Increment)
            0x09, 0xEA,       //   Usage (Volume Decrement)
            0x75, 0x01,       //   Report Size (1)
            0x95, 0x03,       //   Report Count (3)
            0x81, 0x02,       //   Input (Data, Var, Abs)
            0x95, 0x05,       //   Report Count (5)
            0x81, 0x03,       //   Input (Const) padding
            0xC0              // End Collection
        ])
        return d
    }()

    /// Surface Switch(1비트) + Report Rate(15비트, 60Hz)
    static func touchpadFeature(surfaceOn: Bool) -> Data {
        let v: UInt16 = (surfaceOn ? 1 : 0) | (60 << 1)
        return Data([UInt8(v & 0xFF), UInt8(v >> 8)])
    }

    static let touchpadReportMap: Data = {
        func le16(_ v: Int) -> [UInt8] { [UInt8(v & 0xFF), UInt8(v >> 8)] }
        var d: [UInt8] = [
            0x05, 0x0D,                   // Usage Page (Digitizer)
            0x09, 0x05,                   // Usage (Touch Pad)
            0xA1, 0x01,                   // Collection (Application)
            0x85, 0x03,                   //   Report ID (3)
            0x15, 0x00,                   //   Logical Minimum (0)
            0x27, 0xFF, 0xFF, 0x00, 0x00, //   Logical Maximum (65535)
            0x09, 0x56,                   //   Usage (Scan Time)
            0x75, 0x10,                   //   Report Size (16)
            0x95, 0x01,                   //   Report Count (1)
            0x81, 0x02,                   //   Input (Data, Var, Abs)
            0x25, 0x01,                   //   Logical Maximum (1)
            0x75, 0x01,                   //   Report Size (1)
            0x09, 0x57,                   //   Usage (Surface Switch)
            0xB1, 0x02,                   //   Feature (Data, Var, Abs)
            0x26, 0xFF, 0x7F,             //   Logical Maximum (32767)
            0x75, 0x0F,                   //   Report Size (15)
            0x09, 0xA1,                   //   Usage (Report Rate)
            0xB1, 0x02,                   //   Feature (Data, Var, Abs)
            0x05, 0x09,                   //   Usage Page (Button)
            0x25, 0x01,                   //   Logical Maximum (1)
            0x19, 0x01,                   //   Usage Minimum (1)
            0x29, 0x02,                   //   Usage Maximum (2)
            0x95, 0x02,                   //   Report Count (2)
            0x75, 0x01,                   //   Report Size (1)
            0x81, 0x02,                   //   Input (Data, Var, Abs)
            0x95, 0x06,                   //   Report Count (6)
            0x81, 0x01,                   //   Input (Const) padding
        ]
        let xMax = le16(touchpadMaxX)
        let yMax = le16(touchpadMaxY)
        for _ in 0..<maxContacts {
            let head: [UInt8] = [
                0x05, 0x0D,               //   Usage Page (Digitizer)
                0x09, 0x22,               //   Usage (Finger)
                0xA1, 0x00,               //   Collection (Physical)
                0x45, 0x00,               //     Physical Maximum (0)
                0x55, 0x00,               //     Unit Exponent (0)
                0x65, 0x00,               //     Unit (None)
                0x25, 0x01,               //     Logical Maximum (1)
                0x09, 0x42,               //     Usage (Tip Switch)
                0x09, 0x47,               //     Usage (Confidence)
                0x75, 0x01,               //     Report Size (1)
                0x95, 0x02,               //     Report Count (2)
                0x81, 0x02,               //     Input (Data, Var, Abs)
                0x09, 0x38,               //     Usage (Transducer Index)
                0x25, 0x05,               //     Logical Maximum (5)
                0x75, 0x06,               //     Report Size (6)
                0x95, 0x01,               //     Report Count (1)
                0x81, 0x02,               //     Input (Data, Var, Abs)
                0x05, 0x01,               //     Usage Page (Generic Desktop)
                0x35, 0x00,               //     Physical Minimum (0)
            ]
            d.append(contentsOf: head)
            d.append(0x46); d.append(contentsOf: xMax)   // Physical Maximum (0.1mm)
            d.append(0x26); d.append(contentsOf: xMax)   // Logical Maximum
            let xPart: [UInt8] = [
                0x75, 0x0C,               //     Report Size (12)
                0x55, 0x0E,               //     Unit Exponent (-2)
                0x65, 0x11,               //     Unit (cm)
                0x09, 0x30,               //     Usage (X)
                0x81, 0x02,               //     Input (Data, Var, Abs)
            ]
            d.append(contentsOf: xPart)
            d.append(0x46); d.append(contentsOf: yMax)
            d.append(0x26); d.append(contentsOf: yMax)
            let yPart: [UInt8] = [
                0x09, 0x31,               //     Usage (Y)
                0x81, 0x02,               //     Input (Data, Var, Abs)
                0xC0,                     //   End Collection
            ]
            d.append(contentsOf: yPart)
        }
        d.append(0xC0)                    // End Collection
        return Data(d)
    }()

    // 키 코드 (HID Usage)
    static let keyH: UInt8 = 0x0B
    static let keyTab: UInt8 = 0x2B
    static let keyEqual: UInt8 = 0x2E
    static let keyMinus: UInt8 = 0x2D
    static let modCommand: UInt8 = 0x08
    static let modControl: UInt8 = 0x01
    static let keyRight: UInt8 = 0x4F
    static let keyLeft: UInt8 = 0x50
    static let keyBracketLeft: UInt8 = 0x2F
    static let keyBracketRight: UInt8 = 0x30
    static let keyD: UInt8 = 0x07
    static let modAlt: UInt8 = 0x04
    static let modGUI: UInt8 = 0x08   // 맥·아이패드의 Command, 윈도우의 Win 키
}

/// 기기별 트랙패드 설정. 기기 ID를 붙인 키로 저장하고, 없으면 예전 공통 값을 쓴다.
enum HostSettings {
    static func key(_ name: String, _ id: String?) -> String {
        id.map { "\(name).\($0)" } ?? name
    }

    /// 가로·세로에 함께 곱하는 전체 감도
    static func speed(_ id: String?) -> Double {
        UserDefaults.standard.object(forKey: key("padSpeed", id)) as? Double ?? 1.0
    }

    static func gainX(_ id: String?) -> Double {
        let d = UserDefaults.standard
        return d.object(forKey: key("padGainX", id)) as? Double
            ?? d.object(forKey: "padGainX") as? Double ?? 2.5
    }

    static func gainY(_ id: String?) -> Double {
        let d = UserDefaults.standard
        return d.object(forKey: key("padGainY", id)) as? Double
            ?? d.object(forKey: "padGainY") as? Double ?? 0.8
    }

    /// 아이패드는 이 형식에서 위아래를 반대로 읽어서 기본으로 뒤집는다. 윈도우는 그대로.
    static func flipY(_ id: String?, isWindows: Bool) -> Bool {
        let d = UserDefaults.standard
        if let v = d.object(forKey: key("padFlipY", id)) as? Bool { return v }
        if isWindows { return false }
        return d.object(forKey: "padFlipYiPad") as? Bool ?? true
    }
}
