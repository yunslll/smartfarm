import SwiftUI
import Combine
import CocoaMQTT

#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

// 1. 개별 농장(1~4농장 / Pin 1~4) 상태 모델
class FarmZoneState: ObservableObject, Identifiable {
    let id: Int
    let title: String
    let pin: Int
    
    @Published var currentTemp: Double = 31.0
    @Published var currentHumidity: Double = 40.0
    
    @Published var isWatering: Bool = false
    @Published var isAutoMode: Bool = true
    @Published var selectedWateringMinutes: Int = 10
    @Published var wateringIntervalDays: Int = 1 // 며칠 간격 관수 (1일 = 매일)
    
    @Published var highTempThreshold: Int = 30
    @Published var lowTempThreshold: Int = -10
    @Published var isFan: Bool = false
    @Published var isFanAutoMode: Bool = true
    @Published var selectedFanMinutes: Int = 30
    
    init(id: Int, pin: Int? = nil, title: String? = nil) {
        self.id = id
        self.pin = pin ?? id
        self.title = title ?? "\(id)농장"
    }
}

// 2. 스마트팜 통신 및 멀티 농장 매니저
class SmartFarmManager: NSObject, ObservableObject {
    
    @Published var isConnected: Bool = false
    
    // 1농장~4농장 -> Pin 1~4 매핑
    @Published var zones: [FarmZoneState] = (1...4).map { FarmZoneState(id: $0, pin: $0) }
    
    var mqtt: CocoaMQTT?
    
    private let mqttHost: String = "127.0.0.1" // address
    private let mqttPort: UInt16 = 1883      // port
    
    private var statusTimer: Timer?
    private var cancellables = Set<AnyCancellable>()
    
    override init() {
        super.init()
        
#if DEBUG
        if ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] == "1" { return }
#endif
        for zone in zones {
            zone.objectWillChange
                .sink { [weak self] _ in
                    self?.objectWillChange.send()
                }
                .store(in: &cancellables)
        }
        
        setupMQTT()
        setupAppLifecycleObservers()
    }
    
    func zone(for id: Int) -> FarmZoneState? {
        zones.first { $0.id == id }
    }
    
    func zone(forPin pin: Int) -> FarmZoneState? {
        zones.first { $0.pin == pin }
    }
    
    private func setupMQTT() {
#if os(iOS)
        let prefix = "iPhone_SmartFarm_App_"
#elseif os(macOS)
        let prefix = "Mac_SmartFarm_App_"
#else
        let prefix = "SmartFarm_App_"
#endif
        let clientID = prefix + String(Int.random(in: 1000...9999))
        mqtt = CocoaMQTT(clientID: clientID, host: mqttHost, port: mqttPort)
        
        mqtt?.username = "Admin" // ID
        mqtt?.password = "1111"  // PW
        
        mqtt?.keepAlive = 60
        mqtt?.autoReconnect = true
        mqtt?.autoReconnectTimeInterval = 5
        mqtt?.allowUntrustCACertificate = true
        mqtt?.delegate = self
        
        connectMQTT()
    }
    
    func connectMQTT() {
        guard let mqtt = mqtt else { return }
        if mqtt.connState != .connected {
            _ = mqtt.connect()
        }
    }
    
    private func setupAppLifecycleObservers() {
#if os(iOS)
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appWillEnterForeground),
            name: UIApplication.willEnterForegroundNotification,
            object: nil
        )
        
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appDidEnterBackground),
            name: UIApplication.didEnterBackgroundNotification,
            object: nil
        )
#elseif os(macOS)
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appWillEnterForeground),
            name: NSApplication.willBecomeActiveNotification,
            object: nil
        )
        
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appDidEnterBackground),
            name: NSApplication.didResignActiveNotification,
            object: nil
        )
