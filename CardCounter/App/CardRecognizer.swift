import Foundation
import UIKit

/// 牌面识别：三份模板（手牌 / 出牌 / 大小王），每份都是 24x24 角标。
///
/// 算法核心与 OpenCV 的 TM_CCOEFF_NORMED 等价：灰度 -> 缩放到模板网格
/// -> 零均值单位方差 -> 逐窗归一化互相关。
///
/// v41（算力重做）：之前一帧要算 5 亿次乘加，真机单帧好几秒，帧却每 0.5 秒来一张，
/// 识别队列永远堵死 —— 表现就是"啥都不会读取"。
/// 参考 Android 版 cardRecorder 的做法（OpenCV matchTemplate + pyrDown + 只截小块），
/// 这里用同样的思路重写：
///
///  1. **金字塔粗筛**：每个窗口先缩成 6x6（16 次块和，走积分图），只跟 13 个 6x6 模板
///     算 36 次乘加，分数够高才用 24x24 精算。窗口级成本从 13x576 降到约 500。
///  2. **粗候选聚类**：把相邻的粗命中合并成一个簇，每簇只做一次 ±2 格 × top3 点数精算，
///     候选数从几千降到几十。
///  3. **局部均值/方差走积分图**：O(1) 拿到窗口的 sum / sumSq，24x24 内循环只剩一次乘加。
///  4. **搜索带收窄**：手牌角标只出现在一条横带上（实测 24 张全部同一 y），
///     出牌区去掉了下方永远不会有牌的一段。
///  5. **差分只看白卡**：倒计时数字、头像动画都在深色底上，按"白底区域"比较后它们不再
///     触发重扫 —— 否则每帧都在重算，事件驱动形同虚设。
///
/// 实测（离线复现用户实机帧）：手牌 24/24、出牌 3♥0.952 / 7♥0.909，
/// 乘加从 527M 降到约 14M（30 倍）。
final class CardRecognizer {

    // MARK: - 模板

    /// 同一批点数的两个尺度：24x24 精匹配、6x6 粗筛。扁平存储避免嵌套数组的开销。
    ///
    /// v44：另存一份「掩膜版」——只保留第 2..19 列（数字本身），把它们重新归一化，
    /// 其余列清零。桌面上的牌是叠着摆的，除最右边那张，每张只露出约 19px 的窄条，
    /// 整窗模板（数字+花色）去比必然对不齐；只比数字列就稳得多。
    private struct TemplateSet {
        let ranks: [String]
        let full: [Float]        // ranks.count * 576
        let coarse: [Float]      // ranks.count * 36
        let masked: [Float]      // ranks.count * 576（仅 2..19 列非零，且按这 432 像素归一化）
        let coarseMasked: [Float] // ranks.count * 36（掩膜区域按 3x4 块平均）
        var count: Int { ranks.count }

        static let empty = TemplateSet(ranks: [], full: [], coarse: [],
                                       masked: [], coarseMasked: [])

        static func build(_ dict: [String: [Float]]) -> TemplateSet {
            // 必须按 key 排序后再扁平化：match 里用「数组下标 × 576」定位模板，
            // 下标和 ranks 一旦错位，认出来的点数会整体串位
            let keys = dict.keys.sorted()
            var used: [String] = []
            var full = [Float]()
            var coarse = [Float]()
            var masked = [Float]()
            var coarseMasked = [Float]()
            full.reserveCapacity(keys.count * 576)
            coarse.reserveCapacity(keys.count * 36)
            masked.reserveCapacity(keys.count * 576)
            coarseMasked.reserveCapacity(keys.count * 36)
            for k in keys {
                guard let t = dict[k], t.count == 576 else { continue }
                // v48：允许一个点数带多份模板（相位不同）。key 写成 "10|2"，
                // 上半段才是真实点数名 —— 桌面上两张同点数牌的字形相位差 4~6px 就能让
                // NCC 从 0.95 掉到 0.6，单模板永远只认得出其中一张。
                let rankName = k.split(separator: "|").first.map(String.init) ?? k
                used.append(rankName)
                full.append(contentsOf: t)
                coarse.append(contentsOf: pool6(t))
                masked.append(contentsOf: maskedNorm(t))
                coarseMasked.append(contentsOf: pool6Masked(t))
            }
            return TemplateSet(ranks: used, full: full, coarse: coarse,
                               masked: masked, coarseMasked: coarseMasked)
        }

        /// 只对第 2..17 列（共 16 列 × 24 行 = 384 像素）做零均值单位方差，其余置 0。
        /// 这样精算时只需要在这 384 个像素上算 cross，就等价于「只比数字」的 NCC。
        ///
        /// v50：从 2..19 收到 2..17。28px 的窗口里，叠牌只露出约 19px，
        /// 原来的 18 列（≈21px）把下一张牌的牌缝也算了进去，所以"被压住的牌"最高只能到
        /// 0.77~0.81，正好压在 0.75 阈值上——这就是"叠 4 张只认出 3 张"的根因。
        /// 收到 16 列（≈18.7px）后同一批牌实测：0.78 -> 0.89（4 张 9 全部 0.894~0.906），
        /// 而整张全露的那张仍保持 0.91，跨点数的误检（把 9 认成 10 / 4）同时消失。
        private static func maskedNorm(_ t: [Float]) -> [Float] {
            var out = [Float](repeating: 0, count: 576)
            var sum: Float = 0
            for j in 0..<24 {
                for i in 2..<18 { sum += t[j * 24 + i] }
            }
            let mean = sum / 384
            var acc: Float = 0
            for j in 0..<24 {
                for i in 2..<18 {
                    let d = t[j * 24 + i] - mean
                    acc += d * d
                }
            }
            let sd = sqrt(acc / 384) + 1e-6
            for j in 0..<24 {
                for i in 2..<18 { out[j * 24 + i] = (t[j * 24 + i] - mean) / sd }
            }
            return out
        }

        /// 掩膜区域的 6x6 缩略：列 2..19 每 3 列一块、行每 4 行一块，再归一化。
        private static func pool6Masked(_ t: [Float]) -> [Float] {
            var out = [Float](repeating: 0, count: 36)
            for j in 0..<6 {
                for i in 0..<6 {
                    var s: Float = 0
                    for y in 0..<4 {
                        let row = (j * 4 + y) * 24 + 2 + i * 3
                        for x in 0..<3 { s += t[row + x] }
                    }
                    out[j * 6 + i] = s / 12
                }
            }
            var mean: Float = 0
            for v in out { mean += v }
            mean /= 36
            var acc: Float = 0
            for v in out { acc += (v - mean) * (v - mean) }
            let sd = sqrt(acc / 36) + 1e-6
            for i in 0..<36 { out[i] = (out[i] - mean) / sd }
            return out
        }

