import Foundation
import Vision
import CoreImage
import UIKit

/// 牌面识别：两份模板
///  - hand_templates.json : 底部手牌角标（36x40 窗口）
///  - played_templates.json: 出牌区角标（28x34 窗口）
/// 算法与 PC 原型一致：灰度 -> 缩放 -> 零均值单位方差 -> 逐窗 NCC（等价 TM_CCOEFF_NORMED）。
///
/// v40 关键改动（"啥都不会读取了" 的根因是算力）：
///  - 每帧全区域 × 13 模板 × 滑动窗口，一次约 5 亿次乘加，真机上单帧要几秒；
///    帧却每 0.5s 来一张 → 识别队列永久堵死，手牌永远锁不上、出牌永远记不到。
///  - 现在改成"只在画面变化时识别"：每帧只做两次极轻量的降采样差分（约 1ms），
///    静止时完全不算模板；同时 NCC 内循环改用 UnsafePointer，跑得更快。
final class CardRecognizer {
    private let handTemplates: [String: [Float]]
    private let playedTemplates: [String: [Float]]
    /// 大小王角标是竖排 5 字母 JOKER（14x50 窗口），与横排数字模板结构不同，单独一份模板。
    private let jokerTemplates: [String: [Float]]
    /// 诊断：最近一次 match() 扫到的全局最高分（无论是否过阈值）
    private(set) var lastBestScore: Float = 0
    /// 诊断：最近一次手牌匹配的最高分（王那次匹配会覆盖 lastBestScore，单独留一份）
    private(set) var lastHandBest: Float = 0
    /// 诊断：最近一次出牌识别命中数
    private(set) var lastPlayCount = 0

    /// v40：手牌区。左边界从 0.09 收到 0.075，避免最左边的王角标被切掉一半。
    private let handRegion = CGRect(x: 0.075, y: 0.622, width: 0.915, height: 0.312)
    /// v38：按用户实机红框标定的出牌区（1335x752 上 x250-1084 / y134-470）。
    private let tableRegion = CGRect(x: 0.187, y: 0.178, width: 0.625, height: 0.447)

    /// 差分基准：上一次的手牌区 / 桌面区灰度
    private var prevHandGrid: [Float]?
    private var prevTableGrid: [Float]?

    init() {
        handTemplates = Self.load("hand_templates")
        playedTemplates = Self.load("played_templates")
        jokerTemplates = Self.load("joker_templates")
    }

    private static func load(_ name: String) -> [String: [Float]] {
        guard let url = Bundle.main.url(forResource: name, withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [:] }
        // JSON 里模板可能是嵌套数组（24 行 × 24 列）或扁平数组（576 个数），必须两种都兼容
        var out: [String: [Float]] = [:]
        for (key, value) in obj {
            var arr: [Float]?
            if let flat = value as? [Double] {
                arr = flat.map(Float.init)
            } else if let rows = value as? [[Double]] {
                arr = rows.flatMap { $0.map(Float.init) }
            }
            guard let a = arr, a.count == 24 * 24 else { continue }
            // 模板预先零均值单位方差：逐窗 NCC 要求两边都归一化
            let mean = a.reduce(0, +) / Float(a.count)
            let std = sqrt(a.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Float(a.count)) + 1e-6
            out[key] = a.map { ($0 - mean) / std }
        }
        return out
    }

    /// 诊断：已加载的模板个数（0 = JSON 没加载成功）
    var templateCount: Int { handTemplates.count }

    // MARK: - 变化检测（每帧只跑这个）

    /// 手牌区 / 桌面出牌区的变化像素比例。
    /// 静止时精确为 0（同一路视频源，无噪声抖动），出牌/换手时 0.05~0.4。
    /// 识别只在变化时触发——这是把单帧几秒的开销压到几乎为零的关键。
    func sceneChanged(in image: UIImage) -> (hand: Float, table: Float) {
        guard let cg = image.cgImage else { return (1, 1) }
        let hand = diffRatio(cg, roi: handRegion, w: 128, h: 26, prev: &prevHandGrid)
        let table = diffRatio(cg, roi: tableRegion, w: 96, h: 44, prev: &prevTableGrid)
        return (hand, table)
    }

