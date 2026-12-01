import Foundation

enum Config {
    // 改成你自己的 App Group ID（主 App 和扩展都要填同一个）
    static let appGroupID = "group.com.example.cardcounter"

    static var container: URL {
        guard let url = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: appGroupID) else {
            fatalError("App Group 未配置：\(appGroupID)")
        }
        return url
    }

    static var latestFrameURL: URL { container.appendingPathComponent("latest_frame.jpg") }
    static var commandURL: URL { container.appendingPathComponent("command.json") }
    static var stateURL: URL { container.appendingPathComponent("state.json") }

    // Darwin 通知名：扩展写完帧后通知主 App 读取
    static let frameNotification = "com.example.cardcounter.newframe"
}

// 主机位：三人斗地主中，左/中/右三个出牌位
enum Seat: String, Codable, CaseIterable {
    case left = "left"
    case selfPlayer = "self"
    case right = "right"

    var label: String {
        switch self {
        case .left: return "左家"
        case .selfPlayer: return "我方"
        case .right: return "右家"
        }
    }
}

struct PlayEvent: Codable, Hashable {
    let time: TimeInterval
    let rank: String
    let confidence: Float
    let seat: Seat
}

enum Deck {
    static let ranks = ["3", "4", "5", "6", "7", "8", "9", "10", "J", "Q", "K", "A", "2"]
    static func full() -> [String: Int] {
        var d = [String: Int]()
        for r in ranks { d[r] = 4 }
        d["BJ"] = 1  // 大王
        d["SJ"] = 1  // 小王
        return d
    }
}
