import Foundation
import UIKit
import Combine

/// 监听扩展的 Darwin 通知，读取 App Group 里的最新帧，跑识别，喂给 GameState。
final class FrameReceiver: ObservableObject {
    let state: GameState
    private let recognizer = CardRecognizer()
    private var observerToken: Any?
    private var isFirstFrame = true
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
        observerToken = CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(), ctx,
            { _, observer, _, _, _ in
                guard let observer = observer else { return }
                let receiver = Unmanaged<FrameReceiver>.fromOpaque(observer).takeUnretainedValue()
                receiver.onFrame()
            },
            Config.frameNotification as CFString, ctx,
            .deliverImmediately)
    }

    private func onFrame() {
        queue.async { [weak self] in
            guard let self = self,
                  let image = UIImage(contentsOfFile: Config.latestFrameURL.path) else { return }

            if self.isFirstFrame {
                // 开局：识别自己的手牌
                let hand = self.recognizer.recognizeHand(in: image)
                if !hand.isEmpty {
                    DispatchQueue.main.async {
                        self.state.setInitialHand(hand)
                    }
                    self.isFirstFrame = false
                }
            }

            let plays = self.recognizer.recognizePlays(in: image)
            let t = Date().timeIntervalSince1970
            DispatchQueue.main.async {
                self.state.ingest(framePlays: plays, time: t)
            }
        }
    }

    func reset() {
        isFirstFrame = true
    }
}
