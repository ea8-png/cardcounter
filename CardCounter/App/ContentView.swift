import SwiftUI
import ReplayKit
import UIKit

struct ContentView: View {
    @StateObject private var state = GameState()
    @StateObject private var receiver: FrameReceiver
    @StateObject private var broadcastTrigger = BroadcastTrigger()
    @State private var overlay = OverlayPiPController()
    @State private var overlayOn = false
    @State private var showManual = false
    @State private var overlayStatus = "未启动"

    init() {
        let s = GameState()
        _state = StateObject(wrappedValue: s)
        _receiver = StateObject(wrappedValue: FrameReceiver(state: s))
    }

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(spacing: 16) {
                    // 录屏控件：隐藏在屏幕外，点「启动」按钮时由代码自动触发
                    BroadcastPicker(trigger: broadcastTrigger)
                        .frame(width: 44, height: 44)
                        .offset(x: -200, y: 0)
                    Text("点「启动悬浮记牌器」会自动开启录屏；若系统弹出确认框，点「开始广播」即可")
                        .font(.caption).foregroundColor(.secondary)
                    Text("录屏诊断：扩展\(receiver.extensionStarted ? "已启动 ✅" : "未启动 ❌") · 已收 \(receiver.framesReceived) 帧 · 帧 \(receiver.frameDims.isEmpty ? "?" : receiver.frameDims) · 模板 \(receiver.tplCount) 个 · 手牌 \(receiver.lastHandCount) 张(本帧分 \(String(format: "%.2f", receiver.handBestScore)) · 历史最高 \(String(format: "%.2f", receiver.bestScoreEver))/0.80)")
                        .font(.caption2)
                        .foregroundColor(receiver.framesReceived > 0 ? (receiver.lastHandCount > 0 ? .green : .orange) : .orange)

                    // 最佳帧快照：历史最高分那一帧的画面（切回 App 不会被覆盖），红框 = 手牌识别区域
                    if let img = receiver.previewImage {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("最佳帧快照（帧 \(receiver.bestFrameDims)，历史最高分 \(String(format: "%.2f", receiver.bestScoreEver))）")
                                .font(.caption2).foregroundColor(.secondary)
                            Image(uiImage: img)
                                .resizable()
                                .aspectRatio(contentMode: .fit)
                                .overlay(
                                    GeometryReader { geo in
                                        Path { p in
                                            p.addRect(CGRect(x: geo.size.width * 0.09,
                                                             y: geo.size.height * 0.627,
                                                             width: geo.size.width * 0.90,
                                                             height: geo.size.height * 0.306))
                                        }
                                        .stroke(Color.red, lineWidth: 2)
                                    }
                                )
                                .cornerRadius(6)
                            Text("红框内应有你的手牌角标数字；若快照不是牌局画面或红框位置不对，把这张截图发给开发者")
                                .font(.caption2).foregroundColor(.secondary)
                        }
                        .padding()
                        .background(RoundedRectangle(cornerRadius: 12).fill(Color(.secondarySystemBackground)))
                    }

                    // 固定 2 副牌（108 张），不再提供 1 副牌选项

