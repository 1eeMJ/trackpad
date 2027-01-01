import SwiftUI

struct ContentView: View {
    @EnvironmentObject var mouse: HIDMouse
    @AppStorage("sensitivity") private var sensitivity: Double = 1.6
    @AppStorage("scrollSpeed") private var scrollSpeed: Double = 1.0
    @AppStorage("invertScroll") private var invertScroll: Bool = false
    @AppStorage("keyboardEnabled") private var keyboardEnabled: Bool = true
    @AppStorage("showClickButtons") private var showClickButtons: Bool = false
    @AppStorage("dimWhenIdle") private var dimWhenIdle: Bool = true
    @AppStorage("globeRemapped") private var globeRemapped: Bool = false
    @AppStorage("touchpadMode") private var touchpadMode: Bool = false
    @AppStorage("volumeStrip") private var volumeStrip: Bool = true
    @State private var showSettings = false

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Circle()
                    .fill(statusColor)
                    .frame(width: 10, height: 10)
                Text(statusText)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Spacer()
                if mouse.helperConnected {
                    Button {
                        mouse.togglePCBigCursor()
                    } label: {
                        Image(systemName: "cursorarrow.rays")
                    }
                    .padding(.trailing, 12)
                }
                if touchpadMode {
                    Button {
                        mouse.pressConsumer(HID.consumerKeyboardToggle)
                    } label: {
                        Image(systemName: "keyboard")
                    }
                    .padding(.trailing, 12)
                }
                Button {
                    showSettings = true
                } label: {
                    Image(systemName: "slider.horizontal.3")
                }
            }
            .padding(.horizontal, 4)

            if touchpadMode {
                HStack(spacing: 8) {
                    ForEach(Array(mouse.knownHostIDs.enumerated()), id: \.element) { i, id in
                        let active = mouse.activeHost?.id.uuidString == id
                        Button {
                            mouse.selectHost(id)
                            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                        } label: {
                            Text("\(i + 1) \(mouse.hostName(id))")
                                .font(.subheadline.bold())
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .tint(active ? .accentColor : .gray)
                        .opacity(mouse.isConnected(id) ? 1 : 0.4)
                    }
                    if mouse.knownHostIDs.count < 3 {
                        Button {
                            mouse.waitForNewHost()
                        } label: {
                            Image(systemName: "plus")
                        }
                        .buttonStyle(.bordered)
                    }
                }
            }

            if mouse.waitingForNewHost {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("연결 대기 중 · 새 기기에서 \"Trackpad\"를 찾아 연결하세요")
                        .font(.footnote)
                    Spacer()
                    Button("취소") { mouse.cancelWaiting() }
                        .font(.footnote)
                }
                .padding(10)
                .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 10))
            }

            HStack(spacing: 8) {
            TouchSurface(mouse: mouse)
                .overlay(alignment: .bottom) {
                    Text(touchpadMode
                         ? "트랙패드 모드 · 아이패드 트랙패드 제스처를 그대로 쓰세요\n가만히 누르고 있으면 꾹 누른 것처럼 클릭"
                         : "탭 클릭 · 탭 후 다시 눌러 드래그 · 두 손가락 탭 우클릭·스크롤·확대\n세 손가락 ↕ 확대·축소 ↔ 뒤로·앞으로 · 네 손가락 ↑ 홈 ↔ 앱 전환")
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.35))
                        .multilineTextAlignment(.center)
                        .padding(12)
                        .allowsHitTesting(false)
                }
                if touchpadMode && volumeStrip {
                    VolumeStrip(mouse: mouse)
                }
            }

            if showClickButtons {
                HStack(spacing: 10) {
                    Button { mouse.click(0x01) } label: {
                        Text("클릭").frame(maxWidth: .infinity, minHeight: 48)
                    }
                    Button { mouse.click(0x02) } label: {
                        Text("우클릭").frame(maxWidth: .infinity, minHeight: 48)
                    }
                }
                .buttonStyle(.bordered)
            }
        }
        .padding()
        .preferredColorScheme(.dark)
        .onAppear(perform: applySettings)
        .onChange(of: sensitivity) { _ in applySettings() }
        .onChange(of: scrollSpeed) { _ in applySettings() }
        .onChange(of: invertScroll) { _ in applySettings() }
        .onChange(of: keyboardEnabled) { on in mouse.setKeyboardEnabled(on) }
        .onChange(of: touchpadMode) { on in mouse.setTouchpadMode(on) }
        .onChange(of: showSettings) { open in IdleDimmer.shared.paused = open }
        .onChange(of: mouse.hostJumped) { _ in
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        }
        .onChange(of: dimWhenIdle) { on in IdleDimmer.shared.enabled = on }
        .sheet(isPresented: $showSettings) {
            SettingsView(sensitivity: $sensitivity,
                         scrollSpeed: $scrollSpeed,
                         invertScroll: $invertScroll,
                         keyboardEnabled: $keyboardEnabled,
                         showClickButtons: $showClickButtons,
                         dimWhenIdle: $dimWhenIdle,
                         globeRemapped: $globeRemapped,
                         touchpadMode: $touchpadMode)
                .environmentObject(mouse)
        }
    }

    private func applySettings() {
        mouse.sensitivity = sensitivity
        mouse.scrollSpeed = scrollSpeed
        mouse.invertScroll = invertScroll
    }

    private var statusText: String {
        switch mouse.state {
        case .idle: return "준비 중"
        case .bluetoothOff: return "블루투스를 켜 주세요"
        case .unauthorized: return "설정에서 블루투스 권한을 허용해 주세요"
        case .unsupported: return "이 기기는 지원하지 않습니다"
        case .serviceRejected: return "iOS가 마우스 서비스를 거부했습니다"
        case .advertising: return "아이패드 블루투스 설정에서 이 아이폰을 고르세요"
        case .connected: return "연결됨"
        }
    }

    private var statusColor: Color {
        switch mouse.state {
        case .connected: return .green
        case .advertising: return .yellow
        case .idle: return .gray
        default: return .red
        }
    }
}