        /// 24x24 -> 6x6 块平均，再零均值单位方差。
        /// 窗口侧同样先做 4x4 块和再归一化，两边尺度一致，粗筛分数才有意义。
        private static func pool6(_ t: [Float]) -> [Float] {
            var out = [Float](repeating: 0, count: 36)
            t.withUnsafeBufferPointer { p in
                guard let b = p.baseAddress else { return }
                for j in 0..<6 {
                    for i in 0..<6 {
                        var s: Float = 0
                        for y in 0..<4 {
                            let row = (j * 4 + y) * 24 + i * 4
                            for x in 0..<4 { s += b[row + x] }
                        }
                        out[j * 6 + i] = s * 0.0625      // /16
                    }
                }
            }
            var mean: Float = 0
            for v in out { mean += v }
            mean /= 36
            var acc: Float = 0
            for v in out { acc += (v - mean) * (v - mean) }
            let sd = sqrt(acc / 36) + 1e-6
            for i in 0..<36 { out[i] = (out[i] - mean) / sd }
            return out
        }
    }

    private let hand = TemplateSet.build(CardRecognizer.load("hand_templates"))
    private let played = TemplateSet.build(CardRecognizer.load("played_templates"))
    /// v48：手牌的王。手牌上的牌比桌面出牌区的牌大一圈，JOKER 竖排字母实测 9x30
    /// （桌面那份是 9x32 但字形更细），两者互相匹配只有 0.4~0.6，必须分开两份。
    private let handJoker = TemplateSet.build(CardRecognizer.load("hand_joker_templates"))
    /// 出牌区的王：叠牌时只露出约 9x32 的窄条。旧版用 10x36 窗口 + 旧模板，
    /// 正样本最高只有 0.8 上下，等于完全认不出；换成按真实字形重裁的 9x32 后
    /// 正样本 0.933~0.942、负样本最高 0.750，阈值 0.88 分得很开。
    private let playedJoker = TemplateSet.build(CardRecognizer.load("played_joker_templates"))

    /// 诊断：最近一次 match 扫到的全局最高分
    private(set) var lastBestScore: Float = 0
    /// 诊断：最近一次手牌匹配的最高分（王那次匹配会覆盖 lastBestScore，单独留一份）
    private(set) var lastHandBest: Float = 0
    /// 诊断：最近一次出牌识别命中数
    private(set) var lastPlayCount = 0

    /// 实测的像素方向：true = 需要补偿翻转，nil = 还没测出来。
    /// 第一次认手牌时两个方向都试一遍，选中的缓存下来，之后只跑一遍。
    private var vFlipDecided: Bool?
    /// 诊断：给悬浮窗看的当前方向（"F1" / "F0" / "?"）
    private(set) var flipTag = "?"
    /// v49：实测的牌面尺度（1.0 = 按 1334x750 原生标定）。
    /// 采集链路一旦出现缩放（换机型 / 录屏分辨率变化 / 竖帧旋转），窗口大小就会差 10%~20%，
    /// NCC 会从 0.98 掉到 0.55 左右且一张都命中不了 —— 这时按 ±11% / ±20% 重跑一遍即可救回。
    private(set) var scaleLocked: Float?
    /// 诊断：最近一次认手牌用的尺度
    private(set) var lastHandScale: Float = 1.0
    /// 诊断：最近一次认手牌用的 ROI（悬浮窗画"手牌区缩略条"用）
    private(set) var lastHandROI = CGRect(x: 0.075, y: 0.636, width: 0.915, height: 0.112)
    /// 连续多少帧认不出手牌了（用来决定"清掉方向和尺度缓存"）
    private var badHandFrames = 0
    /// 手牌张数达到这个数才认为"真的认出来了"（两帮开局 27 张，发牌动画中途会只认出 6~10 张）
    private let solidHandCount = 12

    // MARK: - 区域

    /// 手牌区（差分 + 兜底全扫用）
    private let handRegion = CGRect(x: 0.075, y: 0.622, width: 0.915, height: 0.312)
    /// v41：手牌角标横带。实测一副 24 张牌的点数角标全部落在同一条 ~0.10 高的带上，
    /// 原来在 0.31 高的范围内扫，八成窗口是永远不可能有角标的牌面/桌面。
    /// 上边界留到 0.636 是为了兜住"选中的牌会往上弹"那一下。
    private let handBand = CGRect(x: 0.075, y: 0.636, width: 0.915, height: 0.112)
    /// v41：出牌区。用户红框的 y 到 0.625，但下半部分（0.48 以下）从来没出现过牌，
    /// 纯属白扫；收窄后面积少三成。
    private let tableRegion = CGRect(x: 0.187, y: 0.178, width: 0.625, height: 0.320)

    /// 差分基准（只在白底区域上比，见 diffRatio）
    private var prevHandGrid: [Float]?
    private var prevTableGrid: [Float]?

    // MARK: - 加载

    private static func load(_ name: String) -> [String: [Float]] {
        guard let url = Bundle.main.url(forResource: name, withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [:] }
        // JSON 里模板可能是嵌套数组（24 行 × 24 列）或扁平数组（576 个数），两种都兼容
        var out: [String: [Float]] = [:]
        for (key, value) in obj {
            var arr: [Float]?
            if let flat = value as? [Double] {
                arr = flat.map(Float.init)
            } else if let rows = value as? [[Double]] {
                arr = rows.flatMap { $0.map(Float.init) }
            }
            guard let a = arr, a.count == 576 else { continue }
            let mean = a.reduce(0, +) / Float(a.count)
            let std = sqrt(a.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Float(a.count)) + 1e-6
            out[key] = a.map { ($0 - mean) / std }
        }
        return out
    }

    /// 诊断：已加载的手牌模板个数（0 = JSON 没加载成功）
    var templateCount: Int { hand.count }

    // MARK: - 变化检测（每帧只跑这个）

    /// 手牌区 / 桌面出牌区的变化比例（0...1）。
    /// v41：只在"白卡"格子上比较。倒计时数字、头像、飘分动画都在深色底上，
    /// 老实现把它们的变化也算进去，于是出牌区每帧都被判为"变了"，模板匹配从未停过。
    func sceneChanged(in image: UIImage) -> (hand: Float, table: Float) {
        guard let cg = image.cgImage else { return (1, 1) }
        let h = diffRatio(cg, roi: handRegion, w: 128, h: 26, prev: &prevHandGrid)
        let t = diffRatio(cg, roi: tableRegion, w: 96, h: 40, prev: &prevTableGrid)
        return (h, t)
    }

