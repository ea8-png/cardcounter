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
    /// 已经成功入队的帧数（用于诊断显示层是否真的在渲染）
    private var enqueuedFrames = 0
    private var didReportLayerError = false
    /// 媒体时间轴起点：帧 PTS 用它做相对时间，和 timeRangeForPlayback 的 .zero 对齐
    private var mediaClockStart: CFTimeInterval = CACurrentMediaTime()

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
        didReportLayerError = false
        enqueuedFrames = 0
        mediaClockStart = CACurrentMediaTime()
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

        timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.render()
        }
        RunLoop.main.add(timer!, forMode: .common)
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

        // 关键修复：PiP 的 displayLayer 只可靠支持压缩帧（JPEG/H.264）。
        // 之前用未压缩 CVPixelBuffer + host clock 的绝对 PTS，layer 实际不渲染，
        // 导致 isPictureInPicturePossible 永远 false、悬浮窗不出现。
        guard let jpeg = image.jpegData(compressionQuality: 0.8),
              let sample = sampleBufferFromJPEG(jpeg, size: size) else {
            if !didReportLayerError { onStatus?("帧编码失败"); didReportLayerError = true }
            return
        }
        if displayLayer.status == .failed {
            if !didReportLayerError {
                onStatus?("显示层错误：\(String(describing: displayLayer.error))")
                didReportLayerError = true
            }
            displayLayer.flush()
        } else if enqueuedFrames == 0 {
            onStatus?("首帧已渲染，等待系统允许…")
        }
        displayLayer.enqueue(sample)
        enqueuedFrames += 1
    }

    /// 把 UIImage 编码成 JPEG 压缩帧，用 CMSampleBufferCreateReady 包装（参考官方 PiP 实现）
    private func sampleBufferFromJPEG(_ jpegData: Data, size: CGSize) -> CMSampleBuffer? {
        var format: CMFormatDescription?
        let st = CMVideoFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            codecType: kCMVideoCodecType_JPEG,
            width: Int32(size.width), height: Int32(size.height),
            extensions: nil, formatDescriptionOut: &format)
        guard st == noErr, let fmt = format else { return nil }

        let data = NSMutableData(data: jpegData)
        var source = CMBlockBufferCustomBlockSource()
        source.refCon = Unmanaged.passRetained(data).toOpaque()
        source.FreeBlock = { refCon, _, _ in
            guard let rc = refCon else { return }
            Unmanaged<NSMutableData>.fromOpaque(rc).release()
        }
        var block: CMBlockBuffer?
        let bs = withUnsafeMutablePointer(to: &source) { src in
            CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault,
                memoryBlock: data.mutableBytes,
                blockLength: data.length,
                blockAllocator: kCFAllocatorNull,
                customBlockSource: src,
                offsetToData: 0, dataLength: data.length, flags: 0,
                blockBufferOut: &block)
        }
        guard bs == kCMBlockBufferNoErr, let bb = block else { return nil }

        // PTS 用相对时间，配合 timeRangeForPlayback 从 .zero 起算，系统才认为"有内容可播"
        let elapsed = CACurrentMediaTime() - mediaClockStart
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 2),
            presentationTimeStamp: CMTime(seconds: elapsed, preferredTimescale: 600),
            decodeTimeStamp: .invalid)
        var sampleSize = jpegData.count
        var sample: CMSampleBuffer?
        let ss = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: bb,
            formatDescription: fmt,
            sampleCount: 1,
            sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 1, sampleSizeArray: &sampleSize,
            sampleBufferOut: &sample)
        guard ss == noErr else { return nil }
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
        // 直播式持续渲染：PTS 从 0 一直递增，时间范围必须覆盖它，
        // 否则超过 1 秒后系统判定"无内容"，possible 变 false。
        CMTimeRange(start: .zero, duration: CMTime(value: 3600, timescale: 1))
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
