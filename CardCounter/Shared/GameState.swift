import Foundation

/// 全局记牌状态。按玩家分别记录出牌，剩余牌 = 整副牌 - 所有已见牌。
/// 主线程使用（SwiftUI @ObservableObject）。
final class GameState: ObservableObject {
    @Published var initialHand: [String] = []
    /// v28：最近一次从画面识别到的我方手牌（多重集）。准备/结算界面为空。
    /// 剩余牌用它计算——自己出牌后手牌变少，剩余自动正确减少，不必猜"我方出牌区"。
    @Published var currentHand: [String] = []
    /// v30：手牌锁定。开局识别到可信手牌后锁死，之后每帧识别只用于对局门控，
    /// 不再改动 currentHand —— 避免边缘头像偶发命中导致手牌抖动误认。
    /// 只有点"新局/刷新"（newGame）才解锁重认。
    @Published var handLocked = false
    /// v28：对局门控。只有识别到足够手牌才算"对局进行中"，
    /// 准备/结算画面（没有手牌）识别出的任何"出牌"都是背景纹理误报，一律不记。
    @Published var isInRound = false
    @Published var plays: [Seat: [PlayEvent]] = [
        .partner: [], .left: [], .selfPlayer: [], .right: []
    ]
    @Published var remaining: [String: Int] = Deck.full()
    /// v40：悬浮窗底部的诊断行（帧数/尺寸/手牌张数/分数/出牌命中数）。
    /// 出问题时用户截一张悬浮窗的图，就能立刻分辨是"没收到帧"还是"模板没匹配上"。
    @Published var dbg: String = ""
    @Published var isRecording = false
    @Published var lastUpdate: Date?
    /// 牌副数：1 = 54 张（单副），2 = 108 张（两副牌玩法，每点数 8 张、双王各 2 张）
    // 固定 2 副牌（108 张）
    @Published var deckCount = 2 {
        didSet { if deckCount != oldValue { newGame() } }
    }
    var totalCards: Int { 54 * deckCount }

    /// 按副数生成整副牌（统一走 Deck.full，避免又出现单副初始化）
    private func fullDeck() -> [String: Int] {
        return Deck.full(decks: deckCount)
    }

    /// 每个座位当前画面上的牌（签名），用于避免同一手牌停留时重复计数
    private var currentSignature: [Seat: [String]] = [:]
    /// 新签名必须连续稳定 N 帧才认定为真实出牌（识别抖动时签名每帧都变，避免误记）
    private var pendingSignature: [Seat: [String]] = [:]
    private var pendingFrames: [Seat: Int] = [:]
    /// 出牌记录后的冷却时间：出牌画面会停留多帧，冷却期内不再重复计入
    private var cooldownUntil: [Seat: TimeInterval] = [:]
    /// 某座位连续多少帧没有牌，才认为这一手翻篇、清掉"已记录签名"
    private let clearSignatureAfterEmptyFrames = 6
    /// 各座位当前连续空帧数
    private var emptyFrames: [Seat: Int] = [:]
    private let confirmFrames = 3
    private let cooldown: TimeInterval = 4.0
    /// 2 副牌每个点数总共 8 张；同一座位同一点数绝不可能超过这个数。
    /// 超出的全部是重复计数（画面停留/识别抖动），直接丢弃。
    private let maxPerRankPerSeat = 8
    /// 两副牌玩法：同一点数全场共 8 张，一口气出 8 张同点数（两炸）是合法的，
    /// 只有超过 8 才必是误匹配。（旧值 4 是按单副牌写的，会导致合法两炸被整手丢弃）
    private let maxSameRankInOneHand = 8
    /// 手牌差额 = 我刚出的牌。要求新牌确实更少、且"多认出来"的不超过 1 张
    /// （单帧抖动漏认/误认一张时仍然放行，避免手牌永远卡在旧值）。
    private func handDiff(from old: [String], to new: [String]) -> [String]? {
        guard !new.isEmpty, new.count < old.count, old.count - new.count <= 20 else { return nil }
        var pool: [String: Int] = [:]
        for r in old { pool[r, default: 0] += 1 }
        for r in new {
            if let n = pool[r], n > 0 { pool[r] = n - 1 } else { return nil }
        }
        return pool.flatMap { Array(repeating: $0.key, count: $0.value) }
    }

