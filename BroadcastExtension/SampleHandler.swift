import ReplayKit
import Foundation
import CoreImage
import ImageIO
import UniformTypeIdentifiers

/// Broadcast Upload Extension：只做采集 + 降采样 + 落盘，OCR 一律留给主 App。
/// 注意：扩展内存上限约 50MB，禁止在扩展里跑 Vision / 大缓存。
final class SampleHandler: RPBroadcastSampleHandler {
    private let ciContext = CIContext(options: [.cacheIntermediates: false])
    private var lastSent: TimeInterval = 0
    private let minInterval: TimeInterval = 0.5   // 每 0.5 秒送一帧，记牌足够
    private let scale: CGFloat = 0.75             // 1334x750 -> 1000x562

    override func broadcastStarted(withSetupInfo setupInfo: [String : NSObject]?) {
        lastSent = 0
    }

    override func broadcastPaused() {}

    override func broadcastResumed() {}

    override func broadcastFinished() {}

    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer,
                                      with sampleBufferType: RPSampleBufferType) {
        guard sampleBufferType == .video else { return }   // 忽略音频

        let now = CACurrentMediaTime()
        guard now - lastSent >= minInterval else { return }
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        lastSent = now

        autoreleasepool {
            let image = CIImage(cvPixelBuffer: pixelBuffer)
            let scaled = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            guard let cg = ciContext.createCGImage(scaled, from: scaled.extent) else { return }

            let url = Config.latestFrameURL
            guard let dest = CGImageDestinationCreateWithURL(
                url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else { return }
            let props: [CFString: Any] = [
                kCGImageDestinationLossyCompressionQuality: 0.75
            ]
            CGImageDestinationAddImage(dest, cg, props as CFDictionary)
            guard CGImageDestinationFinalize(dest) else { return }

            // 通知主 App 来读帧（Darwin 通知不携带数据，只发信号）
            CFNotificationCenterPostNotification(
                CFNotificationCenterGetDarwinNotifyCenter(),
                CFNotificationName(Config.frameNotification as CFString),
                nil, nil, true)
        }
    }
}