struct SettingsView: View {
    @EnvironmentObject var mouse: HIDMouse
    @Binding var sensitivity: Double
    @Binding var scrollSpeed: Double
    @Binding var invertScroll: Bool
    @Binding var keyboardEnabled: Bool
    @Binding var showClickButtons: Bool
    @Binding var dimWhenIdle: Bool
    @Binding var globeRemapped: Bool
    @Binding var touchpadMode: Bool
    @AppStorage("hapticLevel") private var hapticLevel: Int = 1
    @AppStorage("volumeStrip") private var volumeStrip: Bool = true
    @AppStorage("padGainX") private var padGainX: Double = 2.5
    @AppStorage("padGainY") private var padGainY: Double = 0.8
    @AppStorage("padFlipYiPad") private var padFlipY: Bool = true
    @AppStorage("padFormat") private var padFormat: String = "apple"
    @State private var editingHost: String = ""
    @AppStorage("autoSwitch") private var autoSwitch: Bool = true
    @AppStorage("clipShare") private var clipShare: Bool = true
    @AppStorage("pcBigCursor") private var pcBigCursor: Double = 7
    @AppStorage("pcMouseSpeed") private var pcMouseSpeed: Double = 0.4
    @AppStorage("pcWheelSpeed") private var pcWheelSpeed: Double = 1.0
    @AppStorage("pcWheelInvert") private var pcWheelInvert: Bool = false
    @AppStorage("homePointer") private var homePointer: Bool = true
    @AppStorage("padIsLeft") private var padIsLeft: Bool = true
    @AppStorage("autoSwitchWidth") private var autoSwitchWidth: Double = 2500
    @AppStorage("host") private var host: String = "ipad"

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle("진짜 트랙패드 모드 (실험)", isOn: $touchpadMode)
                } footer: {
                    Text("마우스 대신 트랙패드 달린 키보드로 붙어서 손가락 위치를 그대로 보냅니다. 핀치, 세 손가락 홈, 앱 전환 같은 제스처를 아이패드가 직접 처리합니다. 켜고 끈 뒤에는 아이패드에서 기기를 지우고 다시 연결하세요. 아이패드 설정 > 일반 > 트랙패드에서 \"탭하여 클릭\"을 켜야 탭이 클릭이 됩니다. 아래 감도와 단축키 설정은 이 모드에서 쓰지 않습니다.")
                }
                if touchpadMode {
                    Section {
                        Toggle("화면 끝에서 자동 전환", isOn: $autoSwitch)
                        Toggle("아이패드가 PC 왼쪽에 있음", isOn: $padIsLeft)
                        Toggle("넘어갈 때 아이패드 커서를 끝으로 붙이기", isOn: $homePointer)
                        VStack(alignment: .leading) {
                            Text("화면 폭 추정 \(Int(autoSwitchWidth))")
                            Slider(value: $autoSwitchWidth, in: 800...6000, step: 100)
                        }
                        HStack {
                            Text("PC 도우미")
                            Spacer()
                            Text(mouse.helperConnected ? "연결됨" : "없음")
                                .foregroundStyle(mouse.helperConnected ? .green : .secondary)
                        }
                        Toggle("클립보드 공유 (글자)", isOn: $clipShare)
                        VStack(alignment: .leading) {
                            Text("PC 큰 커서 크기 \(Int(pcBigCursor))")
                            Slider(value: $pcBigCursor, in: 2...15, step: 1) { editing in
                                if !editing { mouse.setPCBigCursorLevel(Int(pcBigCursor)) }
                            }
                        }
                        .disabled(!mouse.helperConnected)
                        VStack(alignment: .leading) {
                            Text("PC 마우스 속도 \(pcMouseSpeed, specifier: "%.2f")")
                            Slider(value: $pcMouseSpeed, in: 0.1...1.5, step: 0.05)
                        }
                        VStack(alignment: .leading) {
                            Text("PC 마우스 휠 속도 \(pcWheelSpeed, specifier: "%.1f")배")
                            Slider(value: $pcWheelSpeed, in: 0.3...4.0, step: 0.1)
                        }
                        Toggle("PC 마우스 휠 방향 반대로", isOn: $pcWheelInvert)
                    } header: {
                        Text("두 기기 전환")
                    } footer: {
                        Text("아이패드와 PC가 같이 붙어 있고 패드 형식이 윈도우 겸용일 때 동작합니다. PC 도우미를 켜 두면 PC 쪽은 실제 커서 위치로 정확히 넘어가고, 아이패드 쪽은 손가락 움직임으로 추정합니다. 클립보드 공유도 PC 도우미가 있어야 동작합니다. 끝에 닿기도 전에 넘어가면 값을 올리고, 끝에서 한참 밀어야 넘어가면 내리세요. 위쪽 번호 버튼으로 언제든 직접 바꿀 수 있습니다.\n\nPC 마우스도 아이패드 쪽 화면 끝에서 더 밀면 아이패드로 넘어갑니다. 반대쪽으로 밀거나 PC에서 Ctrl+Alt+I를 누르면 돌아옵니다. 속도는 아이패드에서 움직일 때만 쓰입니다.")
                    }
                    Section {
                        Picker("패드 형식", selection: $padFormat) {
                            Text("아이패드 전용").tag("apple")
                            Text("윈도우 겸용 (실험)").tag("unified")
                        }
                        .onChange(of: padFormat) { _ in mouse.padFormatChanged() }
                        if mouse.knownHostIDs.isEmpty {
                            Text("기기가 연결되면 기기마다 감도를 따로 정할 수 있어요.")
                                .font(.footnote).foregroundStyle(.secondary)
                        } else {
                            Picker("설정할 기기", selection: $editingHost) {
                                ForEach(Array(mouse.knownHostIDs.enumerated()), id: \.element) { i, id in
                                    Text("\(i + 1) \(mouse.hostName(id))").tag(id)
                                }
                            }
                            .pickerStyle(.segmented)
                            if !editingHost.isEmpty {
                                HostPadSettings(id: editingHost,
                                                isWindows: mouse.hostName(editingHost) == "PC")
                                    .id(editingHost)
                            }
                        }
                    } header: {
                        Text("트랙패드 모드 감도")
                    } footer: {
                        Text("패드 형식을 바꾸면 연결한 기기에서 이 아이폰을 지우고 다시 연결해야 합니다. 윈도우 겸용은 윈도우 정밀 터치패드 항목을 더한 형식이라, 잘 되면 아이패드와 PC를 한 형식으로 같이 쓸 수 있습니다. 감도와 뒤집기는 기기마다 따로 저장되고, 다시 연결하지 않아도 바로 적용됩니다. 두 손가락 스크롤 방향만 반대라면 이 스위치 말고 아이패드 설정 > 일반 > 트랙패드 > 자연스러운 스크롤을 바꾸세요. 전체 속도는 아이패드 설정 > 일반 > 트랙패드 > 이동 속도에서도 바꿀 수 있어요.")
                    }
                }
                Section("감도") {
                    VStack(alignment: .leading) {
                        Text("커서 속도 \(sensitivity, specifier: "%.1f")배")
                        Slider(value: $sensitivity, in: 0.5...4.0, step: 0.1)
                    }
                    VStack(alignment: .leading) {
                        Text("스크롤 속도 \(scrollSpeed, specifier: "%.1f")배")
                        Slider(value: $scrollSpeed, in: 0.3...3.0, step: 0.1)
                    }
                    Toggle("스크롤 방향 반대로", isOn: $invertScroll)
                }
                Section("화면") {
                    Toggle("클릭·우클릭 버튼 보이기", isOn: $showClickButtons)
                    Toggle("20초 동안 안 쓰면 화면 어둡게", isOn: $dimWhenIdle)
                    Toggle("오른쪽 볼륨 막대 (트랙패드 모드)", isOn: $volumeStrip)
                    Picker("진동", selection: $hapticLevel) {
                        Text("끔").tag(0)
                        Text("약").tag(1)
                        Text("중").tag(2)
                        Text("강").tag(3)
                    }
                }
                Section {
                    Toggle("제스처 단축키 (확대, 홈, 앱 전환)", isOn: $keyboardEnabled)
                } footer: {
                    Text("마우스에 키보드를 함께 붙여 단축키를 보냅니다. 켜고 끈 뒤에는 아이패드에서 이 기기를 지우고 다시 연결해야 합니다. 연결이 안 되면 꺼 보세요.")
                }
                Section {
                    Picker("단축키 맞출 기기", selection: $host) {
                        Text("아이패드").tag("ipad")
                        Text("윈도우").tag("windows")
                    }
                    .pickerStyle(.segmented)
                } header: {
                    Text("단축키 맞출 기기")
                } footer: {
                    Text("커서·클릭·스크롤은 어느 쪽이든 그대로 됩니다. 제스처 단축키만 기기마다 달라서 고릅니다. 윈도우: 확대 Ctrl +/-, 뒤로·앞으로 Alt ←/→, 네 손가락 위 Win+D(바탕화면), 네 손가락 좌우 Alt+Tab.")
                }
                Section {
                    Toggle("아이패드에서 Control을 Globe로 바꿨어요", isOn: $globeRemapped)
                } footer: {
                    Text("켜면 네 손가락 위는 Globe+H(홈), 좌우는 Globe+←/→(이전·다음 앱)로 보냅니다. 아이패드 설정 > 일반 > 키보드 > 하드웨어 키보드 > 보조 키에서 Control 키를 Globe로 바꾼 경우에만 켜세요. 끄면 Command+H, Command+Tab을 씁니다.")
                }
                Section("다시 연결") {
                    Button("광고 다시 시작") { mouse.start() }
                    Button("번호 버튼 정리 (지금 연결된 기기만 남기기)") { mouse.forgetHosts() }
                    Text("다른 기기로 옮기거나 연결이 꼬였다면 아이패드에서 설정 > 손쉬운 사용 > 터치 > AssistiveTouch > 기기에서 이 아이폰을 지운 뒤 다시 연결하세요.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Section("기록") {
                    ForEach(Array(mouse.log.reversed().enumerated()), id: \.offset) { _, line in
                        Text(line).font(.caption.monospaced())
                    }
                }
            }
            .onAppear {
                if editingHost.isEmpty || !mouse.knownHostIDs.contains(editingHost) {
                    editingHost = mouse.activeHost?.id.uuidString ?? mouse.knownHostIDs.first ?? ""
                }
            }
            .navigationTitle("설정")
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}