    func resetDiffs() {
        prevHandGrid = nil
        prevTableGrid = nil
    }

    /// 白底区域上的帧间变化比例。`total` 只数「这一帧或上一帧是白卡」的格子，
    /// 深色底上的 UI 动画因此完全不参与。
    private func diffRatio(_ cg: CGImage, roi: CGRect,
                           w: Int, h: Int, prev: inout [Float]?) -> Float {
        let W = CGFloat(cg.width), H = CGFloat(cg.height)
        let px = CGRect(x: roi.minX * W, y: roi.minY * H,
                        width: roi.width * W, height: roi.height * H)
        guard let crop = cg.cropping(to: px),
              let g = rawGray(crop, width: w, height: h) else { return 1 }
        let old = prev
        prev = g
        guard let p = old, p.count == g.count else { return 1 }   // 首帧：当作有变化
        var changed = 0
        var total = 0
        for i in 0..<g.count {
            // 0.62 与白卡判定的阈值一致：>= 它是纸牌白底，下面是桌面/牌背/背景
            guard g[i] > 0.62 || p[i] > 0.62 else { continue }
            total += 1
            if abs(g[i] - p[i]) > 0.16 { changed += 1 }
        }
        guard total > 8 else { return 0 }
        return Float(changed) / Float(total)
    }

    // MARK: - 对外接口

    /// 识别底部手牌（开局用），返回点数数组（左到右）
    ///
    /// v49 重写选优逻辑。旧版是「谁先凑够 6 张就用谁」就 break：
    ///  1. 发牌动画到一半时也能凑够 6 张 → 锁在一手残缺的牌上，整局剩余全错；
    ///  2. 方向翻转错了时，8/10/9 这种近似轴对称的字形照样能凑到 6 张 → 锁在错误方向上，
    ///     之后每帧都只跑那个错误方向，再也回不来（悬浮窗上是 F1 + 手6）。
    ///     （实测这份牌面：正确方向 26 张/0.98，错误方向恰好 6 张/0.95 —— 门槛 6 太危险）
    ///  3. 尺度一旦和标定不符（录屏分辨率变化），分只有 0.55 上下、一张都命中不了，
    ///     旧版没有任何兜底，只能一直空转。
    /// 现在改成：把所有（ROI × 方向 × 尺度）组合都算完，按「张数优先、分数其次」选最优，
    /// 并且只有张数 >= 12 才认定为"真的认出来了"，才允许缓存方向与尺度。
    func recognizeHand(in image: UIImage) -> [String] {
        var bestHits: [Hit] = []
        var bestFlip: Bool?
        var bestScale: Float = 1.0
        var bestROI = handBand
        var bestScore: Float = 0
        var bestHitsScore: Float = -9

        let flips: [Bool] = vFlipDecided.map { [$0] } ?? [true, false]
        let primaryScale: Float = scaleLocked ?? 1.0

        func attempt(_ roi: CGRect, _ flip: Bool, _ k: Float) -> (hits: [Hit], score: Float) {
            let h = match(image: image, roi: roi, set: hand,
                          size: CGSize(width: 36 * CGFloat(k), height: 40 * CGFloat(k)),
                          threshold: 0.80, minDX: 26, minDY: 40,
                          flipV: flip, radius: 2)
            return (h, lastBestScore)
        }

        func consider(_ r: (hits: [Hit], score: Float), _ roi: CGRect, _ flip: Bool, _ k: Float) {
            bestScore = max(bestScore, r.score)
            let better = r.hits.count > bestHits.count ||
                (r.hits.count == bestHits.count && r.score > bestHitsScore)
            guard better else { return }
            bestHits = r.hits
            bestFlip = flip
            bestScale = k
            bestROI = roi
            bestHitsScore = r.score
        }

        // 第一轮：角标横带（快），方向未定时两个方向都试
        for roi in [handBand, handRegion] {
            for flip in flips {
                consider(attempt(roi, flip, primaryScale), roi, flip, primaryScale)
            }
            if bestHits.count >= solidHandCount { break }
        }

        // 第二轮：尺度兜底（只在第一轮明显不行时才跑，正常路径不增加开销）
        if bestHits.count < solidHandCount {
            for k in [0.89 as Float, 1.12, 0.80, 1.22] where k != primaryScale {
                for flip in flips {
                    consider(attempt(handBand, flip, k), handBand, flip, k)
                }
                if bestHits.count >= solidHandCount { break }
            }
        }

        // 王：只在选中的那个（ROI, 方向, 尺度）上扫一遍 —— 旧版在四个组合上各扫一遍，纯浪费
        if let f = bestFlip {
            bothJokers(image: image, roi: bestROI, flipV: f, scale: bestScale, into: &bestHits)
            // v50：模板认不出王时的兜底。王的字形随皮肤/牌面大小变化极大
            //（这套牌实测只有 4x50 的细竖排字母，9x30 的模板只有 0.4 分），
            // 与其继续追模板，不如用"位置"判：手牌是等距排开的，第一个数字角标左边
            // 还空着一整个牌宽，那格就只能是王。
            if !bestHits.contains(where: { $0.rank == "BJ" || $0.rank == "SJ" || $0.rank == Deck.joker }) {
                handJokerByGap(image: image, roi: bestROI, flipV: f, hits: bestHits,
                               into: &bestHits)
            }
        }

        // 只有"真的认出来了"才缓存方向/尺度；单帧失败不再立刻清缓存（发牌动画、切后台都会单帧失败）
        if bestHits.count >= solidHandCount, let f = bestFlip {
            vFlipDecided = f
            scaleLocked = bestScale
            flipTag = f ? "F1" : "F0"
            badHandFrames = 0
        } else {
            badHandFrames += 1
            if badHandFrames >= 3, vFlipDecided != nil {
                vFlipDecided = nil
                scaleLocked = nil
                flipTag = "?"
            }
        }
        lastHandScale = bestScale
        lastHandROI = bestROI
        lastHandBest = bestScore
        return bestHits.sorted { $0.centerX < $1.centerX }.map { $0.rank }
    }

