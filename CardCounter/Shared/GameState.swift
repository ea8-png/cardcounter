import Foundation

/// 全局记牌状态。按玩家分别记录出牌，剩余牌 = 整副牌 - 所有已见牌。
/// 主线程使用（SwiftUI @ObservableObject）。
final class GameState: ObservableObject {
    @Published var initialHand: [String] = []
    @Published var plays: [Seat: [PlayEvent]] = [
        .left: [], .selfPlayer: [], .right: []
    ]
    @Published var remaining: [String: Int] = Deck.full()
    @Published var isRecording = false
    @Published var lastUpdate: Date?
    /// 牌副数：1 = 54 张（单副），2 = 108 张（两副牌玩法，每点数 8 张、双王各 2 张）
    @Published var deckCount = 1 {
        didSet { if deckCount != oldValue { newGame() } }
    }
    var totalCards: Int { 54 * deckCount }

    /// 按副数生成整副牌
    private func fullDeck() -> [String: Int] {
        var d = [String: Int]()
        for r in Deck.ranks { d[r] = 4 * deckCount }
        d["BJ"] = deckCount   // 大王
        d["SJ"] = deckCount   // 小王
        return d
    }

    /// 每个座位当前画面上的牌（签名），用于避免同一手牌停留时重复计数
    private var currentSignature: [Seat: [String]] = [:]

    func newGame() {
        initialHand = []
        plays = [.left: [], .selfPlayer: [], .right: []]
        remaining = fullDeck()
        currentSignature = [:]
        lastUpdate = nil
    }

    /// 开局时设置自己的手牌（从首帧识别得到，或手动校正）
    func setInitialHand(_ ranks: [String]) {
        initialHand = ranks
        recalculate()
    }

    /// 手动扣掉一张牌（识别错误时的兜底）
    func manualRemove(_ rank: String, seat: Seat = .selfPlayer) {
        plays[seat, default: []].append(
            PlayEvent(time: Date().timeIntervalSince1970, rank: rank, confidence: 1, seat: seat)
        )
        recalculate()
    }

    /// 撤销某座位最后一次出牌
    func undoLast(seat: Seat) {
        guard var list = plays[seat], !list.isEmpty else { return }
        list.removeLast()
        plays[seat] = list
        recalculate()
    }

    /// 输入一帧里各座位打出的牌；只有当签名变化时才记为新的一手
    func ingest(framePlays: [Seat: [String]], confidence: [Seat: Float] = [:], time: TimeInterval) {
        for seat in Seat.allCases {
            let ranks = framePlays[seat] ?? []
            let sig = ranks.sorted()
            guard !sig.isEmpty, sig != currentSignature[seat] else {
                currentSignature[seat] = sig
                continue
            }
            currentSignature[seat] = sig
            for r in ranks {
                plays[seat, default: []].append(
                    PlayEvent(time: time, rank: r,
                              confidence: confidence[seat] ?? 0, seat: seat)
                )
            }
        }
        lastUpdate = Date()
        recalculate()
    }

    /// 剩余 = 整副牌 - 自己的手牌 - 三家出过的牌
    func recalculate() {
        var seen = fullDeck()
        func consume(_ r: String) {
            if seen[r, default: 0] > 0 { seen[r, default: 0] -= 1 }
        }
        for r in initialHand { consume(r) }
        for seat in Seat.allCases {
            for e in plays[seat] ?? [] { consume(e.rank) }
        }
        remaining = seen
    }

    var seenCount: Int {
        let all = plays.values.reduce(0) { $0 + $1.count }
        return initialHand.count + all
    }
}