/// 한 기기의 트랙패드 감도·뒤집기 설정
struct HostPadSettings: View {
    @AppStorage private var speed: Double
    @AppStorage private var gainX: Double
    @AppStorage private var gainY: Double
    @AppStorage private var flipY: Bool

    init(id: String, isWindows: Bool) {
        _speed = AppStorage(wrappedValue: HostSettings.speed(id), HostSettings.key("padSpeed", id))
        _gainX = AppStorage(wrappedValue: HostSettings.gainX(id), HostSettings.key("padGainX", id))
        _gainY = AppStorage(wrappedValue: HostSettings.gainY(id), HostSettings.key("padGainY", id))
        _flipY = AppStorage(wrappedValue: HostSettings.flipY(id, isWindows: isWindows),
                            HostSettings.key("padFlipY", id))
    }

    var body: some View {
        VStack(alignment: .leading) {
            Text("전체 감도 \(speed, specifier: "%.1f")배")
            Slider(value: $speed, in: 0.3...3.0, step: 0.1)
        }
        Toggle("위아래 뒤집기", isOn: $flipY)
        VStack(alignment: .leading) {
            Text("가로 움직임 \(gainX, specifier: "%.1f")배")
            Slider(value: $gainX, in: 0.5...4.0, step: 0.1)
        }
        VStack(alignment: .leading) {
            Text("세로 움직임 \(gainY, specifier: "%.1f")배")
            Slider(value: $gainY, in: 0.3...4.0, step: 0.1)
        }
    }
}


