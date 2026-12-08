import AVFAudio
import SwiftUI

@main
struct WristMicWatchApp: App {
    @StateObject private var model = Self.makeModel()

    var body: some Scene {
        WindowGroup {
            WatchHome(model: model)
                .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)) { note in
                    guard let type = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt else { return }
                    model.handleInterruption(type, options: note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0)
                }
                .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.mediaServicesWereResetNotification)) { _ in
                    model.audioServiceReset()
                }
        }
    }

    private static func makeModel() -> WatchModel {
        #if DEBUG && targetEnvironment(simulator)
        if let screen = ProcessInfo.processInfo.environment["WRISTMIC_PREVIEW_SCREEN"] {
            switch screen {
            case "unpaired": return .previewPairing(.preview(.idle))
            case "interactive": return .preview(.idle, interactive: true)
            case "auto-single": return .previewAutoSelection("single")
            case "auto-multiple": return .previewAutoSelection("multiple")
            case "auto-ambiguous": return .previewAutoSelection("ambiguous")
            case "auto-switched": return .previewAutoSelection("switched")
            case "pairing-search": return .previewPairing(.preview(.scanning))
            case "pairing-result": return .previewPairing(.preview(.choosing))
            case "pairing-results": return .previewPairing(.preview(.choosing, multiple: true))
            case "pairing-address": return .previewPairing(.preview(.enteringAddress))
            case "pairing-contact": return .previewPairing(.preview(.contacting))
            case "pairing-review": return .previewPairing(.preview(.review))
            case "pairing-confirming": return .previewPairing(.preview(.confirming))
            case "pairing-discovery-wait": return .previewPairing(.preview(.confirming, mode: .discovery))
            case "idle": return .preview(.idle)
            case "connecting": return .preview(.connecting)
            case "streaming": return .preview(.streaming)
            case "reconnecting": return .preview(.reconnecting, interactive: true)
            case "inputUnavailable": return .preview(.inputUnavailable)
            default: break
            }
        }
        #endif
        return WatchModel()
    }
}

private struct WatchHome: View {
    @ObservedObject var model: WatchModel
    @State private var showPairingSettings: Bool = {
        #if DEBUG && targetEnvironment(simulator)
        ProcessInfo.processInfo.environment["WRISTMIC_PREVIEW_SHOW_SETTINGS"] == "1"
        #else
        false
        #endif
    }()

    var body: some View {
        Group {
            if model.hasPaired {
                sessionPanel
            } else {
                setupPanel
            }
        }
        .sheet(isPresented: $showPairingSettings) {
            PairingSettingsView(model: model)
        }
        .onChange(of: model.selectionRequestID) { _, _ in
            showPairingSettings = true
        }
    }

