import Foundation
import Vision
import CoreImage
import UIKit

/// 牌面识别：两份模板
///  - hand_templates.json : 底部手牌角标（32x36）
///  - played_templates.json: 出牌区角标（约 48x56，字号更大）
/// 算法与 PC 原型一致：灰度归一化 -> 缩放到 24x24 -> 零均值单位方差 -> 相关匹配。
final class CardRecognizer {
    private let handTemplates: [String: [Float]]
    private let playedTemplates: [String: [Float]]
    /// v37：大小王角标是竖排 JOKER（14x50 窗口），与横排数字模板结构不同，
    /// 单独一份模板、单独一次匹配，不能混进 handTemplates（36x40）。
    private let jokerTemplates: [String: [Float]]
    /// 诊断：最近一次 match() 扫到的全局最高分（无论是否过阈值）
    private(set) var lastBestScore: Float = 0
    /// v31：上一帧三家出牌区灰度（0...1），用于帧间差异边沿触发
    private var prevPlayGrids: [Seat: [Float]] = [:]
    private let diffGridW = 96
    private let diffGridH = 96
    /// v32：三家真实出牌区（归一化坐标，对照 1334x750 实拍）
    ///  - 上家：画面中央偏上，出的牌竖着叠放（10 在上、6 在下）
    ///  - 左家 / 右家：画面左右两侧中部
    /// v31 曾把框设到顶部记牌器(y0.013)和两侧头像/牌背墙，完全没覆盖真实出牌区 → 误报。
    private let playRegions: [Seat: CGRect] = [
        .selfPlayer: CGRect(x: 0.457, y: 0.187, width: 0.090, height: 0.360),
        .left:       CGRect(x: 0.202, y: 0.293, width: 0.075, height: 0.140),
        .right:      CGRect(x: 0.727, y: 0.293, width: 0.079, height: 0.140)
    ]
    /// v35：整片桌面大滑窗（cardRecorder 思路——不框死位置，出牌堆会随牌数左右移动）。
    /// 排除顶部记牌器(y<0.15)、底部手牌(y>0.62)、两侧头像(x<0.08/x>0.92)。
    /// 牌背没有数字，天然不会被数字模板命中 → 不会像旧方案那样刷屏误报。
    /// v38：按用户实机红框标定的出牌区（1335x752 上 x250-1084 / y134-470）。
    /// 之前 x0.08-0.92 太宽，会扫到两侧头像/牌堆，刷出一堆 8 的误报。
    /// 红框只保留中央真正的出牌区域，左右收窄到 0.187-0.812。
    private let tableRegion = CGRect(x: 0.187, y: 0.178, width: 0.625, height: 0.447)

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
        // JSON 里模板可能是嵌套数组（24 行 × 24 列）或扁平数组（576 个数），
        // 必须两种都兼容——此前只支持扁平格式，嵌套格式 cast 失败静默返回空模板 → 永远 0 命中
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

    // MARK: - 对外接口

    /// 识别底部手牌（开局用），返回点数数组
    func recognizeHand(in image: UIImage) -> [String] {
        // 底部手牌区域，归一化坐标（相对 1334x750）
        let roi = CGRect(x: 0.09, y: 0.627, width: 0.90, height: 0.306)
        // v32：模板从旧视频的大字角标抠取（36x44 区域缩放到 24x24），
        // 滑窗尺寸必须匹配 36x40，否则只认出 12 张（漏掉全部 5/2/9/3）。
        // 32x36 是 v29 小角标模板的尺寸，套在大字角标上会大面积漏认。
        var hits = match(image: image, roi: roi, templates: handTemplates,
                         size: CGSize(width: 36, height: 40), threshold: 0.80,
                         minDX: 26, minDY: 40, refine: true)
        // v37：大小王单独匹配。竖排 JOKER 14x50 窗口，阈值 0.85。
        // 离线验证（3 张实机截图）：图2 大王0.977/小王0.982，图3 找回 v36 漏掉的大王0.955。
        if !jokerTemplates.isEmpty {
            let jokerHits = match(image: image, roi: roi, templates: jokerTemplates,
                                  size: CGSize(width: 14, height: 50), threshold: 0.85,
                                  minDX: 20, minDY: 36, refine: true)
            hits.append(contentsOf: jokerHits)
        }
        // 按 x 排序，保持从左到右的手牌顺序
        return hits.sorted { $0.centerX < $1.centerX }.map { $0.rank }
    }

