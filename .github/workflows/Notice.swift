import Foundation
import UserNotifications

class Notice: NSObject, UNUserNotificationCenterDelegate {
    static let shared = Notice()
    
    // 농장+알림 종류별 마지막 발송 시간 (예: "1_HighTemp": Date)
    private var lastAlertTime: [String: Date] = [:]
    
    // 쿨타임 설정 (60초)
    private let alertCooldown: TimeInterval = 60
    
    private override init() {
        super.init()
        UNUserNotificationCenter.current().delegate = self
    }
    
    // 1. 알림 권한 요청
    func requestPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { granted, error in
            if granted {
                print("알림 권한 허용됨")
            } else if let error = error {
                print("알림 권한 거부됨: \(error.localizedDescription)")
            }
        }
    }
    
    // 2. 농장별 고온/저온 알림 띄우기
    func sendTemperatureAlert(farmId: Int = 1, farmTitle: String? = nil, temp: Int, isHigh: Bool) {
        let label = farmTitle ?? "\(farmId)농장"
        let kind = isHigh ? "HighTemp" : "LowTemp"
        let alertKey = "\(farmId)_\(kind)"
        let now = Date()
        
        if let lastTime = lastAlertTime[alertKey], now.timeIntervalSince(lastTime) < alertCooldown {
            print("[\(label)] \(kind) 알림 쿨타임 중입니다.")
            return
        }
        
        let content = UNMutableNotificationContent()
        content.title = isHigh ? "[\(label)] 스마트팜 고온 주의" : "[\(label)] 스마트팜 저온 주의"
        content.body = "\(label) 현재 온도가 \(temp)°C입니다. 상태를 확인해주세요!"
        content.sound = .default
        
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        
        UNUserNotificationCenter.current().add(request) { error in
            if let error = error {
                print("[\(label)] 알림 발송 실패: \(error.localizedDescription)")
            } else {
                self.lastAlertTime[alertKey] = now
                print("[\(label)] \(kind) 알림 발송 성공!")
            }
        }
    }
}
