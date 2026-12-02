import SwiftUI
import ReplayKit
import UIKit

struct ContentView: View {
    @StateObject private var state = GameState()
    @StateObject private var receiver: FrameReceiver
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
                    // 录屏开关
                    VStack(spacing: 8) {
                        BroadcastPicker()
                            .frame(height: 44)
                        Text("点上面按钮开始录屏，切到游戏即可自动记牌")
                            .font(.caption).foregroundColor(.secondary)
                        Text("录屏诊断：扩展\(receiver.extensionStarted ? "已启动 ✅" : "未启动 ❌") · 已收 \(receiver.framesReceived) 帧 · 首帧手牌 \(receiver.lastHandCount) 张")
                            .font(.caption2)
                            .foregroundColor(receiver.framesReceived > 0 ? .green : .orange)
                    }
                    .padding()
                    .background(RoundedRectangle(cornerRadius: 12).fill(Color(.secondarySystemBackground)))

                    // 剩余牌
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("剩余牌").font(.headline)
                            Spacer()
                            Text("已见 \(state.seenCount)/54").font(.caption).foregroundColor(.secondary)
                        }
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 7), spacing: 6) {
                            ForEach(Deck.ranks + ["BJ", "SJ"], id: \.self) { r in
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
                    Button(overlayOn ? "关闭悬浮记牌器" : "启动悬浮记牌器（画中画）") {
                        if overlayOn {
                            overlay.stop()
                            overlay.onStatus = nil
                            overlayStatus = "未启动"
                            overlayOn = false
                        } else {
                            overlay.onStatus = { s in
                                DispatchQueue.main.async { overlayStatus = s }
                            }
                            overlay.start(state: state)
                            overlay.show()
                            overlayOn = true
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    Text("状态：\(overlayStatus)")
                        .font(.caption)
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
        r == "BJ" ? "大" : (r == "SJ" ? "小" : r)
    }
}

/// 把 OverlayPiPController 的宿主视图挂进 SwiftUI 层级
struct PiPHost: UIViewRepresentable {
    let host: UIView
    func makeUIView(context: Context) -> UIView { host }
    func updateUIView(_ uiView: UIView, context: Context) {}
}

/// RPSystemBroadcastPickerView 的 SwiftUI 包装
struct BroadcastPicker: UIViewRepresentable {
    func makeUIView(context: Context) -> RPSystemBroadcastPickerView {
        let v = RPSystemBroadcastPickerView()
        v.preferredExtension = "com.example.cardcounter.broadcast"  // 改成你的扩展 Bundle ID
        v.showsMicrophoneButton = false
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
                    ForEach(Deck.ranks + ["BJ", "SJ"], id: \.self) { r in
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