    /// v31：计算三家出牌区相对上一帧的变化像素比例。
    /// 视频验证：静止时精确 = 0，出牌时 0.10~0.35，结算界面 0.7~0.8。
    /// 这是边沿触发的基础——静止期严格为 0，不会像签名法那样抖动重复计数。
    /// 只算灰度差，极轻量，每帧都跑。
    func playRegionDiff(in image: UIImage) -> [Seat: Float] {
        var out: [Seat: Float] = [.left: 0, .selfPlayer: 0, .right: 0]
        guard let cg = image.cgImage else {
            prevPlayGrids = [:]
            return out
        }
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

    /// 新局时清空差分的上一帧基准，避免上一局的画面残留触发
    func resetPlayDiff() {
        prevPlayGrids = [:]
    }

    /// 识别三个出牌位，按座位分组。
    /// v31：改为三家各自独立 ROI（此前用中央大 ROI 按 centerX/centerY 猜座位，
    /// 而真实出牌区在顶部/两侧，中央是空桌面 → 认出来的都是误报）。
    func recognizePlays(in image: UIImage) -> [Seat: [String]] {
        var result: [Seat: [String]] = [.left: [], .selfPlayer: [], .right: []]
        // v35：cardRecorder 思路——整片桌面大滑窗找数字角标，再按 x 坐标归座位。
        // 出牌堆会随牌数左右移动，固定小框会漏；大滑窗不会。
        // 模板 13 点数齐全（从原视频逐帧抠的干净数字，26x30 窗口，0.80 阈值）。
        // 离线验证：右家出的 5 得 0.96 分，第二候选 0.76——字体完全对上。
        let hits = match(image: image, roi: tableRegion, templates: playedTemplates,
                         size: CGSize(width: 26, height: 30), threshold: 0.80,
                         minDX: 22, minDY: 30, requireWhiteCard: true)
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
        guard let cg = image.cgImage else { return [] }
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

        // v35：白牌面检测。真出牌是「深色数字印在白牌上」，牌背/桌面/头像都是暗色。
        // 离线统计：白牌亮像素(>0.62)占比 0.86，牌背 0.34，头像 0.5，桌面 0.0。
        // 预计算亮像素积分图，查询任意窗口 O(1)，只有 >0.65 才是白牌面，挡掉 A/7 在暗纹理上的误报。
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

        var raw: [Hit] = []
        let n = Float(576)

        // v38：网格 NCC（逐窗零均值归一化，等价 TM_CCOEFF_NORMED）
        func ncc(_ x: Int, _ y: Int, _ tpl: [Float]) -> Float {
            var sum: Float = 0
            var sumSq: Float = 0
            var cross: Float = 0
            for j in 0..<24 {
                let row = (y + j) * gw + x
                for i in 0..<24 {
                    let v = buf[row + i]
                    sum += v
                    sumSq += v * v
                    cross += v * tpl[j * 24 + i]
                }
            }
            let mean = sum / n
            let variance = sumSq / n - mean * mean
            // 方差过小的纯色窗口（牌背/桌面）直接跳过，避免除零放大噪声
            if variance <= 1e-6 { return -1 }
            return cross / n / sqrt(variance)
        }

        // v38：两阶段匹配。粗扫步长 2 格在 1334 基准下等于 3px 量化，
        // 对齐误差会把刚好卡在阈值附近的牌漏掉——实测 J 真值 0.96 掉到 0.79、
        // 第二张 8 掉到 0.799，都被 0.80 阈值挡在门外（"手牌又不会识别"的根因）。
        // 解法：粗扫把阈值放低 0.10 收候选，再在 ±1 格内精修取最高分，精度回到 1.5px。
        let coarseThreshold = refine ? max(threshold - 0.10, 0.60) : threshold
        var coarse: [(rank: String, x: Int, y: Int, score: Float)] = []

        for (rank, tpl) in templates {
            var y = 0
            while y + 24 <= gh {
                var x = 0
                while x + 24 <= gw {
                    // v35：暗色窗口（牌背/桌面/头像）直接跳过，不做 NCC
                    if requireWhiteCard && !isWhiteCard(x, y) {
                        x += 2
                        continue
                    }
                    let score = ncc(x, y, tpl)
                    if score > lastBestScore { lastBestScore = score }
                    if score >= coarseThreshold {
                        coarse.append((rank, x, y, score))
                    }
                    x += 2
                }
                y += 2
            }
        }

        // 精修：对每个粗候选在 ±1 格（±1.5px）内找最高分
        for c in coarse {
            guard let tpl = templates[c.rank] else { continue }
            var bestScore = c.score
            var bx = c.x
            var by = c.y
            if refine {
                for dy in -1...1 {
                    for dx in -1...1 {
                        if dx == 0 && dy == 0 { continue }
                        let xx = c.x + dx
                        let yy = c.y + dy
                        if xx < 0 || yy < 0 || xx + 24 > gw || yy + 24 > gh { continue }
                        let sc = ncc(xx, yy, tpl)
                        if sc > bestScore { bestScore = sc; bx = xx; by = yy }
                    }
                }
            }
            if bestScore > lastBestScore { lastBestScore = bestScore }
            if bestScore >= threshold {
                raw.append(Hit(rank: c.rank, score: bestScore,
                               centerX: (CGFloat(bx) + 12) / CGFloat(gw),
                               centerY: (CGFloat(by) + 12) / CGFloat(gh)))
            }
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
    /// 与 grayBuffer 分开：差分需要保留绝对亮度，归一化会把静止画面也变成噪声。
    private func rawGray(_ cg: CGImage, width: Int, height: Int) -> [Float]? {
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
        for j in 0..<height {
            let rowBase = j * width
            for i in 0..<width { vals.append(Float(ptr[rowBase + i]) / 255) }
        }
        return vals
    }

    /// CGImage -> 24x24 网格灰度，零均值单位方差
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
        // v15 曾误加上下翻转，导致模板匹配的是倒置图像：严格 NCC 下分数从 0.99 掉到 0.84（擦边），
        // 手牌从 25 张掉到 2 张。这里按正序读取。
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
