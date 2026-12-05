import Foundation

enum Config {
    // 改成你自己的 App Group ID（主 App 和扩展都要填同一个）
    static let appGroupID = "group.com.example.cardcounter"

    /// App Group 容器：拿不到时返回 nil。
    /// 注意：扩展里绝不能 fatalError——那会直接崩掉广播进程（表现为录屏静默中断、收不到任何帧）
    static var container: URL? {
        FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: appGroupID)
    }
    static var latestFrameURL: URL? { container?.appendingPathComponent("latest_frame.jpg") }
    /// 停止录屏请求：主 App 写入此文件，扩展读到后自行结束广播（iOS 无公开 API 从 App 端停止录屏）
    static var stopRequestURL: URL? { container?.appendingPathComponent("stop_request.txt") }

    // Darwin 通知名
    static let frameNotification = "com.example.cardcounter.newframe"
    /// 扩展启动心跳：主 App 据此显示"扩展已启动"，区分"没用扩展录"与"扩展启动即崩"
    static let startedNotification = "com.example.cardcounter.started"
    static let finishedNotification = "com.example.cardcounter.finished"
}

// 主机位：四人两帮（我 + 对家 + 左家 + 右家），对家坐在正上方、牌出在中央上方那行
enum Seat: String, Codable, CaseIterable {
    case partner = "partner"      // 上家/对家：正上方，出牌在中央上方那一行
    case left = "left"
    case selfPlayer = "self"
    case right = "right"

    /// 需要识别出牌的三家（我方不记：手牌锁死后由手牌差额补）
    static var opponents: [Seat] { [.partner, .left, .right] }

    var label: String {
        switch self {
        case .partner: return "上家"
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
    /// 固定两副牌：每点数 8 张、大小王各 2 张，共 108 张。
    /// 启动时 @Published var remaining 的初值直接读这里，绝不能再按单副 4 张初始化。
    static func full(decks: Int = 2) -> [String: Int] {
        var d = [String: Int]()
        for r in ranks { d[r] = 4 * decks }
        d["BJ"] = decks  // 大王
        d["SJ"] = decks  // 小王
        return d
    }
}