#endif
    }
    
    @objc private func appDidEnterBackground() {
        print("앱이 백그라운드로 전환됨: 타이머 정지")
        stopStatusPolling()
    }
    
    @objc private func appWillEnterForeground() {
        print("앱이 포그라운드로 복귀함: 연결 확인 및 상태 요청")
        if mqtt?.connState == .connected {
            requestAllStatus()
            startStatusPolling()
        } else {
            connectMQTT()
        }
    }
    
    deinit {
        stopStatusPolling()
        NotificationCenter.default.removeObserver(self)
    }
    
    // MARK: - Polling & Commands
    func startStatusPolling() {
        stopStatusPolling()
        statusTimer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
            guard let self = self, self.isConnected else { return }
            self.requestAllStatus()
        }
    }

    func stopStatusPolling() {
        statusTimer?.invalidate()
        statusTimer = nil
    }
    
    func requestAllStatus() {
        for zone in zones {
            sendCommand("STATUS_REQ", farmId: zone.id, pin: zone.pin)
        }
    }
    
    // 농장별 관수 명령 전송 (토픽: smartfarm/{farmId}/command)
    func sendCommand(_ command: String, farmId: Int = 1, pin: Int? = nil) {
        if mqtt?.connState != .connected {
            connectMQTT()
        }
        
        let targetPin = pin ?? (zone(for: farmId)?.pin ?? farmId)
        let payload = command == "STATUS_REQ"
            ? "PIN:\(targetPin):STATUS_REQ"
            : "PIN:\(targetPin):\(command)"
        let topic = "smartfarm/\(farmId)/command"
        
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.mqtt?.publish(topic, withString: payload)
            print("[\(farmId)농장 / Pin \(targetPin)] 관수 명령 전송 (\(topic)): \(payload)")
        }
    }
    
    // 농장별 팬 제어 명령 전송 (토픽: smartfarm/{farmId}/fan/command)
    func sendFanCommand(_ command: String, farmId: Int = 1, pin: Int? = nil) {
        if mqtt?.connState != .connected {
            connectMQTT()
        }
        
        let targetPin = pin ?? (zone(for: farmId)?.pin ?? farmId)
        let payload = "PIN:\(targetPin):FAN:\(command)"
        let topic = "smartfarm/\(farmId)/fan/command"
        
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.mqtt?.publish(topic, withString: payload)
            print("[\(farmId)농장 / Pin \(targetPin)] 팬 명령 전송 (\(topic)): \(payload)")
        }
    }
    
    private func extractFarmId(from topic: String) -> Int {
        let parts = topic.split(separator: "/")
        if parts.count >= 3, let id = Int(parts[1]), (1...4).contains(id) {
            return id
        }
        return 1
    }
    
    // JSON 파싱
    func parseArduinoJSON(data: Data, defaultFarmId: Int = 1) {
        struct ArduinoData: Codable {
            let farmId: Int?
            let pin: Int?
            let temp: Double?
            let humidity: Double?
            let isWatering: Bool?
            let isAutoMode: Bool?
            let isFan: Bool?
            let isFanAutoMode: Bool?
        }
        
        do {
            let decodedData = try JSONDecoder().decode(ArduinoData.self, from: data)
            
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                
                let targetZone: FarmZoneState?
                if let p = decodedData.pin, let z = self.zone(forPin: p) {
                    targetZone = z
                } else {
                    targetZone = self.zone(for: decodedData.farmId ?? defaultFarmId)
                }
                
                guard let zone = targetZone else { return }
                
                if let temp = decodedData.temp { zone.currentTemp = temp }
                if let humidity = decodedData.humidity { zone.currentHumidity = humidity }
                if let isWatering = decodedData.isWatering { zone.isWatering = isWatering }
                if let isAutoMode = decodedData.isAutoMode { zone.isAutoMode = isAutoMode }
                if let isFan = decodedData.isFan { zone.isFan = isFan }
                if let isFanAutoMode = decodedData.isFanAutoMode { zone.isFanAutoMode = isFanAutoMode }
                
                let tempValue = Int(zone.currentTemp)
                if tempValue >= zone.highTempThreshold {
                    Notice.shared.sendTemperatureAlert(
                        farmId: zone.id,
                        farmTitle: "\(zone.title) (Pin \(zone.pin))",
                        temp: tempValue,
                        isHigh: true
                    )
                } else if tempValue <= zone.lowTempThreshold {
                    Notice.shared.sendTemperatureAlert(
                        farmId: zone.id,
                        farmTitle: "\(zone.title) (Pin \(zone.pin))",
                        temp: tempValue,
                        isHigh: false
                    )
                }
            }
        } catch {
            if let jsonString = String(data: data, encoding: .utf8) {
                print("[\(defaultFarmId)농장] JSON 파싱 실패 -> 수신 원본: \(jsonString)")
            }
            print("파싱 상세 에러: \(error)")
        }
    }
}