    /// v28 牌型校验：两副牌一局中，同一座位单一点数最多 8 张（= 全副牌该点数张数）
    private let deckLimitPerRank = 8
    /// v28：手牌数达到这个门槛才算"对局中"（两帮开局 20+ 张，低于 6 必是准备/结算）
    private let minHandForRound = 6
    /// v28：连续多少帧看不到手牌才退出对局。防止单帧识别抖动导致进出对局反复清空状态。
    private let exitRoundAfterFrames = 8
    /// v30：开局连续多少帧看到足够手牌才锁定。3 帧即可，太久会错过开局出牌。
    private let lockHandAfterFrames = 3
    /// v46：锁定后判断"手牌是不是真的没了"（退出对局用），连续 3 次空才退
    private var emptyHandFrames = 0
    private var lowHandFrames = 0

    func newGame() {
        initialHand = []
        currentHand = []
        handLocked = false
        isInRound = false
        plays = [.partner: [], .left: [], .selfPlayer: [], .right: []]
        remaining = fullDeck()
        currentSignature = [:]
        pendingSignature = [:]
        pendingFrames = [:]
        emptyFrames = [:]
        cooldownUntil = [:]
        lowHandFrames = 0
        emptyHandFrames = 0
        lastUpdate = nil
    }

    /// 开局时设置自己的手牌（从首帧识别得到，或手动校正）
    func setInitialHand(_ ranks: [String]) {
        initialHand = ranks
        currentHand = ranks
        handLocked = true
        isInRound = ranks.count >= minHandForRound
        recalculate()
    }

    /// v28：每帧更新识别到的当前手牌。
    /// 关键：手牌消失 = 自己出牌，剩余牌自动减少，不再依赖"我方出牌区"模板识别。
    /// 手牌太少（准备/结算界面）就退出对局状态，停止记出牌。
    func updateCurrentHand(_ ranks: [String]) {
        let hasHand = ranks.count >= minHandForRound

        // v30 核心：手牌只在开局锁定一次。
        // 锁定后每帧识别仍继续（用于对局门控：结算界面手牌消失要退出对局、停止记牌），
        // 但绝不再改动 currentHand —— 边缘头像偶发命中导致的多认一张，不会再让剩余牌抖动。
        // 自己出的牌不再靠"手牌变少"扣减，而是和 cardRecorder 一样隐含在开局扣手里。
        if handLocked {
            // v46：锁定之后不再更新手牌。
            // 手牌只在开局认一次并锁死，之后整局只靠出牌区记三家 —— 手牌区不参与识别，
            // 既省算力，也不会因为边缘误检多认一张而让剩余数抖动。
            //
            // 这个函数在锁定后只承担一个门控职责：手牌彻底消失 = 我这局打完了 / 回到结算界面。
            // 连续 3 次空才退，避免手指挡住手牌那一两帧把对局误关。
            if ranks.isEmpty {
                emptyHandFrames += 1
                if emptyHandFrames >= 3 {
                    isInRound = false
                    emptyHandFrames = 0
                    pendingSignature = [:]
                    pendingFrames = [:]
                    emptyFrames = [:]
                    cooldownUntil = [:]
                }
            } else {
                emptyHandFrames = 0
                if !isInRound {
                    isInRound = true
                    pendingSignature = [:]
                    pendingFrames = [:]
                    emptyFrames = [:]
                    cooldownUntil = [:]
                }
                // 我方出的牌：不靠出牌区（用户要求），用手牌差额补。
                // FrameReceiver 只在手牌区真的变了才认一次，这一眼顺便算差额，不额外增加识别。
                if ranks.count < currentHand.count,
                   let played = handDiff(from: currentHand, to: ranks) {
                    for r in played {
                        let already = plays[.selfPlayer, default: []]
                            .reduce(0) { $0 + ($1.rank == r ? 1 : 0) }
                        guard already < maxPerRankPerSeat else { continue }
                        plays[.selfPlayer, default: []].append(
                            PlayEvent(time: Date().timeIntervalSince1970, rank: r,
                                      confidence: 0, seat: .selfPlayer))
                    }
                    currentHand = ranks      // 只当"上一手"基线用，剩余计算走 initialHand
                    lastUpdate = Date()
                    recalculate()
                }
            }
            return
        }

        // 未锁定：等连续 N 帧都看到足够手牌才锁定，避免结算界面一两帧误命中就锁死错误手牌
        if hasHand {
            lowHandFrames += 1
            if lowHandFrames >= lockHandAfterFrames {
                currentHand = ranks
                initialHand = ranks
                handLocked = true
                isInRound = true
                lowHandFrames = 0
                pendingSignature = [:]
                pendingFrames = [:]
                emptyFrames = [:]
                cooldownUntil = [:]
                recalculate()
            }
        } else {
            lowHandFrames = 0
        }
    }