                    // 剩余牌
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("剩余牌").font(.headline)
                            Spacer()
                            Text("已见 \(state.seenCount)/\(state.totalCards)").font(.caption).foregroundColor(.secondary)
                        }
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 7), spacing: 6) {
                            ForEach([Deck.joker] + Deck.ranks, id: \.self) { r in
                                VStack(spacing: 2) {
                                    Text(label(r)).font(.caption2).foregroundColor(.secondary)
                                    Text("\(state.remaining[r] ?? 0)")
                                        .font(.system(size: 17, weight: .semibold))
                                        .foregroundColor((state.remaining[r] ?? 0) == 0 ? .red : .primary)
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 6)
                                .background(RoundedRectangle(cornerRadius: 6).fill(Color(.systemBackground)))
                            }
                        }
                    }
                    .padding()
                    .background(RoundedRectangle(cornerRadius: 12).fill(Color(.secondarySystemBackground)))

                    // 各玩家出牌
                    ForEach(Seat.allCases, id: \.self) { seat in
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text(seat.label).font(.headline)
                                Spacer()
                                Text("\(state.plays[seat]?.count ?? 0) 张")
                                    .font(.caption).foregroundColor(.secondary)
                                Button("撤销") { state.undoLast(seat: seat) }
                                    .font(.caption)
                            }
                            let cards = state.plays[seat] ?? []
                            if cards.isEmpty {
                                Text("暂无出牌").font(.caption).foregroundColor(.secondary)
                            } else {
                                LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 9), spacing: 5) {
                                    ForEach(Array(cards.enumerated()), id: \.offset) { _, e in
                                        Text(e.rank)
                                            .font(.caption)
                                            .frame(maxWidth: .infinity)
                                            .padding(.vertical, 4)
                                            .background(RoundedRectangle(cornerRadius: 4)
                                                .fill(Color(.systemBackground)))
                                    }
                                }
                            }
                        }
                        .padding()
                        .background(RoundedRectangle(cornerRadius: 12).fill(Color(.secondarySystemBackground)))
                    }

                    // 悬浮层开关（幂等：重复点击不会重建 PiP 控制器）
                    Button(overlayOn ? "关闭悬浮记牌器（同时停止录屏）" : "启动悬浮记牌器 + 录屏") {
                        if overlayOn {
                            overlay.stop()
                            overlay.onStatus = nil
                            overlayStatus = "未启动"
                            overlayOn = false
                            // 写停止标记：广播扩展读到后自行 finishBroadcast 结束录屏
                            if let url = Config.stopRequestURL {
                                try? "stop".write(to: url, atomically: true, encoding: .utf8)
                            }
                        } else {
                            // 关键：启动前清掉上次关闭时残留的停止标记，
                            // 否则新一次广播一启动就读到它、立刻自己停掉（弹"直播已停止"）
                            if let url = Config.stopRequestURL {
                                try? FileManager.default.removeItem(at: url)
                            }
                            overlay.onStatus = { s in
                                DispatchQueue.main.async { overlayStatus = s }
                            }
                            // 悬浮窗里点快进 = 新开一局（清空错牌重来）
                            overlay.onNewRound = {
                                state.newGame()
                                receiver.reset()
                            }
                            overlay.start(state: state)
                            overlay.show()
                            overlayOn = true
                            // 一键拉起系统录屏（代码自动触发隐藏的 BroadcastPicker）
                            broadcastTrigger.start()
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    Text("状态：\(overlayStatus)")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    // 装在手机上的是哪个包，一眼能看到（悬浮窗诊断行偶尔被游戏挡住）
                    Text("版本 \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?")（\(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?")）")
                        .font(.caption2)
                        .foregroundColor(.secondary)

                    HStack {
                        Button("手动记牌") { showManual = true }
                        Button("新开一局") {
                            state.newGame()
                            receiver.reset()
                        }
                    }
                    .buttonStyle(.bordered)

                    // PiP 显示层的宿主视图：displayLayer 必须在视图层级中才会渲染
                    PiPHost(host: overlay.hostView)
                        .frame(width: 2, height: 2)
                }
                .padding()
            }
            .navigationTitle("录屏记牌器")
            .sheet(isPresented: $showManual) { ManualEntryView(state: state) }
        }
    }

    private func label(_ r: String) -> String {
        // v50：BJ/SJ 已合并成"王"一列
        r == "BJ" || r == "SJ" ? Deck.joker : r
    }
}

/// 把 OverlayPiPController 的宿主视图挂进 SwiftUI 层级
struct PiPHost: UIViewRepresentable {
    let host: UIView
    func makeUIView(context: Context) -> UIView { host }
    func updateUIView(_ uiView: UIView, context: Context) {}
}

/// 自动拉起录屏：持有 RPSystemBroadcastPickerView 引用，
/// 点「启动」时代码触发其内部按钮，无需用户再去控制中心点录屏
final class BroadcastTrigger: ObservableObject {
    weak var picker: RPSystemBroadcastPickerView?
    private var fired = false

    func start() {
        // 首次点击时控件可能尚未完成布局，稍等一拍再触发
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self, let picker = self.picker else { return }
            Self.fire(picker)
        }
    }

    /// 递归找到 picker 内部的 UIControl 并发送 touchUpInside
    private static func fire(_ view: UIView) {
        if let ctrl = view as? UIControl {
            ctrl.sendActions(for: .touchUpInside)
            return
        }
        for sub in view.subviews { fire(sub) }
    }
}

/// RPSystemBroadcastPickerView 的 SwiftUI 包装
struct BroadcastPicker: UIViewRepresentable {
    @ObservedObject var trigger: BroadcastTrigger

    func makeUIView(context: Context) -> RPSystemBroadcastPickerView {
        let v = RPSystemBroadcastPickerView()
        v.preferredExtension = "com.example.cardcounter.broadcast"
        v.showsMicrophoneButton = false
        trigger.picker = v
        return v
    }
    func updateUIView(_ uiView: RPSystemBroadcastPickerView, context: Context) {}
}

struct ManualEntryView: View {
    @ObservedObject var state: GameState
    @Environment(\.dismiss) private var dismiss
    @State private var seat: Seat = .selfPlayer

    var body: some View {
        NavigationView {
            VStack(spacing: 16) {
                Picker("玩家", selection: $seat) {
                    ForEach(Seat.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)

                LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 5), spacing: 8) {
                    ForEach([Deck.joker] + Deck.ranks, id: \.self) { r in
                        Button(r) {
                            state.manualRemove(r, seat: seat)
                            dismiss()
                        }
                        .buttonStyle(.bordered)
                    }
                }
                Spacer()
            }
            .padding()
            .navigationTitle("手动记一张")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
        }
    }
}