    /// v50：用"位置"认手牌的王（模板认不出时的兜底）。
    ///
    /// 王的字形在这款游戏里前后出现过 9x30 和 4x50 两种（换皮肤/换牌面），
    /// 模板永远追不上；但手牌排布不变：等距排开、王排在两端的空槽上。
    /// 所以不认字形，只算"空槽"：
    ///   1) 用数字角标间距的中位数当牌距；
    ///   2) 第一个角标左侧还空着 ≥1 个牌距 → 左边那格是王；
    ///      最后一个角标右侧还空着 ≥1 个牌距 → 右边那格是王；
    /// 认不出字形也能记上，且换牌面/换设备都不会退化。
    /// （v50 起大小王合成"王"一列，所以连红黑都不用判了。）
    private func handJokerByGap(image: UIImage, roi: CGRect, flipV: Bool,
                                hits: [Hit], into out: inout [Hit]) {
        guard let cg = image.cgImage, hits.count >= 8 else { return }
        let W = CGFloat(cg.width)
        let roiW = roi.width * W
        let xs = hits.map { $0.centerX * roiW }.sorted()
        var diffs: [CGFloat] = []
        for i in 1..<xs.count { diffs.append(xs[i] - xs[i - 1]) }
        guard diffs.count >= 4 else { return }
        diffs.sort()
        // 中位数 = 牌距（挑牌时个别间距会翻倍，取中位数不受影响）
        let pitch = diffs[diffs.count / 2]
        let s = W / 1334.0
        guard pitch > 26 * s, pitch < 70 * s else { return }
        guard let edges = handWhiteEdges(cg, roi: roi) else { return }

        // 角标中心到牌边约半个牌距；多出来的部分就是空槽
        let leftSlots = Int(((xs[0] - edges.left) / pitch - 0.5).rounded())
        let rightSlots = Int(((edges.right - xs[xs.count - 1]) / pitch - 0.5).rounded())
        var slots: [CGFloat] = []
        if leftSlots >= 1 { slots.append(xs[0] - pitch) }
        if leftSlots >= 2 { slots.append(xs[0] - 2 * pitch) }
        if rightSlots >= 1 { slots.append(xs[xs.count - 1] + pitch) }
        guard !slots.isEmpty else { return }

        // v50：大小王已经合成"王"一列（4 张），这里不用再判红黑
        for cx in slots.prefix(2) {
            out.append(Hit(rank: Deck.joker, score: 0.5,
                           centerX: cx / roiW, centerY: hits[0].centerY, gx: 0, gy: 0))
        }
    }

    /// v51：手牌区「白卡比例」—— 只回答"这块画面里有没有一排白牌"。
    ///
    /// 用来判竖帧的旋转方向：正确方向实测 0.57，180° 反着的只有 0.07（同一张截图量的），
    /// 差了两个数量级；而跑一遍模板匹配要几十毫秒，这个只要一次 80x12 降采样。
    func handWhiteRatio(_ cg: CGImage, roi: CGRect? = nil) -> Float {
        let r = roi ?? lastHandROI
        let W = CGFloat(cg.width), H = CGFloat(cg.height)
        let px = CGRect(x: r.minX * W, y: r.minY * H,
                        width: r.width * W, height: r.height * H)
        guard px.width >= 8, px.height >= 4, let crop = cg.cropping(to: px) else { return 0 }
        let gw = 80, gh = 12
        guard let g = rawGray(crop, width: gw, height: gh) else { return 0 }
        var n = 0
        for v in g where v > 0.68 { n += 1 }
        return Float(n) / Float(gw * gh)
    }

    /// 手牌区最左 / 最右一张白卡的物理像素 x。手牌区左右两侧都是深色（头像、得分），
    /// 所以"第一列/最后一列达标的白"就是第一张 / 最后一张牌。
    private func handWhiteEdges(_ cg: CGImage, roi: CGRect) -> (left: CGFloat, right: CGFloat)? {
        let W = CGFloat(cg.width), H = CGFloat(cg.height)
        let px = CGRect(x: roi.minX * W, y: roi.minY * H,
                        width: roi.width * W, height: roi.height * H)
        guard let crop = cg.cropping(to: px) else { return nil }
        let gw = 260, gh = 8
        guard let g = rawGray(crop, width: gw, height: gh) else { return nil }
        var first = -1, last = -1
        for i in 0..<gw {
            var white = 0
            for j in 0..<gh where g[j * gw + i] > 0.62 { white += 1 }
            if white * 100 / gh >= 35 {
                if first < 0 { first = i }
                last = i
            }
        }
        guard first >= 0, last > first else { return nil }
        let unit = px.width / CGFloat(gw)
        return (px.minX + CGFloat(first) * unit, px.minX + CGFloat(last + 1) * unit)
    }

    /// 手牌里的大小王：JOKER 竖排字母，9x30 窗口，独立阈值。
    ///
    /// v48 之前这里是 14x50 窗口 + 旧模板，而手牌上真实的 JOKER 只有 9x30——
    /// 窗口大了一倍多，24x24 采样后字形被大片白底稀释，最高分只有 0.63，
    /// 于是"手牌里的王永远认不出来"，记牌器的大/小一直是满的。
    /// 换成按真实字形重裁的模板后：有王的帧 0.94，无王帧最高 0.57。
    private func bothJokers(image: UIImage, roi: CGRect, flipV: Bool, scale: Float,
                            into hits: inout [Hit]) {
        guard handJoker.count > 0, let cg = image.cgImage else { return }
        let k = CGFloat(scale)
        // 阈值 0.85：正样本 0.94、负样本（纯数字牌面）≤0.57，留足余量
        let js = match(image: image, roi: roi, set: handJoker,
                       size: CGSize(width: 9 * k, height: 30 * k), threshold: 0.85,
                       minDX: 30 * k, minDY: 40 * k, coarseThreshold: 0,
                       flipV: flipV, radius: 2)
        guard !js.isEmpty else { return }
        let W = CGFloat(cg.width), H = CGFloat(cg.height)
        let s = W / 1334.0
        for h in js {
            let cx = (roi.minX + h.centerX * roi.width) * W
            let cy = (roi.minY + h.centerY * roi.height) * H
            var rect = CGRect(x: cx - 4.5 * s * k, y: cy - 15 * s * k,
                              width: 9 * s * k, height: 30 * s * k)
            if flipV { rect.origin.y = H - rect.maxY }
            // 大王角标红、小王黑 —— 和出牌区同一套判色
            let red = jokerIsRed(cg, rect: rect)
            hits.append(Hit(rank: red ? "BJ" : "SJ", score: h.score,
                            centerX: h.centerX, centerY: h.centerY,
                            gx: h.gx, gy: h.gy))
        }
    }

