import Foundation
import UIKit
import Combine

/// 监听扩展的 Darwin 通知，读取 App Group 里的最新帧，跑识别，喂给 GameState。
final class FrameReceiver: ObservableObject {
    let state: GameState
    /// 诊断：累计收到的帧数（0 = 录屏没启动或扩展没跑）
    @Published var framesReceived = 0
    /// 诊断：最近一帧识别到的手牌张数（0 且帧数在涨 = 模板与游戏不匹配）
    @Published var lastHandCount = 0
    /// 诊断：录屏扩展是否启动过（false = 没用扩展录 / 扩展没被选中）
    @Published var extensionStarted = false
    /// 诊断：最近一帧的像素尺寸（如 "1000x562"）
    @Published var frameDims = ""
    /// 诊断：手牌模板匹配最高分（阈值 0.80，接近说明差一点，很低说明画面根本不对）
    @Published var handBestScore: Float = 0
    /// 诊断：已加载模板个数（0 = JSON 没加载成功，会精确 0 命中）
    @Published var tplCount = 0
    /// 诊断：历史最高分（切回 App 后不会被新帧覆盖）
    @Published var bestScoreEver: Float = 0
    /// 诊断：历史最高分那一帧的画面快照（App 页面里直接显示，可截图给开发者分析）
    @Published var previewImage: UIImage?
    @Published var bestFrameDims = ""
    /// v28 诊断：当前是否处于对局中（识别到手牌）。false 时不会记任何出牌
    @Published var inRound = false
    /// v28 诊断：最近一帧识别到的手牌张数
    @Published var handCountNow = 0
    private let recognizer = CardRecognizer()
    private var observerToken: Any?
    private var isFirstFrame = true
    /// 广播扩展的竖屏 buffer 里横屏内容被旋转 90°：探测出的正确方向（nil = 未定，true = 顺时针转正）
    private var fixedOrientation: Bool?
    private let queue = DispatchQueue(label: "counter.recognize", qos: .userInitiated)

    init(state: GameState) {
        self.state = state
        setupObserver()
    }

    deinit {
        CFNotificationCenterRemoveObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            Unmanaged.passUnretained(self).toOpaque(), nil, nil)
    }

    private func setupObserver() {
        // C 回调不能捕获 self，用 opaque 指针传 self
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        observerToken = CFNotificationCenterAddObserver(
            center, ctx,
            { _, observer, _, _, _ in
                guard let observer = observer else { return }
                let receiver = Unmanaged<FrameReceiver>.fromOpaque(observer).takeUnretainedValue()
                receiver.onFrame()
            },
            Config.frameNotification as CFString, ctx,
            .deliverImmediately)
        // 扩展启动/结束心跳
        CFNotificationCenterAddObserver(
            center, ctx,
            { _, observer, _, _, _ in
                guard let observer = observer else { return }
                let receiver = Unmanaged<FrameReceiver>.fromOpaque(observer).takeUnretainedValue()
                DispatchQueue.main.async { receiver.extensionStarted = true }
            },
            Config.startedNotification as CFString, ctx,
            .deliverImmediately)
        CFNotificationCenterAddObserver(
            center, ctx,
            { _, observer, _, _, _ in
                guard let observer = observer else { return }
                let receiver = Unmanaged<FrameReceiver>.fromOpaque(observer).takeUnretainedValue()
                DispatchQueue.main.async { receiver.extensionStarted = false }
            },
            Config.finishedNotification as CFString, ctx,
            .deliverImmediately)
    }

    /// 方向自适应：竖帧 = 横屏内容被旋转 90° 装进了竖屏 buffer。
    /// 顺/逆时针各转一次真像素，各跑一次手牌匹配，分高的方向锁定复用。
    /// 注意 UIImage 的 orientation 标签不会真正旋转 cgImage，必须真转像素。
    private func autoOrient(_ image: UIImage) -> UIImage {
        guard let cg = image.cgImage else { return image }
        if cg.width >= cg.height {
            fixedOrientation = nil      // 横屏帧，无需处理
            return image
        }
        let cw = rotatedCG(cg, clockwise: true)
        let ccw = rotatedCG(cg, clockwise: false)
        if fixedOrientation == nil {
            _ = recognizer.recognizeHand(in: UIImage(cgImage: cw))
            let sCW = recognizer.lastBestScore
            _ = recognizer.recognizeHand(in: UIImage(cgImage: ccw))
            let sCCW = recognizer.lastBestScore
            if max(sCW, sCCW) > 0.5 {
                fixedOrientation = sCW >= sCCW
            }
        }
        return UIImage(cgImage: (fixedOrientation ?? true) ? cw : ccw)
    }

    /// 真正旋转像素（宽高互换）
    private func rotatedCG(_ cg: CGImage, clockwise: Bool) -> CGImage {
        let w = cg.height, h = cg.width
        guard let ctx = CGContext(data: nil, width: w, height: h,
                                  bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return cg }
        ctx.translateBy(x: CGFloat(w) / 2, y: CGFloat(h) / 2)
        ctx.rotate(by: clockwise ? -.pi / 2 : .pi / 2)
        ctx.draw(cg, in: CGRect(x: -CGFloat(cg.width) / 2, y: -CGFloat(cg.height) / 2,
                                width: CGFloat(cg.width), height: CGFloat(cg.height)))
        return ctx.makeImage() ?? cg
    }

    private func onFrame() {
        queue.async { [weak self] in
            guard let self = self,
                  let path = Config.latestFrameURL?.path,
                  let raw = UIImage(contentsOfFile: path) else { return }
            let image = self.autoOrient(raw)
            let dims = "\(image.cgImage?.width ?? 0)x\(image.cgImage?.height ?? 0)"
            DispatchQueue.main.async {
                self.framesReceived += 1
                self.frameDims = dims
                if self.framesReceived == 1 { self.tplCount = self.recognizer.templateCount }
            }

            // v28：每帧都识别手牌（不只首帧）。手牌消失 = 自己出牌，
            // 由 GameState.updateCurrentHand 用当前手牌重新算剩余，比识别"我方出牌区"可靠得多。
            let hand = self.recognizer.recognizeHand(in: image)
            let best = self.recognizer.lastBestScore

            // 诊断：历史最高分那一帧的画面（切回 App 后不会被 App 界面帧覆盖）
            if best > self.bestScoreEver {
                self.bestScoreEver = best
                let bestDims = dims
                let bestImg = image
                DispatchQueue.main.async {
                    self.bestFrameDims = bestDims
                    self.previewImage = bestImg
                }
            }

            let handCount = hand.count
            DispatchQueue.main.async {
                self.lastHandCount = handCount
                self.handCountNow = handCount
                self.handBestScore = best
                self.state.updateCurrentHand(hand)
                self.inRound = self.state.isInRound
            }

            // v28 对局门控在 GameState.ingest 内部（isInRound，带连续帧确认）。
            // 这里始终识别出牌并送进去：门控会丢弃准备/结算画面的误报；
            // 若在这里按单帧手牌数提前 return，反而会打断"连续帧确认"的计数。
            let plays = self.recognizer.recognizePlays(in: image)
            let t = Date().timeIntervalSince1970
            DispatchQueue.main.async {
                self.state.ingest(framePlays: plays, time: t)
            }
        }
    }

    func reset() {
        isFirstFrame = true
        bestScoreEver = 0
        previewImage = nil
        bestFrameDims = ""
        inRound = false
        handCountNow = 0
    }
}