    func resetDiffs() {
        prevHandGrid = nil
        prevTableGrid = nil
    }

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
        for i in 0..<g.count where abs(g[i] - p[i]) > 0.16 { changed += 1 }
        return Float(changed) / Float(g.count)
    }

    // MARK: - 对外接口

    /// 识别底部手牌（开局用），返回点数数组
    func recognizeHand(in image: UIImage) -> [String] {
        var hits = match(image: image, roi: handRegion, templates: handTemplates,
                         size: CGSize(width: 36, height: 40), threshold: 0.80,
                         minDX: 26, minDY: 40, refine: true)
        lastHandBest = lastBestScore
        // 大小王单独匹配。竖排 JOKER 14x50 窗口。
        // v40：阈值 0.85 -> 0.93。实测数字牌左边缘会被王模板刷到 0.87-0.89（本局误报成小王），
        // 而真实王角标在清晰帧能到 0.94-0.98，抬到 0.93 只留真命中。
        if !jokerTemplates.isEmpty {
            let jokerHits = match(image: image, roi: handRegion, templates: jokerTemplates,
                                  size: CGSize(width: 14, height: 50), threshold: 0.93,
                                  minDX: 30, minDY: 40, refine: true)
            hits.append(contentsOf: jokerHits)
        }
        // 按 x 排序，保持从左到右的手牌顺序
        return hits.sorted { $0.centerX < $1.centerX }.map { $0.rank }
    }

    /// v31：计算三家出牌区相对上一帧的变化像素比例（保留给诊断用）
    func playRegionDiff(in image: UIImage) -> [Seat: Float] {
        var out: [Seat: Float] = [.left: 0, .selfPlayer: 0, .right: 0]
        guard let cg = image.cgImage else { return out }
        let W = CGFloat(cg.width), H = CGFloat(cg.height)
        for seat in Seat.allCases {
            guard let roi = playRegions[seat] else { continue }
            let px = CGRect(x: roi.minX * W, y: roi.minY * H,
                            width: roi.width * W, height: roi.height * H)
            guard let crop = cg.cropping(to: px),
                  let g = rawGray(crop, width: diffGridW, height: diffGridH) else { continue }
            if let prev = prevPlayGrids[seat], prev.count == g.count {
                var changed = 0
                for i in 0..<g.count {
                    if abs(g[i] - prev[i]) > 0.16 { changed += 1 }  // 灰度差 > 40/255
                }
                out[seat] = Float(changed) / Float(g.count)
            }
            prevPlayGrids[seat] = g
        }
        return out
    }

    private var prevPlayGrids: [Seat: [Float]] = [:]
    private let diffGridW = 96
    private let diffGridH = 96
    private let playRegions: [Seat: CGRect] = [
        .selfPlayer: CGRect(x: 0.457, y: 0.187, width: 0.090, height: 0.360),
        .left:       CGRect(x: 0.202, y: 0.293, width: 0.075, height: 0.140),
        .right:      CGRect(x: 0.727, y: 0.293, width: 0.079, height: 0.140)
    ]

    /// 新局时清空差分的上一帧基准，避免上一局的画面残留触发
    func resetPlayDiff() {
        prevPlayGrids = [:]
        resetDiffs()
    }

    /// 识别桌面出牌区，按座位分组。
    /// v40：打开 refine。出牌角标同样是 3px 量化的受害者——同一张 7 粗扫只有 0.70（被 0.80 挡掉），
    /// 对齐后能到 0.90。出牌只在画面变化时跑，多一次精修不影响流畅度。
    func recognizePlays(in image: UIImage) -> [Seat: [String]] {
        var result: [Seat: [String]] = [.left: [], .selfPlayer: [], .right: []]
        let hits = match(image: image, roi: tableRegion, templates: playedTemplates,
                         size: CGSize(width: 28, height: 34), threshold: 0.82,
                         minDX: 24, minDY: 34, requireWhiteCard: true, refine: true)
        lastPlayCount = hits.count
        for h in hits {
            // 归一化全图坐标：tableRegion 起点 + 窗口在 ROI 内的相对位置
            let gx = tableRegion.minX + h.centerX * tableRegion.width
            let gy = tableRegion.minY + h.centerY * tableRegion.height
            let seat: Seat
            if gy < 0.28 {
                seat = .selfPlayer   // 上家：顶部中间
            } else if gx < 0.35 {
                seat = .left
            } else if gx > 0.65 {
                seat = .right
            } else {
                seat = .selfPlayer   // 中间：我方出的牌
            }
            result[seat, default: []].append(h.rank)
        }
        return result
    }

    // MARK: - 核心匹配

    private struct Hit {
        let rank: String
        let score: Float
        let centerX: CGFloat   // 归一化 0...1
        let centerY: CGFloat
        let gx: Int            // 窗口左上角在网格里的列（精修用，避免浮点回算丢一格）
        let gy: Int
    }

    /// 单窗口 NCC。buf 是整块 ROI 的零均值单位方差灰度，tpl 是同样归一化的 24x24 模板。
    /// 内循环走 UnsafePointer：Swift Array 的下标每步都做边界检查 + 可能的独占访问校验，
    /// 在这里会慢 2-4 倍，而这是全流程唯一的热点。
    @inline(__always)
    private func nccPtr(_ b: UnsafePointer<Float>, _ gw: Int, _ x: Int, _ y: Int,
                        _ t: UnsafePointer<Float>, _ n: Float) -> Float {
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
        let mean = sum / n
        let variance = sumSq / n - mean * mean
        // 方差过小的纯色窗口（牌背/桌面）直接跳过，避免除零放大噪声
        if variance <= 1e-6 { return -1 }
        return cross / n / sqrt(variance)
    }

    private func match(image: UIImage,
                       roi: CGRect,
                       templates: [String: [Float]],
                       size: CGSize,
                       threshold: Float,
                       minDX: CGFloat,
                       minDY: CGFloat,
                       requireWhiteCard: Bool = false,
                       refine: Bool = false) -> [Hit] {
        guard let cg = image.cgImage, !templates.isEmpty else { return [] }
        let W = CGFloat(cg.width), H = CGFloat(cg.height)
        let px = CGRect(x: roi.minX * W, y: roi.minY * H,
                        width: roi.width * W, height: roi.height * H)
        guard let crop = cg.cropping(to: px) else { return [] }

        // 模板按 1334x750 标定；广播扩展会降采样（0.75 倍 -> 1000x562），
        // 必须按输入宽度比例换算模板像素尺寸，否则滑窗窗口与实际字比例不符 -> 永远 0 命中
        let calibW: CGFloat = 1334
        let s = W / calibW

        // 把 ROI 缩放到「模板尺寸」的网格：每个候选窗口对应 24x24
        let gw = Int(CGFloat(24) * px.width / (size.width * s))
        let gh = Int(CGFloat(24) * px.height / (size.height * s))
        guard gw > 24, gh > 24,
              let buf = grayBuffer(crop, width: gw, height: gh) else {
            lastBestScore = 0
            return []
        }
        lastBestScore = 0

        // 白牌面检测：真出牌是「深色数字印在白牌上」，牌背/桌面/头像都是暗色。
        // 预计算亮像素积分图，查询任意窗口 O(1)，只有 >0.65 才是白牌面。
        var brightIntegral: [Int]? = nil
        if requireWhiteCard, let rawGrayBuf = rawGray(crop, width: gw, height: gh) {
            var integral = [Int](repeating: 0, count: (gw + 1) * (gh + 1))
            for j in 0..<gh {
                for i in 0..<gw {
                    let v = rawGrayBuf[j * gw + i] > 0.62 ? 1 : 0
                    integral[(j + 1) * (gw + 1) + (i + 1)] =
                        integral[j * (gw + 1) + (i + 1)]
                        + integral[(j + 1) * (gw + 1) + i]
                        - integral[j * (gw + 1) + i] + v
                }
            }
            brightIntegral = integral
        }
        func isWhiteCard(_ x: Int, _ y: Int) -> Bool {
            guard let integral = brightIntegral else { return true }
            let x2 = x + 24, y2 = y + 24
            let cnt = integral[y2 * (gw + 1) + x2]
                    - integral[y * (gw + 1) + x2]
                    - integral[y2 * (gw + 1) + x]
                    + integral[y * (gw + 1) + x]
            return Float(cnt) / Float(576) > 0.65
        }

        // 两阶段匹配。粗扫步长 2 格在 1334 基准下等于 3px 量化，
        // 对齐误差会把刚好卡在阈值附近的牌漏掉——实测 J 真值 0.96 掉到 0.79、
        // 第二张 8 掉到 0.799，都被 0.80 阈值挡在门外（"手牌又不会识别"的根因）。
        // 解法：粗扫把阈值放低 0.10 收候选，再在 ±1 格内精修取最高分，精度回到 1.5px。
        let coarseThreshold = refine ? max(threshold - 0.10, 0.60) : threshold
        var raw: [Hit] = []
        let n = Float(576)

        buf.withUnsafeBufferPointer { bufPtr in
            guard let base = bufPtr.baseAddress else { return }
            for (rank, tpl) in templates {
                tpl.withUnsafeBufferPointer { tp in
                    guard let t = tp.baseAddress else { return }
                    var y = 0
                    while y + 24 <= gh {
                        var x = 0
                        while x + 24 <= gw {
                            if requireWhiteCard && !isWhiteCard(x, y) {
                                x += 2
                                continue
                            }
                            let score = nccPtr(base, gw, x, y, t, n)
                            if score > lastBestScore { lastBestScore = score }
                            if score >= coarseThreshold {
                                raw.append(Hit(rank: rank, score: score,
                                               centerX: (CGFloat(x) + 12) / CGFloat(gw),
                                               centerY: (CGFloat(y) + 12) / CGFloat(gh),
                                               gx: x, gy: y))
                            }
                            x += 2
                        }
                        y += 2
                    }
                }
            }

            // 精修：对每个粗候选在 ±1 格（±1.5px）内找最高分
            guard refine else { return }
            var refined: [Hit] = []
            refined.reserveCapacity(raw.count)
            for c in raw {
                guard let tpl = templates[c.rank] else { continue }
                let bx0 = c.gx
                let by0 = c.gy
                var bestScore = c.score
                var bx = bx0
                var by = by0
                tpl.withUnsafeBufferPointer { tp in
                    guard let t = tp.baseAddress else { return }
                    for dy in -1...1 {
                        for dx in -1...1 {
                            if dx == 0 && dy == 0 { continue }
                            let xx = bx0 + dx
                            let yy = by0 + dy
                            if xx < 0 || yy < 0 || xx + 24 > gw || yy + 24 > gh { continue }
                            let sc = nccPtr(base, gw, xx, yy, t, n)
                            if sc > bestScore { bestScore = sc; bx = xx; by = yy }
                        }
                    }
                }
                if bestScore > lastBestScore { lastBestScore = bestScore }
                if bestScore >= threshold {
                    refined.append(Hit(rank: c.rank, score: bestScore,
                                       centerX: (CGFloat(bx) + 12) / CGFloat(gw),
                                       centerY: (CGFloat(by) + 12) / CGFloat(gh),
                                       gx: bx, gy: by))
                }
            }
            raw = refined
        }

        // NMS：同一张牌只保留一个点数字数（minDX/minDY 也按标定比例换算）
        raw.sort { $0.score > $1.score }
        var kept: [Hit] = []
        for h in raw {
            let clash = kept.contains { k in
                abs(h.centerX - k.centerX) * px.width < minDX * s &&
                abs(h.centerY - k.centerY) * px.height < minDY * s
            }
            if !clash { kept.append(h) }
        }
        return kept.sorted { $0.centerX < $1.centerX }
    }

    /// v31：CGImage -> 网格灰度（0...1，不做归一化），用于帧间像素差。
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
        var vals = [Float]()
        vals.reserveCapacity(width * height)
        for j in 0..<height {
            let rowBase = j * width
            for i in 0..<width { vals.append(Float(ptr[rowBase + i]) / 255) }
        }
        return vals
    }

    /// CGImage -> 网格灰度，零均值单位方差
    private func grayBuffer(_ cg: CGImage, width: Int, height: Int) -> [Float]? {
        let cs = CGColorSpaceCreateDeviceGray()
        guard let ctx = CGContext(data: nil, width: width, height: height,
                                  bitsPerComponent: 8, bytesPerRow: width,
                                  space: cs, bitmapInfo: CGImageAlphaInfo.none.rawValue)
        else { return nil }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height)))
        guard let data = ctx.data else { return nil }
        let ptr = data.assumingMemoryBound(to: UInt8.self)
        var vals = [Float]()
        vals.reserveCapacity(width * height)
        // CGContext 创建的 bitmap data 内存布局与图像一致（第 0 行 = 图像顶部），
        // 与 OpenCV/模板的左上原点约定相同，绝不能翻转！
        for j in 0..<height {
            let rowBase = j * width
            for i in 0..<width { vals.append(Float(ptr[rowBase + i]) / Float(255)) }
        }
        let mean = vals.reduce(0, +) / Float(vals.count)
        let variance = vals.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Float(vals.count)
        let std = sqrt(variance) + 1e-6
        return vals.map { ($0 - mean) / std }
    }
}