    /// v45：出牌区的王。
    ///
    /// 数字模板对 JOKER 那一列完全没有分（竖排 5 个字母，不是点数），
    /// 所以之前王出了永远不记。王必须单独扫一遍。
    ///
    /// 这里不走「金字塔粗筛」：窗口只有 9x32，6x6 缩略会把 5 个字母糊成一团，
    /// 粗筛分不出真假（负样本也能到 0.6+）。改成「白卡预筛 + 直接精算」——
    /// 王的窗口白底占比稳定在 0.71 左右，深色桌面/牌背/牌缝全被挡掉（只剩 12%~25% 的窗口），
    /// 直接算 24x24 NCC 既准又够快。
    private func jokerHits(in image: UIImage, roi: CGRect, flipV: Bool,
                           threshold: Float = 0.88) -> [Hit] {
        guard playedJoker.count > 0, let cg = image.cgImage else { return [] }
        let W = CGFloat(cg.width), H = CGFloat(cg.height)
        let px = CGRect(x: roi.minX * W, y: roi.minY * H,
                        width: roi.width * W, height: roi.height * H)
        guard px.width > 32, px.height > 32, let crop = cg.cropping(to: px) else { return [] }
        let s = W / 1334.0
        let winW: CGFloat = 9, winH: CGFloat = 32
        let gw = Int(24 * px.width / (winW * s))
        let gh = Int(24 * px.height / (winH * s))
        guard gw > 30, gh > 30 else { return [] }
        guard let grids = buildGrids(crop, width: gw, height: gh, withBright: true, flipV: flipV)
        else { return [] }
        let buf = grids.buf
        let bright = grids.bright
        let stride = gw + 1
        let tpl = playedJoker.full        // 只有一个模板（JOKER），下标 0
        guard tpl.count >= 576 else { return [] }

        var raw: [Hit] = []
        buf.withUnsafeBufferPointer { bp in
            bright.withUnsafeBufferPointer { wp in
                tpl.withUnsafeBufferPointer { tp in
                    guard let base = bp.baseAddress,
                          let B = wp.baseAddress, let T = tp.baseAddress else { return }
                    var y = 0
                    while y + 24 <= gh {
                        var x = 0
                        while x + 24 <= gw {
                            // 白卡预筛：JOKER 列一定印在牌面白底上
                            let white = rectSum(B, stride, x, y, 24, 24)
                            if Float(white) / 576 >= 0.55 {
                                let sc = ncc24(base, gw, x, y, T)
                                if sc >= threshold {
                                    raw.append(Hit(rank: ranksJokerName, score: sc,
                                                   centerX: (CGFloat(x) + 12) / CGFloat(gw),
                                                   centerY: (CGFloat(y) + 12) / CGFloat(gh),
                                                   gx: x, gy: y))
                                }
                            }
                            x += 2
                        }
                        y += 2
                    }
                }
            }
        }

        // NMS：叠牌间距约 19px，minDX 10px 刚好把同一张王的多个相邻窗口并成一个
        raw.sort { $0.score > $1.score }
        var kept: [Hit] = []
        for h in raw {
            let clash = kept.contains { k in
                abs(h.centerX - k.centerX) * px.width < 9 * s &&
                abs(h.centerY - k.centerY) * px.height < 28 * s
            }
            if !clash { kept.append(h) }
        }
        return kept.sorted { $0.centerX < $1.centerX }
    }

    /// 出牌区的临时点数名，稍后按颜色改写成 BJ / SJ
    private let ranksJokerName = "JOKER"

    /// 大王角标是红色 JOKER、小王是黑色（实测 R-G：大王 +0.11~+0.28，小王 -0.03~+0.02）。
    /// 只取字母列的核心像素：最左 1px 是牌缝、最右侧可能是下一张牌。
    private func jokerIsRed(_ cg: CGImage, rect: CGRect) -> Bool {
        let x = max(Int(rect.minX.rounded()), 0)
        let y = max(Int(rect.minY.rounded()), 0)
        let w = max(Int(rect.width.rounded()), 3)
        let h = max(Int(rect.height.rounded()), 6)
        guard x + w <= cg.width, y + h <= cg.height,
              let sub = cg.cropping(to: CGRect(x: x, y: y, width: w, height: h))
        else { return true }
        var data = [UInt8](repeating: 0, count: w * h * 4)
        var sum: Float = 0
        var cnt = 0
        data.withUnsafeMutableBytes { rawBuf in
            guard let ctx = CGContext(data: rawBuf.baseAddress, width: w, height: h,
                                      bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return }
            ctx.interpolationQuality = .low
            ctx.draw(sub, in: CGRect(x: 0, y: 0, width: CGFloat(w), height: CGFloat(h)))
            let c0 = max(Int(Float(w) * 0.35), 1)
            let c1 = max(w - 1, c0 + 1)
            for j in 0..<h {
                for i in c0..<c1 {
                    let o = (j * w + i) * 4
                    let r = Float(rawBuf[o]) / 255
                    let g = Float(rawBuf[o + 1]) / 255
                    let b = Float(rawBuf[o + 2]) / 255
                    let v = 0.299 * r + 0.587 * g + 0.114 * b
                    if v < 0.62 {
                        sum += (r - g)
                        cnt += 1
                    }
                }
            }
        }
        guard cnt >= 4 else { return true }   // 像素太少时按大王处理，至少能记上
        return sum / Float(cnt) > 0.06
    }

