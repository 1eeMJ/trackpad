import Foundation
import CoreBluetooth
import QuartzCore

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

    // MARK: 설정값 (ContentView에서 바꿈)
    var sensitivity: Double = 1.6
    var scrollSpeed: Double = 1.0
    var invertScroll: Bool = false
    /// 키보드 단축키(확대·축소, 홈, 앱 전환)를 보내려면 HID 맵에 키보드를 같이 넣는다.
    /// 아이패드가 이 구성을 거부하면 끄고 다시 페어링한다. 바꾸면 다시 페어링해야 한다.
    var keyboardEnabled: Bool = UserDefaults.standard.object(forKey: "keyboardEnabled") as? Bool ?? true

    // MARK: 내부 상태
    private var manager: CBPeripheralManager?
    private var reportChar: CBMutableCharacteristic?
    private var bootChar: CBMutableCharacteristic?
    private var pendingServices: [CBMutableService] = []
    private var reportSubscribed = false
    private var bootSubscribed = false
    private var protocolMode: UInt8 = 1   // 1 = Report, 0 = Boot
    private var canSend = true
    private var queued: (Data, CBMutableCharacteristic)?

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
        guard keyboardEnabled, keyQueue.count < 24 else { return }
        // 수정키를 먼저 누르고, 키를 누르고, 키를 떼고, 수정키를 뗀다.
        // 한 보고서에 몰아 보내면 아이패드가 놓치는 경우가 있어서 프레임을 나눠 보낸다.
        if mod != 0 { keyQueue.append(KeyFrame(mod: mod, key: 0, consumer: 0, ticks: 2)) }
        keyQueue.append(KeyFrame(mod: mod, key: key, consumer: 0, ticks: 3))
        if mod != 0 { keyQueue.append(KeyFrame(mod: mod, key: 0, consumer: 0, ticks: 2)) }
        keyQueue.append(KeyFrame(mod: 0, key: 0, consumer: 0, ticks: 2))
    }

    /// 홈 같은 시스템 키(Consumer Control) 한 번 누르고 떼기.
    func pressConsumer(_ usage: UInt16) {
        guard keyboardEnabled, keyQueue.count < 24 else { return }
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
    }

    /// 키보드 포함 여부를 바꾼 뒤 서비스를 다시 등록한다.
    func setKeyboardEnabled(_ on: Bool) {
        guard on != keyboardEnabled else { return }
        keyboardEnabled = on
        UserDefaults.standard.set(on, forKey: "keyboardEnabled")
        guard let manager = manager, manager.state == .poweredOn else { return }
        note(on ? "제스처 단축키 켬. 아이패드에서 기기를 지우고 다시 페어링하세요"
                : "제스처 단축키 끔. 아이패드에서 기기를 지우고 다시 페어링하세요")
        manager.stopAdvertising()
        manager.removeAllServices()
        reportSubscribed = false
        bootSubscribed = false
        state = .idle
        pendingServices = buildServices()
        addNextService()
    }

    func setButton(_ mask: UInt8, down: Bool) {
        if down { buttons |= mask } else { buttons &= ~mask }
        buttonsDirty = true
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

    private func send(_ data: Data, on ch: CBMutableCharacteristic) {
        guard let manager = manager, manager.state == .poweredOn else { return }
        guard canSend else { queued = (data, ch); return }
        canSend = manager.updateValue(data, for: ch, onSubscribedCentrals: nil)
        if !canSend { queued = (data, ch) }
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

        let report = makeChar(HID.report, [.read, .notify], encRead)
        report.descriptors = [CBMutableDescriptor(type: HID.reportReference,
                                                  value: HID.reportReferenceValue)]
        let boot = makeChar(HID.bootMouseInput, [.read, .notify], encRead)
        reportChar = report
        bootChar = boot

        let hid = CBMutableService(type: HID.service, primary: true)
        hid.characteristics = [info, control, map, mode, report, boot]

        let dis = CBMutableService(type: HID.deviceInformation, primary: true)
        dis.characteristics = [
            makeChar(HID.manufacturerName, [.read], [.readable]),
            makeChar(HID.modelNumber, [.read], [.readable]),
            makeChar(HID.firmwareRevision, [.read], [.readable]),
            makeChar(HID.pnpID, [.read], [.readable])
        ]

        let bas = CBMutableService(type: HID.batteryService, primary: true)
        bas.characteristics = [makeChar(HID.batteryLevel, [.read, .notify], [.readable])]

        return [hid, dis, bas]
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

    private func readValue(_ uuid: CBUUID) -> Data? {
        switch HID.short(uuid) {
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
        guard let full = readValue(request.characteristic.uuid) else {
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
        state = .connected
        note("아이패드가 연결됨 (\(HID.short(characteristic.uuid)) 구독)")
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral,
                           didUnsubscribeFrom characteristic: CBCharacteristic) {
        if characteristic === reportChar { reportSubscribed = false }
        if characteristic === bootChar { bootSubscribed = false }
        if !reportSubscribed && !bootSubscribed {
            state = .advertising
            note("연결 끊김")
        }
    }

    func peripheralManagerIsReady(toUpdateSubscribers peripheral: CBPeripheralManager) {
        canSend = true
        if let q = queued {
            queued = nil
            send(q.0, on: q.1)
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