    /// v28 牌型校验：一手合法牌必须满足
    ///  - 张数 1...20（两副牌一次出 20 张已极端）
    ///  - 同一点数不超过 8（整副牌该点数的总张数）
    ///  - 王只能单出/对王（大王小王各 2 张，最多 4 张一起出）
    /// 明显不合法的整手丢弃，避免牌背纹理导致的乱记。
    private func isPlausiblePlay(_ ranks: [String]) -> Bool {
        guard !ranks.isEmpty, ranks.count <= 20 else { return false }
        var perRank: [String: Int] = [:]
        for r in ranks { perRank[r, default: 0] += 1 }
        return perRank.values.allSatisfy { $0 <= deckLimitPerRank }
    }

    /// v31 边沿触发记账：出牌区帧间差异从 0 跳变时调用。
    /// 与 ingest 的区别——不需要"3 帧确认 + 4 秒冷却"，因为差分本身已经是边沿：
    /// 静止期差异精确为 0，只有画面真变了才触发一次。仍保留去重、牌型校验、硬上限兜底。
    func ingestEdge(seat: Seat, ranks: [String], confidence: Float = 0, time: TimeInterval) {
        guard isInRound else { return }
        // v44：同样保留张数（对子/三张不能被去重成一张）
        let sig = ranks.sorted()
        guard !sig.isEmpty else { return }
        guard isPlausiblePlay(sig) else { return }
        // 同一手牌停留期间画面静止、不产生差分，自然不会重复触发；
        // 这里再挡一次同签名，防止动画抖动导致的连击。
        guard sig != currentSignature[seat] else { return }

        var recorded = 0
        for r in sig {
            let already = plays[seat, default: []].reduce(0) { $0 + ($1.rank == r ? 1 : 0) }
            guard already < maxPerRankPerSeat else { continue }
            plays[seat, default: []].append(
                PlayEvent(time: time, rank: r, confidence: confidence, seat: seat)
            )
            recorded += 1
        }
        if recorded > 0 {
            currentSignature[seat] = sig
            pendingSignature[seat] = nil
            pendingFrames[seat] = 0
            cooldownUntil[seat] = time + 1.5   // 短冷却：只防动画期间连跳，不再靠它防重复
            lastUpdate = Date()
            recalculate()
        }
    }

    /// 手动扣掉一张牌（识别错误时的兜底）。
    /// v46：三家都记在 plays 里（我方也一样，因为手牌锁死后不再变动）。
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