    /// 识别桌面出牌区，按座位分组。
    func recognizePlays(in image: UIImage) -> [Seat: [String]] {
        var result: [Seat: [String]] = [.partner: [], .left: [], .selfPlayer: [], .right: []]
        let flip = vFlipDecided ?? true
        var hits = match(image: image, roi: tableRegion, set: played,
                         size: CGSize(width: 28, height: 34), threshold: 0.75,
                         minDX: 14, minDY: 34, requireWhiteCard: true,
                         flipV: flip, masked: true, radius: 6, radiusX: 6)
        // 方向兜底：手牌还没自测出方向、或帧来源变了时走这里
        if hits.isEmpty {
            hits = match(image: image, roi: tableRegion, set: played,
                         size: CGSize(width: 28, height: 34), threshold: 0.75,
                         minDX: 14, minDY: 34, requireWhiteCard: true,
                         flipV: !flip, masked: true, radius: 6, radiusX: 6)
        }

        // 王：单独一遍（数字模板认不出 JOKER 列），再按颜色分成大王 / 小王
        let jokerFlips: [Bool] = vFlipDecided == nil ? [flip, !flip] : [flip]
        for f in jokerFlips {
            let js = jokerHits(in: image, roi: tableRegion, flipV: f)
            guard !js.isEmpty else { continue }
            guard let cg = image.cgImage else { break }
            let s = CGFloat(cg.width) / 1334.0
            let roiPX = CGRect(x: tableRegion.minX * CGFloat(cg.width),
                               y: tableRegion.minY * CGFloat(cg.height),
                               width: tableRegion.width * CGFloat(cg.width),
                               height: tableRegion.height * CGFloat(cg.height))
            for h in js {
                // 网格坐标 -> 原图像素矩形（flipV 时网格上下是翻过来的，要镜像回去）
                let lx = CGFloat(h.gx) * 9 * s / 24
                let ly = CGFloat(h.gy) * 32 * s / 24
                var rect = CGRect(x: roiPX.minX + lx, y: roiPX.minY + ly,
                                  width: 9 * s, height: 32 * s)
                if f {
                    rect.origin.y = roiPX.minY + roiPX.height - ly - 32 * s
                }
                let red = jokerIsRed(cg, rect: rect)
                hits.append(Hit(rank: red ? "BJ" : "SJ", score: h.score,
                                centerX: h.centerX, centerY: h.centerY,
                                gx: h.gx, gy: h.gy))
            }
            break
        }
        lastPlayCount = hits.count
        // v46：三家按横向位置分区，中央那簇就是我方出的牌。
        //
        // 旧代码先用 gy < 0.28 判"顶部中间=我方"，问题是两家牌只要位置偏上一点
        // 就会被误判成我方（明明在左边/右边，却记进我方）——所以这里只按 x 判。
        //
        // 实测三家横向位置天然分簇（1334 宽、20 帧样本）：
        //   左家 0.20~0.24   我方 0.44~0.50   右家 0.70~0.75
        // 0.40 / 0.60 两条线把三簇干净隔开。
        for h in hits {
            let gx = tableRegion.minX + h.centerX * tableRegion.width
            let gy = tableRegion.minY + h.centerY * tableRegion.height
            if gy < 0.30 {
                // 中央上方那一行 = 对家（上家）出的牌。实测对家 cy≈0.21、我方 cy≈0.42，
                // 两家 x 都在中间，只能靠 y 分。多张展开时 x 会撑到 0.3~0.7，所以 x 放宽。
                if gx > 0.25 && gx < 0.75 { result[.partner, default: []].append(h.rank) }
            } else if gx < 0.40 {
                result[.left, default: []].append(h.rank)
            } else if gx > 0.60 {
                result[.right, default: []].append(h.rank)
            }
            // 其余（中央下方那一行）= 我自己出的牌，不记 —— 用"手牌差额"补，避免同一张牌扣两次
        }
        return result
    }

    // MARK: - 核心匹配

    private struct Hit {
        let rank: String
        let score: Float
        let centerX: CGFloat   // 归一化 0...1（相对 ROI）
        let centerY: CGFloat
        let gx: Int            // 窗口左上角在网格里的列
        let gy: Int
    }

    /// 6x6 点积：粗筛唯一的乘加热点，36 次乘加。
    @inline(__always)
    private func dot36(_ a: UnsafePointer<Float>, _ b: UnsafePointer<Float>) -> Float {
        var s0: Float = 0, s1: Float = 0, s2: Float = 0, s3: Float = 0
        for i in stride(from: 0, to: 36, by: 4) {
            s0 += a[i] * b[i]
            s1 += a[i + 1] * b[i + 1]
            s2 += a[i + 2] * b[i + 2]
            s3 += a[i + 3] * b[i + 3]
        }
        return (s0 + s1) + (s2 + s3)
    }

    /// 24x24 单窗 NCC。模板已零均值单位方差，窗口在函数内自己归一化。
    /// 内循环走 UnsafePointer：Swift Array 下标每步带边界检查，这里是全流程唯一的热点。
    @inline(__always)
    private func ncc24(_ b: UnsafePointer<Float>, _ gw: Int, _ x: Int, _ y: Int,
                       _ t: UnsafePointer<Float>) -> Float {
        var sum: Float = 0
        var sumSq: Float = 0
        var cross: Float = 0
        var row = y * gw + x
        var ti = 0
        for _ in 0..<24 {
            for i in 0..<24 {
                let v = b[row + i]
                sum += v
                sumSq += v * v
                cross += v * t[ti + i]
            }
            row += gw
            ti += 24
        }
        let mean = sum / 576
        let variance = sumSq / 576 - mean * mean
        if variance <= 1e-6 { return -1 }
        return cross / 576 / sqrt(variance)
    }

    private typealias Int32Ptr = UnsafePointer<Int32>

    /// 掩膜版单窗 NCC：只比第 2..17 列（16 × 24 = 384 像素），窗口在这 384 像素上自己归一化。
    /// 模板（TemplateSet.masked）已经按同样的 384 像素做过零均值单位方差，所以
    /// `cross / 384 / sqrt(var)` 就是标准相关系数；被排除的右侧列不参与，
    /// 叠牌时下一张牌压上来的那几列不会再拖低分数。
    @inline(__always)
    private func nccMasked(_ b: UnsafePointer<Float>, _ gw: Int, _ x: Int, _ y: Int,
                           _ t: UnsafePointer<Float>) -> Float {
        var sum: Float = 0
        var sumSq: Float = 0
        var cross: Float = 0
        var row = y * gw + x + 2
        var ti = 2
        for _ in 0..<24 {
            for i in 0..<16 {
                let v = b[row + i]
                sum += v
                sumSq += v * v
                cross += v * t[ti + i]
            }
            row += gw
            ti += 24
        }
        let mean = sum / 384
        let variance = sumSq / 384 - mean * mean
        if variance <= 1e-6 { return -1 }
        return cross / 384 / sqrt(variance)
    }

    /// 积分图矩形和（w x h），O(1)。
    @inline(__always)
    private func rectSum(_ I: Int32Ptr, _ stride: Int, _ x: Int, _ y: Int,
                         _ w: Int, _ h: Int) -> Int32 {
        let x2 = x + w, y2 = y + h
        return I[y2 * stride + x2] - I[y * stride + x2]
             - I[y2 * stride + x] + I[y * stride + x]
    }

