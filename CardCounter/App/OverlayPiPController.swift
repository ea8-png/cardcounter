import AVKit
import AVFoundation
import CoreImage
import UIKit

/// 用画中画（PiP）把记牌器悬浮到游戏之上。
/// 这是非越狱环境下唯一能跨 App 悬浮的方案；TrollStore 签名同样可用。
/// 局限：PiP 窗口位置和大小由系统控制，不能精确盖住游戏自带记牌器，只能拖到顶部附近。
final class OverlayPiPController: NSObject, AVPictureInPictureControllerDelegate {
    private var pip: AVPictureInPictureController?
    private let displayLayer = AVSampleBufferDisplayLayer()
    private var source: AVPictureInPictureController.ContentSource?
    private var timer: Timer?
    private weak var state: GameState?
    private var session: AVAudioSession?
    private var possibilityObservation: NSKeyValueObservation?
    /// 幂等标志：防止重复点击把同一个 displayLayer 绑到多个 PiP 控制器（会崩溃）
    private var didStart = false
    /// 状态回调：把 PiP 启动进度显示在界面上，便于诊断"悬浮窗没出现"
    var onStatus: ((String) -> Void)?

    deinit {
        stop()
    }

    func start(state: GameState) {
        self.state = state
        guard AVPictureInPictureController.isPictureInPictureSupported() else {
            onStatus?("此设备不支持画中画")
            return
        }

        // 已启动过：只尝试显示，绝不重建控制器
        guard !didStart else {
            onStatus?("重新启动中…")
            show()
            return
        }
        didStart = true
        onStatus?("初始化音频会话…")

        // PiP 需要在后台继续渲染，用 playback 类别保活
        session = AVAudioSession.sharedInstance()
        try? session?.setCategory(.playback, mode: .moviePlayback, options: [.mixWithOthers])
        try? session?.setActive(true)

        // 先塞一帧：displayLayer 有内容后 ContentSource 才合法
        render()

        let src = AVPictureInPictureController.ContentSource(
            sampleBufferDisplayLayer: displayLayer,
            playbackDelegate: self)
        source = src

        let controller = AVPictureInPictureController(contentSource: src)
        controller.delegate = self
        // 不用 inline 自动启动：改由 KVO 在 possible 为 true 时启动，
        // 否则在 possible == false 时强行 startPictureInPicture() 会被系统忽略（第一下没反应）
        controller.canStartPictureInPictureAutomaticallyFromInline = false
        pip = controller

        // 关键修复：等系统报告 PiP 可用后再启动，而不是创建完立刻 start
        possibilityObservation = controller.observe(\.isPictureInPicturePossible, options: [.initial]) { [weak self] ctrl, _ in
            guard let self = self else { return }
            if ctrl.isPictureInPictureActive {
                self.onStatus?("悬浮中 ✅")
                return
            }
            if ctrl.isPictureInPicturePossible {
                self.onStatus?("系统已允许，启动画中画…")
                self.startPipOnMain(ctrl)
            } else {
                self.onStatus?("等待系统允许（请切到后台/游戏）…")
            }
        }

        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.render()
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        possibilityObservation?.invalidate()
        possibilityObservation = nil
        if pip?.isPictureInPictureActive == true {
            pip?.stopPictureInPicture()
        }
        pip = nil
        source = nil
        didStart = false
        try? session?.setActive(false)
        session = nil
    }

    func show() {
        guard let pip = pip else { return }
        // possible 为 false 时不强行启动，等 KVO 回调
        guard pip.isPictureInPicturePossible, !pip.isPictureInPictureActive else { return }
        startPipOnMain(pip)
    }

    private func startPipOnMain(_ controller: AVPictureInPictureController) {
        if Thread.isMainThread {
            controller.startPictureInPicture()
        } else {
            DispatchQueue.main.async { controller.startPictureInPicture() }
        }
    }