    private var sessionPanel: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(spacing: 4) {
                    waveformButton
                    if let sessionWarning {
                        Text(sessionWarning)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                .multilineTextAlignment(.center)
                .padding(.horizontal, 8)
                .frame(maxWidth: .infinity, minHeight: geometry.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            HStack(spacing: 8) {
                Text(sessionCaption)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, model.active ? 8 : 40)
                    .frame(minHeight: 44)
                    .accessibilityHidden(true)
                if model.phase == .reconnecting {
                    Button(action: model.retryConnection) {
                        Text("立即重连")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.mint)
                            .frame(minWidth: 68, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
                .frame(maxWidth: .infinity)
                .overlay(alignment: .trailing) {
                    if !model.active {
                        Button(action: { showPairingSettings = true }) {
                            Image(systemName: "gearshape")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("配对设置")
                    }
                }
                .background(.background)
        }
    }

    private var waveformButton: some View {
        Button {
            if model.active {
                model.stop()
            } else {
                model.start()
            }
        } label: {
            AudioWaveform(streaming: model.phase == .streaming || model.phase == .inputUnavailable)
                .frame(maxWidth: .infinity, minHeight: 100)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(model.active ? "停止收音" : "开始收音")
        .accessibilityValue(accessibleSessionStatus)
    }

    private var setupPanel: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                let unpaired = model.phase == .unpaired
                Label(unpaired ? "连接 Mac" : "需要处理",
                      systemImage: unpaired ? "laptopcomputer" : "exclamationmark.circle")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                if let detail = model.detail {
                    Text(detail)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                if unpaired { DiscoveryView(pairing: model.pairing) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
        }
    }

    private var sessionCaption: String {
        switch model.phase {
        case .idle: "轻点开始收音"
        case .streaming, .inputUnavailable: "轻点停止收音"
        case .failure: "轻点重试"
        default: accessibleSessionStatus
        }
    }

    private var accessibleSessionStatus: String {
        switch model.phase {
        case .unpaired: "未配对"
        case .idle: "待收音"
        case .requesting: model.detail ?? "正在准备麦克风"
        case .connecting: "正在连接 Mac"
        case .waitingForAudio: "正在启动收音"
        case .streaming, .inputUnavailable: "正在收音"
        case .reconnecting: "正在重连"
        case .interrupted: "收音已暂停"
        case .failure: "需要处理"
        }
    }

    private var sessionWarning: String? {
        switch model.phase {
        case .inputUnavailable: "请在 Mac 端检查虚拟麦克风。"
        case .reconnecting, .interrupted, .failure: model.detail
        default: nil
        }
    }
}

private struct PairingSettingsView: View {
    @ObservedObject var model: WatchModel
    @Environment(\.dismiss) private var dismiss
    @State private var deviceToRemove: WatchPairedMac?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(model.pairedMacs) { device in
                        deviceRow(device)
                    }

                    NavigationLink {
                        PairingDiscoveryPage(model: model)
                    } label: {
                        HStack(spacing: 8) {
                            Spacer(minLength: 0)
                            Label("添加 Mac", systemImage: "plus")
                            Spacer(minLength: 0)
                        }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 16)
                            .foregroundStyle(.white)
                            .background(.mint, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .frame(maxWidth: .infinity)
                }
                .padding(.horizontal, 4)
                .padding(.vertical, 8)
            }
            .navigationTitle("配对设备")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .onAppear { model.startPairedMacDiscovery() }
        .onDisappear { model.stopPairedMacDiscovery() }
        .alert("解除配对？", isPresented: Binding(
            get: { deviceToRemove != nil },
            set: { if !$0 { deviceToRemove = nil } }
        )) {
            Button("取消", role: .cancel) { deviceToRemove = nil }
            Button("解除配对", role: .destructive) {
                if let deviceToRemove { model.removePairedMac(deviceToRemove.id) }
                deviceToRemove = nil
            }
        }
    }

    private func deviceRow(_ device: WatchPairedMac) -> some View {
        let isCurrent = model.activeMacID == device.id
        return HStack(spacing: 8) {
            Button {
                model.selectMac(device.id)
                dismiss()
            } label: {
                HStack(spacing: 6) {
                    Text(device.name)
                        .font(.body.weight(.medium))
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                    Spacer(minLength: 2)
                    if model.nearbyMacIDs.contains(device.id) {
                        Image(systemName: "wifi")
                            .foregroundStyle(.mint)
                            .accessibilityLabel("附近可连接")
                    }
                    if isCurrent {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.mint)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isCurrent)

            Button {
                deviceToRemove = device
            } label: {
                Image(systemName: "xmark.circle")
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .frame(width: 30, height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("解除与\(device.name)的配对")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
    }
}

private struct PairingDiscoveryPage: View {
    @ObservedObject var model: WatchModel
    @Environment(\.dismiss) private var dismiss
    @State private var pairedMacs = [WatchPairedMac]()

    var body: some View {
        ScrollView {
            DiscoveryView(pairing: model.pairing)
                .padding(.horizontal, 4)
                .padding(.vertical, 8)
        }
        .navigationTitle("添加 Mac")
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button("返回") { dismiss() }
            }
        }
        .onChange(of: model.pairedMacs) { _, newValue in
            guard pairedMacs != newValue else { return }
            pairedMacs = newValue
            dismiss()
        }
        .onAppear { pairedMacs = model.pairedMacs }
    }
}

private struct AudioWaveform: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isLuminanceReduced) private var isLuminanceReduced
    @Environment(\.scenePhase) private var scenePhase
    let streaming: Bool

    private let restingHeights: [CGFloat] = [16, 30, 44, 30, 16]
    private let activeHeights: [CGFloat] = [24, 44, 65, 49, 29]
    private let movement: [CGFloat] = [8, 13, 16, 13, 9]

    var body: some View {
        let animating = streaming && !reduceMotion && !isLuminanceReduced && scenePhase == .active
        TimelineView(.animation(minimumInterval: 1.0 / 24, paused: !animating)) { timeline in
            let time = timeline.date.timeIntervalSinceReferenceDate
            HStack(spacing: 11) {
                ForEach(activeHeights.indices, id: \.self) { index in
                    Capsule()
                        .frame(width: 9.6, height: height(at: index, time: time,
                                                        animating: animating && timeline.cadence == .live))
                }
            }
            .foregroundStyle(.primary.opacity(streaming ? 0.97 : 0.56))
            .frame(width: 92, height: 84)
        }
    }

    private func height(at index: Int, time: TimeInterval, animating: Bool) -> CGFloat {
        guard streaming else { return restingHeights[index] }
        guard animating else { return activeHeights[index] }
        let offset = Double(index)
        let pulse = 0.72 * sin(time * 5.8 + offset * 1.05) + 0.28 * sin(time * 9.3 - offset * 1.5)
        return activeHeights[index] + movement[index] * CGFloat(pulse)
    }
}

private struct DiscoveryView: View {
    @ObservedObject var pairing: WatchPairing

    var body: some View {
        VStack(spacing: 10) {
            if let message = pairing.message {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            phaseContent
                .font(.body)
        }
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private var phaseContent: some View {
        switch pairing.phase {
        case .idle:
            Button(action: pairing.scan) {
                Label("查找附近的 Mac", systemImage: "wifi")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(.mint)
            Button("手动配对", action: pairing.showManual)
            Text("请先打开 Mac 端。连接时不会传输音频。")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        case .preparing, .scanning:
            ProgressView("正在查找 Mac")
            Button("手动配对", action: pairing.showManual)
            cancel
        case .choosing:
            if pairing.nearby.count == 1, let mac = pairing.nearby.first {
                Text(mac.name).font(.headline)
                Button("连接这台 Mac") { pairing.choose(mac) }
                    .buttonStyle(.borderedProminent)
            } else {
                ForEach(pairing.nearby) { mac in
                    Button(mac.name) { pairing.choose(mac) }
                }
            }
            if pairing.message != nil {
                Button("重新搜索", action: pairing.scan)
            }
            Button("手动配对", action: pairing.showManual)
            cancel
        case .enteringAddress:
            TextField("Mac 的 IPv4 地址", text: $pairing.address)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("连接此地址", action: pairing.connectManually)
                .buttonStyle(.borderedProminent)
            cancel
        case .contacting:
            ProgressView("正在连接 Mac")
            cancel
        case .review, .confirming:
            if let request = pairing.request {
                Text(request.name)
                    .font(.footnote)
                    .lineLimit(2)
                if let pin = request.pin {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("配对码")
                            .foregroundStyle(.secondary)
                        Text(pin)
                            .fontWeight(.semibold)
                            .monospacedDigit()
                    }
                    .font(.title2)
                    .lineLimit(1)
                    .minimumScaleFactor(0.65)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("配对码 " + pin.map(String.init).joined(separator: " "))
                }
                if pairing.phase == .review {
                    Button("确认连接", action: pairing.approve)
                        .buttonStyle(.borderedProminent)
                } else if pairing.macApproved {
                    ProgressView("正在完成连接")
                } else {
                    ProgressView(request.pin == nil ? "等待 Mac 允许连接" : "等待 Mac 验证")
                }

                if pairing.macApproved && pairing.phase == .review {
                    Text("Mac 已确认").font(.footnote)
                } else if request.pin != nil && !pairing.macApproved {
                    Text("请在 Mac 上输入验证码。").font(.footnote)
                }
            }
            cancel
        }
    }

    private var cancel: some View {
        Button("取消") { pairing.cancel() }
    }
}

#if DEBUG
#Preview("连接 Mac") {
    WatchHome(model: WatchModel(loadPairing: false))
        .allowsHitTesting(false)
}

#Preview("待收音") {
    WatchHome(model: .preview(.idle))
        .allowsHitTesting(false)
}

#Preview("正在收音") {
    WatchHome(model: .preview(.streaming))
        .allowsHitTesting(false)
}

#Preview("正在重连") {
    WatchHome(model: .preview(.reconnecting))
        .allowsHitTesting(false)
}

#Preview("找到附近的 Mac") {
    WatchHome(model: .previewPairing(.preview(.choosing)))
        .allowsHitTesting(false)
}
#Preview("输入 Mac 地址") {
    WatchHome(model: .previewPairing(.preview(.enteringAddress)))
        .allowsHitTesting(false)
}
#Preview("手动配对确认") {
    WatchHome(model: .previewPairing(.preview(.review)))
        .allowsHitTesting(false)
}
#endif
