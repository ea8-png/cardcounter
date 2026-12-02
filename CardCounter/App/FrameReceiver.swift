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

    private func onFrame() {
        queue.async { [weak self] in
            guard let self = self,
                  let path = Config.latestFrameURL?.path,
                  let image = UIImage(contentsOfFile: path) else { return }
            DispatchQueue.main.async { self.framesReceived += 1 }

            if self.isFirstFrame {
                // 开局：识别自己的手牌
                let hand = self.recognizer.recognizeHand(in: image)
                DispatchQueue.main.async { self.lastHandCount = hand.count }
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