    /// 金字塔匹配主流程：6x6 粗筛 -> 聚类 -> ±radius 邻域 24x24 精算 -> NMS。
    private func match(image: UIImage,
                       roi: CGRect,
                       set: TemplateSet,
                       size: CGSize,
                       threshold: Float,
                       minDX: CGFloat,
                       minDY: CGFloat,
                       requireWhiteCard: Bool = false,
                       coarseThreshold: Float = 0.50,
                       flipV: Bool = true,
                       masked: Bool = false,
                       radius: Int = 2,
                       radiusX: Int? = nil) -> [Hit] {
        lastBestScore = 0
        guard let cg = image.cgImage, set.count > 0 else { return [] }

        let W = CGFloat(cg.width), H = CGFloat(cg.height)
        let px = CGRect(x: roi.minX * W, y: roi.minY * H,
                        width: roi.width * W, height: roi.height * H)
        guard px.width > 32, px.height > 32, let crop = cg.cropping(to: px) else { return [] }

        // 模板按 1334x750 标定；广播扩展可能降采样（1000x562），必须按输入宽度换算，
        // 否则窗口与字比例不符 -> 永远 0 命中
        let s = W / 1334.0
        let gw = Int(24 * px.width / (size.width * s))
        let gh = Int(24 * px.height / (size.height * s))
        guard gw > 30, gh > 30 else { return [] }

        // 一次绘制同时得到：归一化浮点缓冲（精算用）+ 定点积分图（块和 / 均值 / 方差）
        guard let grids = buildGrids(crop, width: gw, height: gh,
                                     withBright: requireWhiteCard, flipV: flipV)
        else { return [] }
        let buf = grids.buf
        let integral = grids.integral
        let bright = grids.bright

        let stride = gw + 1
        let ranks = set.ranks
        let n = ranks.count

        // 掩膜参数：只统计列 2..19 时，块宽 3；整窗时块宽 4
        let c0 = masked ? 2 : 0
        let cw = masked ? 18 : 24
        let blockW = cw / 6
        let blockNorm = 1 / Float(blockW * 4 * 255)
        // 掩膜后窗口变窄，白卡占比门槛要跟着放宽（K 那两张叠在一起时只有 0.60）
        let whiteRatio: Float = masked ? 0.45 : 0.65
        let coarseTpl = masked ? set.coarseMasked : set.coarse

        var coarseScore: [Float] = []
        var coarseX: [Int] = []
        var coarseY: [Int] = []
        var coarseIdx: [Int32] = []      // 每项 3 个 top rank 下标
        coarseScore.reserveCapacity(4096)
        coarseX.reserveCapacity(4096)
        coarseY.reserveCapacity(4096)
        coarseIdx.reserveCapacity(4096 * 3)

        // 粗候选点的 6x6 向量：堆上分配一次复用，避免每窗建数组 + 取地址
        let v6 = UnsafeMutablePointer<Float>.allocate(capacity: 36)
        v6.initialize(repeating: 0, count: 36)
        defer {
            v6.deinitialize(count: 36)
            v6.deallocate()
        }

        buf.withUnsafeBufferPointer { bp in
            integral.withUnsafeBufferPointer { ip in
                bright.withUnsafeBufferPointer { wip in
                    coarseTpl.withUnsafeBufferPointer { cp in
                        guard let base = bp.baseAddress,
                              let I = ip.baseAddress,
                              let T = cp.baseAddress else { return }
                        let WI: Int32Ptr? = requireWhiteCard ? wip.baseAddress : nil

                        var y = 0
                        while y + 24 <= gh {
                            var x = 0
                            while x + 24 <= gw {
                                // 白卡预筛：出牌只可能印在牌面白底上，先排除桌面/牌背/头像
                                if let wi = WI {
                                    let cnt = rectSum(wi, stride, x + c0, y, cw, 24)
                                    if Float(cnt) / Float(cw * 24) <= whiteRatio { x += 2; continue }
                                }
                                // 块和 -> 36 维缩略。积分图存的是 0...255 原值，
                                // 块和除以 blockW*4*255 才回到 0...1 灰度
                                var m: Float = 0
                                for j in 0..<6 {
                                    for i in 0..<6 {
                                        let sm = rectSum(I, stride, x + c0 + i * blockW, y + j * 4, blockW, 4)
                                        let v = Float(sm) * blockNorm
                                        v6[j * 6 + i] = v
                                        m += v
                                    }
                                }
                                m /= 36
                                var acc: Float = 0
                                for i in 0..<36 {
                                    let d = v6[i] - m
                                    acc += d * d
                                }
                                if acc <= 1e-8 { x += 2; continue }
                                let inv = 1 / sqrt(acc / 36)
                                for i in 0..<36 { v6[i] = (v6[i] - m) * inv }

                                // 与全部点数模板做 36 维点积，取前 3
                                var b1: Float = -9, b2: Float = -9, b3: Float = -9
                                var i1: Int32 = -1, i2: Int32 = -1, i3: Int32 = -1
                                var k = 0
                                while k < n {
                                    let sc = dot36(T + k * 36, UnsafePointer(v6))
                                    if sc > b1 {
                                        b3 = b2; i3 = i2
                                        b2 = b1; i2 = i1
                                        b1 = sc; i1 = Int32(k)
                                    } else if sc > b2 {
                                        b3 = b2; i3 = i2
                                        b2 = sc; i2 = Int32(k)
                                    } else if sc > b3 {
                                        b3 = sc; i3 = Int32(k)
                                    }
                                    k += 1
                                }
                                if b1 >= coarseThreshold && i1 >= 0 {
                                    coarseScore.append(b1)
                                    coarseX.append(x)
                                    coarseY.append(y)
                                    coarseIdx.append(i1)
                                    coarseIdx.append(i2)
                                    coarseIdx.append(i3)
                                }
                                x += 2
                            }
                            y += 2
                        }
                    }
                }
            }
        }

        guard !coarseScore.isEmpty else { return [] }

        // 聚类：按分数从高到低，与已保留簇距离不足就并入。
        // 手牌/出牌的点数间隔都远大于 minDX/2，不会把相邻的牌并掉。
        let order = coarseScore.indices.sorted { coarseScore[$0] > coarseScore[$1] }
        let rx = Float(minDX * s / 2)
        let ry = Float(minDY * s / 2)
        var clusterScore: [Float] = []
        var clusterX: [Int] = []
        var clusterY: [Int] = []
        var clusterIdx: [[Int32]] = []
        clusterScore.reserveCapacity(order.count / 4)

        for oi in order {
            let x = Float(coarseX[oi]), y = Float(coarseY[oi])
            var merged = false
            for c in 0..<clusterScore.count {
                if abs(x - Float(clusterX[c])) < rx && abs(y - Float(clusterY[c])) < ry {
                    merged = true
                    break
                }
            }
            guard !merged else { continue }
            clusterScore.append(coarseScore[oi])
            clusterX.append(coarseX[oi])
            clusterY.append(coarseY[oi])
            clusterIdx.append([coarseIdx[oi * 3], coarseIdx[oi * 3 + 1], coarseIdx[oi * 3 + 2]])
        }

        // 邻域精算
        var hits: [Hit] = []
        hits.reserveCapacity(clusterScore.count)
        let r = radius
        let rxr = radiusX ?? radius
        // v50：邻域放大后（出牌区 ±6 格）每个簇的开销是原来的 6 倍多。
        // 簇是按粗筛分从高到低排的，真牌面一定排在前面，所以只精算前 140 个，
        // 保证一帧的计算量有上界（约 140 x 507 x 384 ≈ 2700 万次乘加）。
        let refineCount = min(clusterScore.count, 140)

        buf.withUnsafeBufferPointer { bp in
            let fullTpl = masked ? set.masked : set.full
            fullTpl.withUnsafeBufferPointer { fp in
                guard let base = bp.baseAddress, let F = fp.baseAddress else { return }
                for c in 0..<refineCount {
                    var bestScore: Float = -9
                    var bestRank = -1
                    var bx = 0
                    var by = 0
                    for dy in -r...r {
                        for dx in -rxr...rxr {
                            let xx = clusterX[c] + dx
                            let yy = clusterY[c] + dy
                            if xx < 0 || yy < 0 || xx + 24 > gw || yy + 24 > gh { continue }
                            for idx in clusterIdx[c] where idx >= 0 {
                                let sc = masked
                                    ? nccMasked(base, gw, xx, yy, F + Int(idx) * 576)
                                    : ncc24(base, gw, xx, yy, F + Int(idx) * 576)
                                if sc > bestScore {
                                    bestScore = sc
                                    bestRank = Int(idx)
                                    bx = xx
                                    by = yy
                                }
                            }
                        }
                    }
                    if bestScore > lastBestScore { lastBestScore = bestScore }
                    guard bestRank >= 0, bestScore >= threshold else { continue }
                    hits.append(Hit(rank: ranks[bestRank], score: bestScore,
                                    centerX: (CGFloat(bx) + 12) / CGFloat(gw),
                                    centerY: (CGFloat(by) + 12) / CGFloat(gh),
                                    gx: bx, gy: by))
                }
            }
        }

        // NMS：同一张牌只保留一个点数
        hits.sort { $0.score > $1.score }
        var kept: [Hit] = []
        kept.reserveCapacity(hits.count)
        for h in hits {
            let clash = kept.contains { k in
                abs(h.centerX - k.centerX) * px.width < minDX * s &&
                abs(h.centerY - k.centerY) * px.height < minDY * s
            }
            if !clash { kept.append(h) }
        }
        return kept.sorted { $0.centerX < $1.centerX }
    }