/// 트랙패드 오른쪽 바깥의 볼륨 막대. 위로 끌면 볼륨 업, 아래로 끌면 다운.
struct VolumeStrip: View {
    let mouse: HIDMouse
    @State private var lastY: CGFloat?
    private let step: CGFloat = 22

    var body: some View {
        RoundedRectangle(cornerRadius: 14)
            .fill(Color.white.opacity(0.06))
            .overlay {
                VStack(spacing: 6) {
                    Image(systemName: "speaker.wave.2.fill")
                    Capsule().frame(width: 3)
                    Image(systemName: "speaker.fill")
                }
                .font(.caption)
                .foregroundStyle(.white.opacity(0.35))
                .padding(.vertical, 18)
            }
            .frame(width: 40)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { v in
                        IdleDimmer.shared.wake()
                        let y = v.location.y
                        guard var last = lastY else { lastY = y; return }
                        while last - y >= step {
                            last -= step
                            mouse.pressConsumer(HID.consumerVolumeUp)
                            tick()
                        }
                        while y - last >= step {
                            last += step
                            mouse.pressConsumer(HID.consumerVolumeDown)
                            tick()
                        }
                        lastY = last
                    }
                    .onEnded { _ in lastY = nil }
            )
    }

    private func tick() {
        let level = UserDefaults.standard.object(forKey: "hapticLevel") as? Int ?? 1
        guard level > 0 else { return }
        UIImpactFeedbackGenerator(style: level >= 3 ? .medium : .light).impactOccurred()
    }
}