extension SmartFarmManager: CocoaMQTTDelegate {
    
    func mqtt(_ mqtt: CocoaMQTT, didConnectAck status: CocoaMQTTConnAck) {
        if status == .accept {
            print("MQTT 서버 연결 성공!")
            for id in 1...4 {
                mqtt.subscribe("smartfarm/\(id)/status")
            }
            
            DispatchQueue.main.async {
                self.isConnected = true
                self.requestAllStatus()
                self.startStatusPolling()
            }
        }
    }
    
    func mqtt(_ mqtt: CocoaMQTT, didReceiveMessage message: CocoaMQTTMessage, id: UInt16) {
        if message.topic.hasPrefix("smartfarm/") && message.topic.hasSuffix("/status") {
            let farmId = extractFarmId(from: message.topic)
            if let string = message.string,
               let data = string.data(using: .utf8) {
                self.parseArduinoJSON(data: data, defaultFarmId: farmId)
            }
        }
    }
    
    func mqttDidDisconnect(_ mqtt: CocoaMQTT, withError err: Error?) {
        print("MQTT 연결 해제됨: \(err?.localizedDescription ?? "알 수 없는 오류")")
        DispatchQueue.main.async {
            self.isConnected = false
            self.stopStatusPolling()
        }
    }

    func mqtt(_ mqtt: CocoaMQTT, didPublishMessage message: CocoaMQTTMessage, id: UInt16) {}
    func mqtt(_ mqtt: CocoaMQTT, didPublishAck id: UInt16) {}
    func mqtt(_ mqtt: CocoaMQTT, didSubscribeTopics success: NSDictionary, failed: [String]) {}
    func mqtt(_ mqtt: CocoaMQTT, didSubscribeAck id: UInt16) {}
    func mqtt(_ mqtt: CocoaMQTT, didUnsubscribeTopics topics: [String]) {}
    func mqtt(_ mqtt: CocoaMQTT, didUnsubscribeTopic topic: String) {}
    func mqtt(_ mqtt: CocoaMQTT, didUnsubscribeAck id: UInt16) {}
    func mqttDidPing(_ mqtt: CocoaMQTT) {}
    func mqttDidReceivePong(_ mqtt: CocoaMQTT) {}
}

// 3. 화면 UI 영역 (1~4농장 / Pin 1~4 분리 카드)
struct ConnectionStatusView: View {
    let isConnected: Bool
    let onReconnect: () -> Void
    
    var body: some View {
        Button(action: {
            if !isConnected {
                onReconnect()
            }
        }) {
            HStack(spacing: 6) {
                Image(systemName: isConnected ? "wifi" : "wifi.slash")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundColor(isConnected ? .green : .red)
                
                Text(isConnected ? "서버 연결됨" : "서버 연결 끊김 (터치하여 재연결)")
                    .font(.caption)
                    .bold()
                    .foregroundColor(isConnected ? .green : .red)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 12)
                    .fill(isConnected ? Color.green.opacity(0.15) : Color.red.opacity(0.15))
            )
        }
        .buttonStyle(.plain)
        .disabled(isConnected)
    }
}

struct FarmZoneCardView: View {
    @ObservedObject var zone: FarmZoneState
    let onSendCommand: (String) -> Void
    let onSendFanCommand: (String) -> Void
    
    private var intervalLabel: String {
        zone.wateringIntervalDays == 1 ? "매일" : "\(zone.wateringIntervalDays)일 간격"
    }
    