    // MARK: - 像素到网格

    /// 一次绘制拿到三份网格数据：
    ///  - buf     : 0...1 灰度（精算 NCC 用，窗口内再各自归一化）
    ///  - integral: 0...255 灰度原值的 Int32 积分图（块和 / 窗口均值方差用）
    ///  - bright  : 「raw > 158」的二值积分图（白卡预筛用）
    ///
    /// 用整数积分图而不是浮点累加，是因为 gw*gh 最大十几万，Float 累加到十万量级后
    /// 相邻像素的差分会被尾数精度吃掉，块和会失真。整数量化后精度是 1/255，稳得多。
    private func buildGrids(_ cg: CGImage, width: Int, height: Int,
                            withBright: Bool, flipV: Bool)
        -> (buf: [Float], integral: [Int32], bright: [Int32])? {
        let cs = CGColorSpaceCreateDeviceGray()
        guard let ctx = CGContext(data: nil, width: width, height: height,
                                  bitsPerComponent: 8, bytesPerRow: width,
                                  space: cs, bitmapInfo: CGImageAlphaInfo.none.rawValue)
        else { return nil }
        ctx.interpolationQuality = .low
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height)))
        guard let data = ctx.data else { return nil }
        let p = data.assumingMemoryBound(to: UInt8.self)

        // 真机上 ctx.draw 出来的 data 是上下颠倒的（实测牌角标匹配分只有 0.5 左右，
        // 翻转后 0.98）。这里不靠修改 CTM，而是直接按行倒序拷贝 —— 结果确定，也不影响插值位置。
        let count = width * height
        var raw = [UInt8](repeating: 0, count: count)
        raw.withUnsafeMutableBufferPointer { dst in
            guard let d = dst.baseAddress else { return }
            if flipV {
                for j in 0..<height {
                    let src = (height - 1 - j) * width
                    let dstRow = j * width
                    for i in 0..<width { d[dstRow + i] = p[src + i] }
                }
            } else {
                for i in 0..<count { d[i] = p[i] }
            }
        }

        var buf = [Float](repeating: 0, count: count)
        var integral = [Int32](repeating: 0, count: (width + 1) * (height + 1))
        var bright = withBright ? [Int32](repeating: 0, count: (width + 1) * (height + 1))
                                : [Int32]()
        let stride = width + 1

        buf.withUnsafeMutableBufferPointer { b in
            guard let bp = b.baseAddress else { return }
            integral.withUnsafeMutableBufferPointer { g in
                guard let gp = g.baseAddress else { return }
                bright.withUnsafeMutableBufferPointer { w in
                    let wp: UnsafeMutablePointer<Int32>? = withBright ? w.baseAddress : nil
                    raw.withUnsafeBufferPointer { r in
                        guard let rp = r.baseAddress else { return }
                        for j in 0..<height {
                            var rowSum: Int32 = 0
                            var rowWhite: Int32 = 0
                            let srcRow = j * width
                            let gRow = (j + 1) * stride
                            let gPrev = j * stride
                            for i in 0..<width {
                                let v = rp[srcRow + i]
                                bp[srcRow + i] = Float(v) * 0.003921568627     // /255
                                let q = Int32(v)
                                rowSum += q
                                gp[gRow + i + 1] = gp[gPrev + i + 1] + rowSum
                                if let wp = wp {
                                    if v > 158 { rowWhite += 1 }   // 158/255 ≈ 0.62
                                    wp[gRow + i + 1] = wp[gPrev + i + 1] + rowWhite
                                }
                            }
                        }
                    }
                }
            }
        }
        return (buf, integral, bright)
    }

    /// CGImage -> 网格灰度（0...1，不归一化），用于帧间像素差。
    private func rawGray(_ cg: CGImage, width: Int, height: Int) -> [Float]? {
        let cs = CGColorSpaceCreateDeviceGray()
        guard let ctx = CGContext(data: nil, width: width, height: height,
                                  bitsPerComponent: 8, bytesPerRow: width,
                                  space: cs, bitmapInfo: CGImageAlphaInfo.none.rawValue)
        else { return nil }
        ctx.interpolationQuality = .low
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height)))
        guard let data = ctx.data else { return nil }
        let ptr = data.assumingMemoryBound(to: UInt8.self)
        var vals = [Float](repeating: 0, count: width * height)
        for i in 0..<(width * height) { vals[i] = Float(ptr[i]) / 255 }
        return vals
    }
}
