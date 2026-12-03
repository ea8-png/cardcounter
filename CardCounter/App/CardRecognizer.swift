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
    /// 诊断：最近一次 match() 扫到的全局最高分（无论是否过阈值）
    private(set) var lastBestScore: Float = 0

    init() {
        handTemplates = Self.load("hand_templates")
        playedTemplates = Self.load("played_templates")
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
        return match(image: image, roi: roi, templates: handTemplates,
                     size: CGSize(width: 32, height: 36), threshold: 0.80,
                     minDX: 26, minDY: 40).map { $0.rank }
    }

    /// 识别三个出牌位，按座位分组
    func recognizePlays(in image: UIImage) -> [Seat: [String]] {
        let roi = CGRect(x: 0.15, y: 0.30, width: 0.71, height: 0.287)
        // 出牌识别：只保留 7 个清晰数字角标模板（10/2/4/7/A/K/Q）。
        // v25 从结算界面抠的 8/9 是近乎纯色块、3/5/6 是牌背条纹，这些坏模板
        // 在没有任何牌的准备/结算画面能刷出 0.8+ NCC → 没出牌就记数字、只有 8/9 读出。
        // 删掉坏模板后：空白画面最高 0.43，真实出牌 0.48~0.58，阈值 0.50。
        let hits = match(image: image, roi: roi, templates: playedTemplates,
                         size: CGSize(width: 48, height: 56), threshold: 0.50,
                         minDX: 35, minDY: 50)
        var result: [Seat: [String]] = [.left: [], .selfPlayer: [], .right: []]
        for h in hits {
            // v28 分区修正（对照真实画面）：
            //  - 顶部中央（y 靠上）是"上"家出的牌 → .selfPlayer（UI 里显示为"上"）
            //  - 左侧是 .left，右侧是 .right
            //  - 中间偏下是我方刚出的牌，不属于任何对手，直接跳过
            // 之前只按 centerX 分三档，把"我方出的牌"误算进"上"，是"记错牌"的根因之一。
            let seat: Seat?
            if h.centerY < 0.42 {
                seat = h.centerX < 0.32 ? .left : (h.centerX > 0.68 ? .right : .selfPlayer)
            } else {
                // 画面下半部分的出牌：只认左右两侧玩家，中间是我方自己的出牌区，不记
                if h.centerX < 0.28 { seat = .left }
                else if h.centerX > 0.72 { seat = .right }
                else { seat = nil }
            }
            if let s = seat { result[s, default: []].append(h.rank) }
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
                       minDY: CGFloat) -> [Hit] {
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

        var raw: [Hit] = []
        for (rank, tpl) in templates {
            // 逐窗归一化互相关（等价于 OpenCV TM_CCOEFF_NORMED，分数 ∈ [-1,1]）。
            // 之前用「全局归一化图 × 零均值模板」的点乘，分数能虚高到 1.05，
            // 牌背纹理也能刷到 0.6+，阈值形同虚设 → 满屏误记牌。
            var y = 0
            while y + 24 <= gh {
                var x = 0
                while x + 24 <= gw {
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
                    let n = Float(576)
                    let mean = sum / n
                    let variance = sumSq / n - mean * mean
                    // 方差过小的纯色窗口（牌背/桌面）直接跳过，避免除零放大噪声
                    if variance > 1e-6 {
                        let score = cross / n / sqrt(variance)
                        if score > lastBestScore { lastBestScore = score }
                        if score >= threshold {
                            raw.append(Hit(rank: rank, score: score,
                                           centerX: (CGFloat(x) + 12) / CGFloat(gw),
                                           centerY: (CGFloat(y) + 12) / CGFloat(gh)))
                        }
                    }
                    x += 2
                }
                y += 2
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