    var body: some View {
        VStack(spacing: 14) {
            // 농장 헤더 + 핀 번호 배지
            HStack(spacing: 8) {
                Text(zone.title)
                    .font(.title2)
                    .bold()
                    .foregroundStyle(.green)
                
                Text("Pin \(zone.pin)")
                    .font(.caption)
                    .bold()
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.orange.opacity(0.18))
                    .foregroundStyle(.orange)
                    .cornerRadius(8)
                
                Spacer()
                
                Text(zone.isWatering ? "관수 중" : "대기")
                    .font(.caption)
                    .bold()
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(zone.isWatering ? Color.blue.opacity(0.18) : Color.gray.opacity(0.15))
                    .foregroundStyle(zone.isWatering ? .blue : .secondary)
                    .cornerRadius(8)
            }
            
            // 공기 온·습도 상자
            VStack(spacing: 8) {
                HStack {
                    Image(systemName: "thermometer.sun")
                        .foregroundStyle(.orange)
                    Text("공기 온도 : \(String(format: "%.1f", zone.currentTemp))°C")
                        .font(.subheadline)
                        .bold()
                    Spacer()
                }
                .padding(10)
                .frame(maxWidth: .infinity)
                .background(Color.yellow.opacity(0.3))
                .cornerRadius(12)
                
                HStack {
                    Image(systemName: "humidity")
                        .foregroundStyle(.blue)
                    Text("공기 상대습도 : \(String(format: "%.1f", zone.currentHumidity))%")
                        .font(.subheadline)
                        .bold()
                    Spacer()
                }
                .padding(10)
                .frame(maxWidth: .infinity)
                .background(Color.blue.opacity(0.2))
                .cornerRadius(12)
            }
            
            // 자동/수동 모드 표시
            VStack(spacing: 6) {
                HStack {
                    Image(systemName: zone.isAutoMode ? "cpu.fill" : "hand.raised.fill")
                    Text(zone.isAutoMode ? "자동 관수 활성화" : "수동 관수 모드")
                    Spacer()
                    if !zone.isAutoMode {
                        Button("자동 복귀") {
                            onSendCommand("AUTO")
                        }
                        .font(.caption)
                        .foregroundColor(.purple)
                        .underline()
                        .buttonStyle(.plain)
                    }
                }
                .font(.caption)
                .bold()
                .foregroundStyle(zone.isAutoMode ? .purple : .gray)
                
                Divider()
                
                HStack {
                    Image(systemName: zone.isFanAutoMode ? "cpu.fill" : "fanblades.fill")
                    Text(zone.isFanAutoMode ? "자동 팬 활성화" : "수동 팬 모드")
                    Spacer()
                    if !zone.isFanAutoMode {
                        Button("자동 복귀") {
                            onSendFanCommand("AUTO")
                        }
                        .font(.caption)
                        .foregroundColor(.purple)
                        .underline()
                        .buttonStyle(.plain)
                    }
                }
                .font(.caption)
                .bold()
                .foregroundStyle(zone.isFanAutoMode ? .green : .gray)
            }
            .padding(10)
            .frame(maxWidth: .infinity)
            .background(Color.white.opacity(0.7))
            .cornerRadius(12)
            
            // 관수 제어 (분 단위 시간 + 며칠 간격)
            VStack(spacing: 8) {
                Button(action: {
                    if zone.isWatering {
                        onSendCommand("STOP")
                    } else {
                        let cmd = zone.wateringIntervalDays > 1
                            ? "START:\(zone.selectedWateringMinutes):EVERY:\(zone.wateringIntervalDays)"
                            : "START:\(zone.selectedWateringMinutes)"
                        onSendCommand(cmd)
                    }
                }) {
                    Text(zone.isWatering ? "물 주기 정지" : "\(intervalLabel) · \(zone.selectedWateringMinutes)분 물 주기 시작")
                        .font(.headline)
                        .bold()
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .foregroundStyle(.white)
                        .background(zone.isWatering ? Color.red : Color.blue)
                        .cornerRadius(12)
                }
                .buttonStyle(.plain)
                
                HStack {
                    Text("관수 시간 (분):")
                        .font(.caption)
                        .bold()
                        .foregroundColor(.secondary)
                    Spacer()
                    Picker("관수 시간", selection: $zone.selectedWateringMinutes) {
                        ForEach(1...60, id: \.self) { minute in
                            Text("\(minute)분").tag(minute)
                        }
                    }
                    .pickerStyle(.menu)
                    .tint(.blue)
                }
                
                HStack {
                    Text("관수 간격 (일):")
                        .font(.caption)
                        .bold()
                        .foregroundColor(.secondary)
                    Spacer()
                    Picker("관수 간격", selection: $zone.wateringIntervalDays) {
                        ForEach(1...30, id: \.self) { day in
                            Text(day == 1 ? "1일 (매일)" : "\(day)일 간격").tag(day)
                        }
                    }
                    .pickerStyle(.menu)
                    .tint(.blue)
                }
            }
            
            Divider()
            
            // 환풍팬 제어 (분 단위 시간 유지)
            VStack(spacing: 8) {
                Button(action: {
                    if zone.isFan {
                        onSendFanCommand("STOP")
                    } else {
                        onSendFanCommand("START:\(zone.selectedFanMinutes)")
                    }
                }) {
                    Text(zone.isFan ? "Fan 정지" : "\(zone.selectedFanMinutes)분간 Fan 작동")
                        .font(.headline)
                        .bold()
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .foregroundStyle(.white)
                        .background(zone.isFan ? Color.red : Color.green)
                        .cornerRadius(12)
                }
                .buttonStyle(.plain)
                
                HStack {
                    Text("Fan 시간:")
                        .font(.caption)
                        .bold()
                        .foregroundColor(.secondary)
                    Spacer()
                    Picker("Fan 시간", selection: $zone.selectedFanMinutes) {
                        ForEach(1...60, id: \.self) { minute in
                            Text("\(minute)분").tag(minute)
                        }
                    }
                    .pickerStyle(.menu)
                    .tint(.green)
                }
            }
        }
        .padding(16)
        .background(Color.white.opacity(0.85))
        .cornerRadius(18)
        .shadow(color: .black.opacity(0.06), radius: 6, x: 0, y: 2)
    }
}