    /// 输入一帧里各座位打出的牌。
    /// 抗抖动：新签名要连续 confirmFrames 帧稳定、且不在冷却期内，才记为新的一手。
    func ingest(framePlays: [Seat: [String]], confidence: [Seat: Float] = [:], time: TimeInterval) {
        // v28 对局门控：没识别到手牌（准备界面/结算界面/切出游戏）时，
        // 出牌区里的一切命中都是背景/牌背纹理误报，整帧丢弃。
        guard isInRound else { return }
        for seat in Seat.allCases {
            // v44：一手牌里的张数必须保留！旧代码用 Set 去重，出一对 2 只记 1 张、
            // 出三个 7 只记 1 张 —— 这是"出牌漏很多"的主因（比识别漏更致命）。
            // 同一张牌被模板重复命中由匹配端的 NMS(minDX) 负责，这里不再去重。
            let sig = (framePlays[seat] ?? []).sorted()

            if sig.isEmpty {
                pendingSignature[seat] = nil
                pendingFrames[seat] = 0
                // 某座位连续若干帧都没牌 = 这一手已经翻篇，清掉"已记录签名"。
                // 否则同一座位再出一手同点数的牌（例如先后各出一张 2）会被当成重复而漏记。
                let e = (emptyFrames[seat] ?? 0) + 1
                emptyFrames[seat] = e
                if e >= clearSignatureAfterEmptyFrames { currentSignature[seat] = nil }
                continue
            }
            emptyFrames[seat] = 0
            // 牌型校验：一手同点数最多 8 张（两副牌该点数总量），超了必是误匹配
            var perRank: [String: Int] = [:]
            for r in sig { perRank[r, default: 0] += 1 }
            guard perRank.values.allSatisfy({ $0 <= maxSameRankInOneHand }) else {
                pendingSignature[seat] = nil
                pendingFrames[seat] = 0
                continue
            }
            // v28 牌型校验：明显不合法的一手整手丢弃
            guard isPlausiblePlay(sig) else {
                pendingSignature[seat] = nil
                pendingFrames[seat] = 0
                continue
            }
            // 冷却期内：只跟踪签名，不记牌（出牌画面会停留多帧）
            guard time >= (cooldownUntil[seat] ?? 0) else { continue }
            // 已是当前记录过的签名：不再记
            guard sig != currentSignature[seat] else { continue }

            if sig == pendingSignature[seat] {
                pendingFrames[seat, default: 0] += 1
                if pendingFrames[seat]! >= confirmFrames {
                    // 硬上限：每座位每点数最多 8 张（2 副牌的全部）。
                    // 出牌画面停留时签名抖动会反复触发记账，没有上限就会记出 40 张这种荒谬值。
                    var recorded = 0
                    for r in sig {
                        let already = plays[seat, default: []].reduce(0) { $0 + ($1.rank == r ? 1 : 0) }
                        guard already < maxPerRankPerSeat else { continue }
                        plays[seat, default: []].append(
                            PlayEvent(time: time, rank: r,
                                      confidence: confidence[seat] ?? 0, seat: seat)
                        )
                        recorded += 1
                    }
                    currentSignature[seat] = recorded > 0 ? sig : []
                    pendingSignature[seat] = nil
                    pendingFrames[seat] = 0
                    cooldownUntil[seat] = time + cooldown
                }
            } else {
                pendingSignature[seat] = sig
                pendingFrames[seat] = 1
            }
        }
        lastUpdate = Date()
        recalculate()
    }

    /// 剩余 = 整副牌 - 开局手牌 - 三家出过的牌
    ///
    /// v46：基准从 currentHand 换成 initialHand。手牌锁死后不再更新，
    /// currentHand 本来也不会变，但用 initialHand 语义更清楚：
    /// "我开局那 20 张"是固定的，我方之后出了什么，由出牌区记进 plays[.selfPlayer]。
    /// 这样既不依赖手牌识别，也不会出现"手牌扣一次 + 出牌区再扣一次"的双扣。
    func recalculate() {
        var seen = fullDeck()
        func consume(_ r: String) {
            if seen[r, default: 0] > 0 { seen[r, default: 0] -= 1 }
        }
        for r in (initialHand.isEmpty ? currentHand : initialHand) { consume(r) }
        for seat in Seat.allCases {
            for e in plays[seat] ?? [] { consume(e.rank) }
        }
        remaining = seen
    }

    /// 某座位每个点数已经出了几张（悬浮窗按点数横排显示用）
    func playedCounts(seat: Seat) -> [String: Int] {
        var m: [String: Int] = [:]
        for e in plays[seat] ?? [] { m[e.rank, default: 0] += 1 }
        return m
    }

    var seenCount: Int {
        let all = plays.values.reduce(0) { $0 + $1.count }
        return currentHand.count + all
    }
}