    /// 把当前记牌状态画成一张 600x160 的图，推给 PiP 显示层
    private func render() {
        guard let state = state else { return }
        let size = CGSize(width: 600, height: 160)
        let image = UIGraphicsImageRenderer(size: size).image { ctx in
            UIColor.black.withAlphaComponent(0.72).setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
            let title = "记牌器  ·  已见 \(state.seenCount)/54"
            (title as NSString).draw(at: CGPoint(x: 12, y: 8),
                withAttributes: [.font: UIFont.systemFont(ofSize: 15, weight: .semibold),
                                 .foregroundColor: UIColor.white])
            let ranks = Deck.ranks + ["BJ", "SJ"]
            let cellW: CGFloat = 39
            for (i, r) in ranks.enumerated() {
                let x = CGFloat(i) * cellW + 8
                let label = r == "BJ" ? "大" : (r == "SJ" ? "小" : r)
                let n = state.remaining[r] ?? 0
                (label as NSString).draw(in: CGRect(x: x, y: 32, width: cellW - 4, height: 14),
                    withAttributes: [.font: UIFont.systemFont(ofSize: 11),
                                     .foregroundColor: UIColor.lightGray])
                (String(n) as NSString).draw(in: CGRect(x: x, y: 46, width: cellW - 4, height: 20),
                    withAttributes: [.font: UIFont.systemFont(ofSize: 17, weight: .bold),
                                     .foregroundColor: n == 0 ? UIColor.systemRed : UIColor.white])
            }
            var y: CGFloat = 76
            for seat in Seat.allCases {
                let list = state.plays[seat] ?? []
                let text = list.map { $0.rank }.joined(separator: " ")
                let line = "\(seat.label): \(text.isEmpty ? "-" : text)"
                (line as NSString).draw(in: CGRect(x: 12, y: y, width: 580, height: 16),
                    withAttributes: [.font: UIFont.systemFont(ofSize: 12),
                                     .foregroundColor: UIColor.white])
                y += 22
            }
        }

        guard let buffer = pixelBuffer(from: image),
              let sample = sampleBuffer(from: buffer) else { return }
        displayLayer.enqueue(sample)
    }

    private func pixelBuffer(from image: UIImage) -> CVPixelBuffer? {
        let w = Int(image.size.width), h = Int(image.size.height)
        var pb: CVPixelBuffer?
        let attrs: [CFString: Any] = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true
        ]
        let status = CVPixelBufferCreate(kCFAllocatorDefault, w, h,
                                         kCVPixelFormatType_32ARGB,
                                         attrs as CFDictionary, &pb)
        guard status == kCVReturnSuccess, let pb = pb else { return nil }
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        let ctx = CGContext(data: CVPixelBufferGetBaseAddress(pb),
                            width: w, height: h,
                            bitsPerComponent: 8,
                            bytesPerRow: CVPixelBufferGetBytesPerRow(pb),
                            space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue)
        ctx?.draw(image.cgImage!, in: CGRect(x: 0, y: 0, width: w, height: h))
        return pb
    }

    private func sampleBuffer(from pb: CVPixelBuffer) -> CMSampleBuffer? {
        var fmt: CMFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pb,
                                                     formatDescriptionOut: &fmt)
        guard let fmt = fmt else { return nil }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 2),
                                        presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
                                        decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        CMSampleBufferCreateForImageBuffer(allocator: nil, imageBuffer: pb, dataReady: true,
                                           makeDataReadyCallback: nil, refcon: nil,
                                           formatDescription: fmt, sampleTiming: &timing,
                                           sampleBufferOut: &sample)
        return sample
    }
}

extension OverlayPiPController {
    func pictureInPictureControllerDidStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        onStatus?("悬浮中 ✅")
    }
    func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        onStatus?("已停止（点按钮可重新启动）")
    }
    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
                                    failedToStartPictureInPictureWithError error: Error) {
        onStatus?("启动失败：\(error.localizedDescription)")
    }
}

extension OverlayPiPController: AVPictureInPictureSampleBufferPlaybackDelegate {
    func pictureInPictureController(_ controller: AVPictureInPictureController,
                                    setPlaying playing: Bool) {}
    func pictureInPictureControllerTimeRangeForPlayback(
        _ controller: AVPictureInPictureController) -> CMTimeRange {
        CMTimeRange(start: .zero, duration: CMTime(value: 1, timescale: 1))
    }
    func pictureInPictureControllerIsPlaybackPaused(
        _ controller: AVPictureInPictureController) -> Bool { false }
    func pictureInPictureController(_ controller: AVPictureInPictureController,
                                    didTransitionToRenderSize newRenderSize: CMVideoDimensions) {}
    func pictureInPictureController(_ controller: AVPictureInPictureController,
                                    skipByInterval skipInterval: CMTime,
                                    completion completionHandler: @escaping () -> Void) {
        completionHandler()
    }
}