struct ContentView: View {
    @StateObject private var farm = SmartFarmManager()
    
#if os(macOS)
    private let columns = [
        GridItem(.flexible(minimum: 340), spacing: 18),
        GridItem(.flexible(minimum: 340), spacing: 18)
    ]
#else
    private let columns = [
        GridItem(.flexible(), spacing: 16)
    ]
#endif
    
    var body: some View {
        ZStack {
            Color(red: 0.9, green: 1.0, blue: 1.0)
                .ignoresSafeArea()
            
            ScrollView {
                VStack(spacing: 20) {
                    // 상단 타이틀 & 연결 상태
                    VStack(spacing: 8) {
                        Text("농장 (1~4농장)")
                            .font(.title)
                            .bold()
                            .foregroundStyle(.green)
                        
                        Text("Smart setting")
                            .font(.subheadline)
                            .foregroundStyle(.orange)
                        
                        ConnectionStatusView(isConnected: farm.isConnected) {
                            farm.connectMQTT()
                        }
                        .padding(.top, 4)
                    }
                    .padding(.top, 20)
                    
                    // 1~4농장 분리 그리드 영역
                    LazyVGrid(columns: columns, spacing: 18) {
                        ForEach(farm.zones) { zone in
                            FarmZoneCardView(
                                zone: zone,
                                onSendCommand: { cmd in
                                    farm.sendCommand(cmd, farmId: zone.id, pin: zone.pin)
                                },
                                onSendFanCommand: { cmd in
                                    farm.sendFanCommand(cmd, farmId: zone.id, pin: zone.pin)
                                }
                            )
                        }
                    }
                    .padding(.horizontal, 20)
                }
                .padding(.bottom, 24)
            }
        }
#if os(macOS)
        .frame(minWidth: 760, minHeight: 720)
#endif
    }
}
