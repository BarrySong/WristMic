import AppKit
import SwiftUI

enum SetupStep: String, CaseIterable {
    case driver = "系统麦克风"
    case pair = "连接手表"
    case test = "试音"
}

@MainActor
final class MacNavigation: ObservableObject {
    var onModeChange: (() -> Void)?
    @Published var step: SetupStep? = .driver {
        didSet {
            if (oldValue == nil) != (step == nil) { onModeChange?() }
        }
    }
}

private let ink = Color(white: 0.10)
private let paper = Color(white: 0.96)
private let line = Color(white: 0.89)
private let visionBackground = LinearGradient(colors: [.white, Color(white: 0.92)],
                                              startPoint: .topLeading, endPoint: .bottomTrailing)

struct MacWindowView: View {
    @ObservedObject var model: MacModel
    @ObservedObject var navigation: MacNavigation
    static let titlebarHeight: CGFloat = 49
    let reloadDriver: () -> Void
    let openInstaller: () -> Void
    let uninstall: () -> Void
    let showAbout: () -> Void
    let onDailyHeightChange: (CGFloat) -> Void

    var body: some View {
        VStack(spacing: 0) {
            Group {
                if let current = navigation.step {
                    HStack(spacing: 16) {
                        brand
                        Spacer()
                        if model.paired {
                            Button("返回主界面") { navigation.step = nil }.buttonStyle(.plain)
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                        setupNavigation(current)
                    }
                    .padding(.leading, 78)
                    .padding(.trailing, 24)
                } else {
                    brand.frame(maxWidth: .infinity, alignment: .center)
                }
            }
            .frame(height: Self.titlebarHeight)
            Divider()
            if navigation.step != nil {
                SetupWizard(model: model, navigation: navigation,
                            reloadDriver: reloadDriver, openInstaller: openInstaller)
            } else {
                DailyView(model: model, showSetup: { navigation.step = .driver },
                          uninstall: uninstall, showAbout: showAbout, onHeightChange: onDailyHeightChange)
            }
        }
        .frame(minWidth: 680, minHeight: 350)
        .background(.white)
        .foregroundStyle(ink)
        .preferredColorScheme(.light)
        .ignoresSafeArea(edges: .top)
    }

    private var brand: some View {
        HStack(spacing: 8) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .saturation(0)
                .frame(width: 20, height: 20)
                .accessibilityHidden(true)
            Text("手腕麦克风").font(.callout.weight(.semibold))
        }
    }

    private func setupNavigation(_ current: SetupStep) -> some View {
        HStack(spacing: 13) {
            ForEach(SetupStep.allCases, id: \.self) { step in
                if step != .driver {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 8, weight: .medium))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
                Button { navigation.step = step } label: {
                    VStack(spacing: 0) {
                        Text(step.rawValue)
                            .font(.callout.weight(current == step ? .semibold : .regular))
                            .foregroundStyle(current == step ? ink : .secondary)
                            .frame(maxHeight: .infinity)
                        Rectangle().fill(current == step ? ink : .clear).frame(height: 2)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(step == .pair && !model.driverPresent && model.pairingRequest == nil
                          || step == .test && (!model.paired || !model.driverPresent))
                .accessibilityAddTraits(current == step ? [.isSelected] : [])
            }
        }
    }
}

private struct SetupWizard: View {
    @ObservedObject var model: MacModel
    @ObservedObject var navigation: MacNavigation
    let reloadDriver: () -> Void
    let openInstaller: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var heardSound = false
    @State private var choosingInput = false
    @State private var showTestHelp = false

    private var step: SetupStep { navigation.step ?? .driver }
    private var waitingForConsent: Bool { model.pairingRequest != nil && !model.awaitingWatch }

    var body: some View {
        GeometryReader { geometry in
            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 16) {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 19) {
                            Text(title)
                                .font(.system(size: 33, weight: .bold))
                                .accessibilityAddTraits(.isHeader)
                            Text(description)
                                .font(.title3)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            switch step {
                            case .driver: EmptyView()
                            case .pair: pairGuide
                            case .test: testGuide
                            }
                            if let error = model.error {
                                Label(error, systemImage: "exclamationmark.circle")
                                    .font(.callout)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 43)
                        .padding(.horizontal, 35)
                    }
                    .defaultScrollAnchor(.top)
                    .id(step)

                    VStack(alignment: .leading, spacing: 11) {
                        if step == .pair && waitingForConsent {
                            Text("配对密钥会保存到 macOS 钥匙串，看到系统授权弹窗时请点「始终允许」。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        HStack(spacing: 8) { actions }
                    }
                    .padding(.horizontal, 35)
                    .padding(.bottom, 30)
                }
                .frame(width: geometry.size.width * 0.47)

                Group {
                    switch step {
                    case .driver: driverStatus
                    case .pair: watch(pairImage, width: 188, highlight: pairHighlight)
                    case .test:
                        VStack(alignment: .leading, spacing: 15) {
                            HStack {
                                Text("输入电平").font(.callout.weight(.semibold))
                                Spacer()
                                Text(heardSound ? "已检测到手表的声音" : "等待手表音频")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            InputMeter(level: model.level)
                            Label("WristMicMac", systemImage: "mic")
                                .font(.callout)
                        }
                        .frame(maxWidth: 410)
                        .padding(30)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(visionBackground)
                .accessibilityHidden(step == .pair)
            }
        }
        .onChange(of: model.level, initial: true) { _, level in
            if step == .test && level > 0 { heardSound = true }
        }
        .onChange(of: step) { _, next in
            if next == .test && model.level > 0 { heardSound = true }
        }
        .onChange(of: model.pairedWatchName) {
            heardSound = false
            choosingInput = false
            showTestHelp = false
        }
    }

    private var title: String {
        switch step {
        case .driver: "准备系统麦克风"
        case .pair: "连接 Apple Watch"
        case .test: choosingInput ? "选择默认输入" : "对着手表说一句话"
        }
    }

    private var description: String {
        switch step {
        case .driver:
            if model.driverPresent { "安装包已把「WristMicMac」加入 Mac 的声音输入。" }
            else if model.driverInstalled { "音频驱动已安装。重新加载后，Mac 会自动检查系统输入。" }
            else { "打开「手腕麦克风」的安装包，将虚拟麦克风加入 Mac 的声音输入。" }
        case .pair:
            "先在手表上操作。Mac 收到请求后，会在这里显示「允许连接」。"
        case .test:
            if choosingInput { "可以设为 Mac 默认输入，也可以在需要的应用里单独选择。" }
            else { "在手表上点波纹开始收音。你说话时，音量条会跟着动。" }
        }
    }

    private var driverStatus: some View {
        VStack(spacing: 14) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable().saturation(0)
                .frame(width: 105, height: 105)
                .accessibilityHidden(true)
            Text("WristMicMac").font(.title3.weight(.semibold))
            Text(model.driverPresent ? "系统输入已就绪" : model.driverInstalled ? "等待系统加载驱动" : "尚未安装音频驱动")
                .font(.callout)
                .foregroundStyle(.secondary)
            VStack(spacing: 0) {
                driverRow("安装音频驱动", ready: model.driverInstalled || model.driverPresent)
                Divider()
                driverRow("加载到 Core Audio", ready: model.driverPresent)
                Divider()
                driverRow("检测系统输入", ready: model.driverPresent)
            }
            .frame(maxWidth: 250)
            .padding(.top, 12)
        }
        .padding(26)
    }

    private func driverRow(_ label: String, ready: Bool) -> some View {
        Label(label, systemImage: ready ? "checkmark.circle.fill" : "circle")
            .font(.callout)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 10)
            .accessibilityValue(ready ? "已完成" : "未完成")
    }

    private var pairImage: String {
        model.pairingRequest == nil && !model.paired ? "WatchFindMac" : "WatchConnectMac"
    }

    private var pairHighlight: (center: CGFloat, width: CGFloat, height: CGFloat)? {
        model.pairingRequest == nil && !model.paired ? (0.4587, 0.8558, 0.212) : nil
    }

    private func watch(_ asset: String, width: CGFloat, highlight: (center: CGFloat, width: CGFloat, height: CGFloat)? = nil) -> some View {
        Image(asset)
            .resizable()
            .aspectRatio(416.0 / 496.0, contentMode: .fit)
            .overlay {
                if let highlight {
                    GeometryReader { proxy in
                        TimelineView(.animation(minimumInterval: 0.05, paused: reduceMotion)) { timeline in
                            let opacity = reduceMotion ? 1 : 0.74 + 0.26 * sin(timeline.date.timeIntervalSinceReferenceDate * 4)
                            Capsule()
                                .stroke(Color(red: 0.55, green: 0.88, blue: 0.81), lineWidth: 1.5)
                                .opacity(opacity)
                                .frame(width: proxy.size.width * highlight.width,
                                       height: proxy.size.height * highlight.height)
                                .position(x: proxy.size.width / 2, y: proxy.size.height * highlight.center)
                        }
                    }
                }
            }
            .clipShape(.rect(cornerRadius: width * 0.2))
            .padding(width > 100 ? 5 : 3)
            .background(Color(white: 0.15), in: .rect(cornerRadius: width * 0.22))
            .shadow(color: .black.opacity(0.20), radius: 14, x: 0, y: 8)
            .frame(width: width)
            .accessibilityHidden(true)
    }

    private var pairGuide: some View {
        VStack(alignment: .leading, spacing: 10) {
            let progress = model.paired && model.pairingRequest == nil ? 3 : model.pairingRequest == nil ? 0 : 2
            pairRow(0, "在手表查找附近的 Mac", progress: progress)
            pairRow(1, "点「连接这台 Mac」", progress: progress)
            pairRow(2, "在 Mac 允许连接", progress: progress)
            if let request = model.pairingRequest {
                Divider()
                Label {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(request.name).font(.callout.weight(.semibold))
                        Text(model.awaitingWatch ? "正在确认连接…" : "请求连接这台 Mac")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                } icon: {
                    Image(systemName: "applewatch")
                }
                if request.mode == .manual && !model.awaitingWatch {
                    SecureField("手表上的 4 位数字", text: $model.pairingText)
                        .monospacedDigit()
                        .onChange(of: model.pairingText) { _, input in
                            let digits = String(decoding: input.utf8.filter { (48...57).contains($0) }.prefix(4), as: UTF8.self)
                            if digits != input { model.pairingText = digits }
                        }
                        .onSubmit(model.allowConnection)
                }
            } else if model.paired {
                Label(model.pairedWatchName ?? "Apple Watch", systemImage: "applewatch")
                Text("已连接这台 Mac").font(.callout).foregroundStyle(.secondary)
            } else {
                if !model.pairingAvailable {
                    Text("局域网发现服务暂未就绪，请检查 Mac 的局域网权限。")
                        .font(.callout).foregroundStyle(.secondary)
                    Button("重新开启发现", action: model.startDiscovery)
                }
                if model.pairingRecoveryNeeded {
                    Divider()
                    Text("这台 Mac 有旧的配对记录。恢复时，请在 macOS 的钥匙串弹窗中点「始终允许」。")
                        .font(.callout).foregroundStyle(.secondary)
                    action(model.recoveringPairing ? "正在恢复…" : "恢复已配对手表", model.recoverPairing)
                        .disabled(model.recoveringPairing)
                }
                manualPairing
            }
        }
    }

    private func pairRow(_ index: Int, _ label: String, progress: Int) -> some View {
        HStack(spacing: 9) {
            ZStack {
                Circle().fill(index <= progress ? ink : Color(white: 0.90))
                if index < progress {
                    Image(systemName: "checkmark").font(.system(size: 9, weight: .medium))
                } else {
                    Text("\(index + 1)").font(.caption.monospacedDigit())
                }
            }
            .foregroundStyle(index <= progress ? .white : ink)
            .frame(width: 21, height: 21)
            .accessibilityHidden(true)
            Text(label).font(.callout.weight(index == progress ? .semibold : .regular))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 7)
        .padding(.vertical, 5)
        .background(index == progress ? paper : .clear, in: .rect(cornerRadius: 6))
    }

    private var manualPairing: some View {
        DisclosureGroup("找不到这台 Mac？") {
            VStack(alignment: .leading, spacing: 7) {
                Text("在手表上点「手动配对」，输入 Mac 的 IPv4 地址。")
                if model.macAddresses.isEmpty {
                    Text("未获取到局域网 IPv4 地址。")
                } else {
                    Text(model.macAddresses.joined(separator: "  ·  "))
                        .monospacedDigit().textSelection(.enabled)
                }
            }
            .font(.callout).foregroundStyle(.secondary)
            .padding(.vertical, 7)
        }
        .font(.callout)
    }

    private var testWatchImage: String {
        if case .streaming = model.state { return "WatchCaptureLive" }
        return "WatchCaptureIdle"
    }

    private var testGuide: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !choosingInput {
                HStack(spacing: 14) {
                    watch(testWatchImage, width: 77)
                    Text(heardSound ? "音量条动了，可以继续" : "先在手表上开始收音")
                        .font(.callout.weight(.semibold))
                }
                if showTestHelp {
                    Text("先看手表是否正在收音，再检查两端的局域网连接和 Mac 的声音输入。")
                        .font(.callout).foregroundStyle(.secondary)
                    Button("打开声音输入设置", action: openSoundSettings)
                }
            }
        }
    }

    @ViewBuilder private var actions: some View {
        switch step {
        case .driver:
            if model.driverPresent {
                action("继续连接手表", prominent: true) { navigation.step = .pair }
            } else {
                action("重新检查") { model.refreshDriver() }
                if model.driverInstalled {
                    action("重新加载驱动", prominent: true, reloadDriver)
                } else {
                    action("打开安装器", prominent: true, openInstaller)
                }
            }
        case .pair:
            if model.pairingRequest != nil {
                action("取消", model.declineConnection)
                if waitingForConsent {
                    action(model.pairingRequest?.mode == .manual ? "验证并连接" : "允许连接",
                           prominent: true, model.allowConnection)
                        .disabled(model.recoveringPairing)
                }
            } else {
                action("上一步") { navigation.step = .driver }
                if model.paired {
                    action("继续试音", prominent: true) { navigation.step = .test }
                        .disabled(!model.driverPresent)
                } else {
                    action("等待手表操作", prominent: true) {}
                        .disabled(true)
                }
            }
        case .test:
            if choosingInput {
                if model.defaultInput {
                    action("完成设置", prominent: true) { navigation.step = nil }
                } else {
                    action("稍后设置") { navigation.step = nil }
                    action("设为默认输入", prominent: true, model.selectDefault)
                }
            } else {
                action(showTestHelp ? "重新试音" : "音量条没动") {
                    if showTestHelp { heardSound = model.level > 0 }
                    showTestHelp.toggle()
                }
                action("继续", prominent: true) { choosingInput = true }
                    .disabled(!heardSound)
            }
        }
    }
}

private struct DailyCaptureStatus {
    let title: String
    let menuTitle: String
    let description: String
    let signal: String

    @MainActor init(model: MacModel) {
        if !model.driverPresent {
            self.init("系统麦克风不可用", "麦克风不可用", "打开设置向导，检查虚拟麦克风驱动。", "输入暂时静音")
            return
        }
        switch model.state {
        case .streaming:
            self.init("正在收音", "正在收音", "Mac 正在接收 Apple Watch 的声音。", "正在接收")
        case .disconnected:
            self.init("正在重新连接", "正在重连", "手表音频已中断，连接恢复后会自动继续收音。", "输入暂时静音")
        case .starting, .connected:
            self.init("正在连接", "正在连接", "正在等待 Apple Watch 的声音。", "等待音频")
        case .failed:
            self.init("局域网连接不可用", "局域网不可用", "Mac 正在重试局域网服务。", "输入暂时静音")
        case .unpaired:
            self.init("尚未配对", "尚未配对", "打开设置向导，连接 Apple Watch。", "无音频信号")
        case .waiting:
            self.init("等待手表收音", "待收音", "在手表上轻点波纹，即可开始收音。", "无音频信号")
        }
    }

    private init(_ title: String, _ menuTitle: String, _ description: String, _ signal: String) {
        self.title = title
        self.menuTitle = menuTitle
        self.description = description
        self.signal = signal
    }
}

private struct DailyContentHeight: PreferenceKey {
    static let defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private struct DailyView: View {
    @ObservedObject var model: MacModel
    let showSetup: () -> Void
    let uninstall: () -> Void
    let showAbout: () -> Void
    let onHeightChange: (CGFloat) -> Void
    @State private var showHelp = false
    @State private var showAlwaysOnGuide = false
    @State private var confirmForget = false

    var body: some View {
        let capture = DailyCaptureStatus(model: model)
        let footerButtonStyle = MacActionStyle(prominent: false, minimumWidth: 80)
        ScrollView {
            VStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 22) {
                    HStack(spacing: 9) {
                        Label("Apple Watch", systemImage: "applewatch")
                            .font(.callout.weight(.semibold))
                        Rectangle().fill(line).frame(width: 1, height: 13)
                        Text(model.paired ? "已配对" : "未配对")
                            .font(.caption).foregroundStyle(.secondary)
                        if model.paired {
                            Rectangle().fill(line).frame(width: 1, height: 13)
                            Text(model.pairedWatchName ?? "Apple Watch")
                                .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        }
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        Text(capture.title).font(.system(size: 42, weight: .bold))
                            .accessibilityAddTraits(.isHeader)
                        Text(capture.description).font(.callout).foregroundStyle(.secondary)
                    }
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Text("输入电平").font(.caption.weight(.semibold))
                            Spacer()
                            Text(capture.signal).font(.caption).foregroundStyle(.secondary)
                        }
                        InputMeter(level: model.driverPresent ? model.level : 0)
                    }
                    .padding(18)
                    .background(paper, in: .rect(cornerRadius: 12))
                    if let error = model.error {
                        Label(error, systemImage: "exclamationmark.circle").font(.callout)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 42)
                .padding(.top, 34)
                .padding(.bottom, 30)
                Divider()
                VStack(alignment: .leading, spacing: 15) {
                    HStack(spacing: 12) {
                        Label {
                            VStack(alignment: .leading, spacing: 3) {
                                Text("WristMicMac").font(.callout.weight(.semibold))
                                Text(model.defaultInput ? "Mac 默认输入" : "可在应用中单独选用")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        } icon: {
                            Image(systemName: "mic")
                        }
                        Spacer()
                        Button("声音输入", action: openSoundSettings).buttonStyle(footerButtonStyle)
                        Button("故障排查") { showHelp.toggle() }
                            .buttonStyle(footerButtonStyle)
                            .accessibilityValue(showHelp ? "已展开" : "已收起")
                        Button("手表常驻") { showAlwaysOnGuide = true }
                            .buttonStyle(footerButtonStyle)
                        Button("设置向导", action: showSetup).buttonStyle(footerButtonStyle)
                        Button("关于", action: showAbout).buttonStyle(footerButtonStyle)
                    }
                    if showHelp {
                        Divider()
                        Text("确保 Mac 和手表在同一局域网，在手表上允许麦克风访问，再检查目标应用选用的声音输入。")
                            .font(.callout).foregroundStyle(.secondary)
                        HStack(spacing: 14) {
                            if model.driverPresent && !model.defaultInput {
                                Button("设为默认输入", action: model.selectDefault)
                                    .buttonStyle(.borderless)
                            }
                            if model.paired {
                                Button("解除配对", role: .destructive) { confirmForget = true }
                                    .buttonStyle(.plain)
                            }
                            Button("卸载驱动", role: .destructive, action: uninstall)
                                .buttonStyle(.plain)
                        }
                    }
                }
                .padding(.horizontal, 42)
                .padding(.vertical, 16)
            }
            .frame(maxWidth: 880)
            .frame(maxWidth: .infinity)
            .background {
                GeometryReader { proxy in
                    Color.clear.preference(key: DailyContentHeight.self, value: proxy.size.height)
                }
            }
        }
        .onPreferenceChange(DailyContentHeight.self) { height in
            DispatchQueue.main.async { onHeightChange(height) }
        }
        .confirmationDialog("解除与 Apple Watch 的配对？", isPresented: $confirmForget) {
            Button("解除配对", role: .destructive) {
                model.forget()
                if !model.paired { showSetup() }
            }
        } message: {
            Text("重新配对时，也请先在手表上解除配对。")
        }
        .sheet(isPresented: $showAlwaysOnGuide) {
            WatchAlwaysOnTutorialView()
        }
    }
}

private struct WatchAlwaysOnTutorialView: View {
    @Environment(\.dismiss) private var dismiss

    private let ink = Color.black
    private let path = "设置  >  通用  >  返回表盘"
    private let explanation = "此时，手腕麦克风的 App 会常驻显示在 Apple Watch，避免 Apple Watch 垂腕或息屏后自动返回主页表盘。"
    private let crownHint = "若需要回到主页面，只需按压表冠即可回到主页表盘。"
    private let steps = ["点击自定义", "点击1小时后", "打开返回 App"]

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().overlay(ink).padding(.horizontal, 28)
            HStack(alignment: .top, spacing: 16) {
                instructions
                    .frame(width: 478)
                screenshot
                    .frame(width: 250)
            }
            .padding(.horizontal, 28)
            .padding(.top, 8)
            .padding(.bottom, 15)
        }
        .overlay(alignment: .topTrailing) {
            Button { dismiss() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.black)
                    .frame(width: 26, height: 26)
                    .background(.white, in: Circle())
                    .overlay(Circle().stroke(ink, lineWidth: 1))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭手表常驻指南")
            .padding(.top, 12)
            .padding(.trailing, 18)
        }
        .frame(width: 800, height: 440)
        .background(.white)
        .foregroundStyle(ink)
        .preferredColorScheme(.light)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("手表常驻")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .frame(height: 18)
                .background(.black, in: Capsule())
                .padding(.bottom, 6)
            Text("Apple Watch开启“返回APP”权限")
                .font(.system(size: 18, weight: .bold))
                .lineLimit(1)
                .padding(.bottom, 3)
            Text("让手腕麦克风在 Apple Watch 上保持显示")
                .font(.system(size: 11))
                .padding(.bottom, 8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 28)
        .padding(.top, 18)
    }

    private var instructions: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("在 Apple Watch 或 iPhone Watch APP 中，依次打开：")
                .font(.system(size: 12, weight: .medium))
                .frame(height: 18, alignment: .leading)
                .padding(.bottom, 4)

            HStack(spacing: 0) {
                Text("路径")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 60)
                    .frame(maxHeight: .infinity)
                    .background(.black)
                VStack(alignment: .leading, spacing: 7) {
                    Text(path).font(.system(size: 12, weight: .semibold))
                    Text(">  手腕麦克风 App").font(.system(size: 11, weight: .medium))
                }
                .padding(.leading, 14)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: 56)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(ink, lineWidth: 1))
            .padding(.bottom, 6)

            HStack(spacing: 0) {
                stepTile(0, width: 159)
                Rectangle().fill(ink).frame(width: 1).padding(.vertical, 8)
                stepTile(1, width: 159)
                stepTile(2, width: 159)
            }
            .frame(width: 478, height: 76)
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(ink, lineWidth: 1))
            .padding(.bottom, 8)

            VStack(alignment: .leading, spacing: 8) {
                Text("开启后")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 9)
                    .frame(height: 18)
                    .background(.black, in: Capsule())
                Text(explanation)
                    .font(.system(size: 11, weight: .medium))
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .background(.white)
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(ink, lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .frame(height: 78)
            .padding(.bottom, 8)

            HStack(spacing: 14) {
                Image(systemName: "applewatch")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(.black)
                    .frame(width: 28, height: 28)
                    .background(.white, in: Circle())
                Text(crownHint)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white)
                    .fixedSize()
            }
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .frame(height: 73)
            .background(.black, in: RoundedRectangle(cornerRadius: 10))
        }
    }

    private func stepTile(_ index: Int, width: CGFloat) -> some View {
        let isActive = index == 2
        return VStack(alignment: .leading, spacing: 4) {
            Text("0\(index + 1)")
                .font(.system(size: 14, weight: .semibold))
            Rectangle()
                .fill(isActive ? .white : .black)
                .frame(width: 24, height: 1)
            Text(steps[index])
                .font(.system(size: 12, weight: .semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .foregroundStyle(isActive ? .white : .black)
        .padding(.horizontal, 12)
        .frame(width: width, height: 76, alignment: .leading)
        .background(isActive ? .black : .white)
        .clipped()
    }

    private var screenshot: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("iPhone Watch App 设置示例")
                .font(.system(size: 11, weight: .medium))
                .frame(height: 18, alignment: .leading)
            ZStack(alignment: .topLeading) {
                Image("WatchAlwaysOnSettings")
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 140, height: 304)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .position(x: 125, y: 152)

                RoundedRectangle(cornerRadius: 15)
                    .stroke(.white, lineWidth: 1.2)
                    .frame(width: 129, height: 21)
                    .position(x: 125, y: 211)

                HStack(spacing: 0) {
                    Text("03")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 22, height: 22)
                        .background(.black, in: Circle())
                    Rectangle().fill(.black).frame(width: 33, height: 2)
                }
                .position(x: 33.5, y: 211)
            }
            .frame(width: 250, height: 304)
        }
    }
}

struct MacQuickMenu: View {
    @ObservedObject var model: MacModel
    let settings: () -> Void
    let quit: () -> Void

    var body: some View {
        VStack(spacing: 6) {
            VStack(alignment: .leading, spacing: 4) {
                Text(DailyCaptureStatus(model: model).menuTitle)
                    .font(.system(size: 11, weight: .semibold))
                InputMeter(level: model.driverPresent ? model.level : 0, spacing: 2,
                           count: 12, barHeight: 18)
            }
            .padding(7)
            HStack(spacing: 4) {
                Button("设置", action: settings)
                Button("退出", action: quit)
            }
            .buttonStyle(MacActionStyle(prominent: false, fillsWidth: true, compact: true))
        }
        .padding(6)
        .frame(width: 160, height: 96)
        .background(.clear)
        .foregroundStyle(ink)
        .preferredColorScheme(.light)
    }
}

struct AboutView: View {
    private var versionText: String {
        let info = Bundle.main.infoDictionary ?? [:]
        let version = info["CFBundleShortVersionString"] as? String ?? "未知"
        return "版本 \(version)"
    }

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 8)
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .scaledToFit()
                .frame(width: 56, height: 56)
                .accessibilityHidden(true)
            Text("手腕麦克风")
                .font(.system(size: 24, weight: .semibold))
                .padding(.top, 10)
            Text("将Apple Watch变成Mac的系统麦克风")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .padding(.top, 6)
            Text("Turn your Apple Watch into a system microphone for Mac")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 4)
            Text(versionText)
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .padding(.top, 12)
            HStack(spacing: 14) {
                SwiftUI.Link(destination: URL(string: "https://github.com/BarrySong/WristMic")!) {
                    Label("GitHub 仓库", systemImage: "arrow.up.right.square")
                        .font(.system(size: 13, weight: .medium))
                }
                SwiftUI.Link(destination: URL(string: "https://xhslink.com/o/2gLH6dwY1y8")!) {
                    Label("小红书", systemImage: "arrow.up.right.square")
                        .font(.system(size: 13, weight: .medium))
                }
            }
            .padding(.top, 12)
            Spacer(minLength: 8)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(width: 300, height: 270)
        .background(.white)
        .preferredColorScheme(.light)
    }
}

struct InputMeter: View {
    let level: Double
    var spacing: CGFloat = 6
    var count: Int = 24
    var barHeight: CGFloat = 32

    var body: some View {
        HStack(spacing: spacing) {
            ForEach(0..<count, id: \.self) { index in
                RoundedRectangle(cornerRadius: min(4, barHeight / 4))
                    .fill(index < Int((level * Double(count)).rounded(.up)) ? ink : Color(white: 0.87))
                    .frame(height: barHeight)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("输入电平")
        .accessibilityValue(level == 0 ? "静音" : "\(Int(level * 100))%")
    }
}

private func action(_ title: String, prominent: Bool = false, _ perform: @escaping () -> Void) -> some View {
    Button(title, action: perform).buttonStyle(MacActionStyle(prominent: prominent))
}

private struct MacActionStyle: ButtonStyle {
    let prominent: Bool
    var minimumWidth: CGFloat? = nil
    var fillsWidth = false
    var compact = false
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(compact ? .caption.weight(.semibold) : .callout.weight(.semibold))
            .multilineTextAlignment(.center)
            .padding(.horizontal, compact ? 7 : 13)
            .padding(.vertical, compact ? 3 : 9)
            .frame(minWidth: minimumWidth, maxWidth: fillsWidth ? .infinity : nil,
                   minHeight: compact ? 26 : 38)
            .foregroundStyle(prominent && enabled ? .white : enabled ? ink : .secondary)
            .background(compact ? Color.white.opacity(0.12) : (prominent && enabled ? ink : enabled ? .white : paper),
                        in: .rect(cornerRadius: 8))
            .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(prominent ? .clear : line) }
            .opacity(configuration.isPressed ? 0.75 : 1)
            .contentShape(.rect(cornerRadius: 8))
    }
}

#if DEBUG
#Preview("Mac 首次设置") {
    MacWindowView(model: .preview(), navigation: MacNavigation(), reloadDriver: {}, openInstaller: {},
              uninstall: {}, showAbout: {}, onDailyHeightChange: { _ in })
}

#Preview("Mac 日常界面") {
    let navigation = MacNavigation()
    navigation.step = nil
    return MacWindowView(model: .preview(paired: true), navigation: navigation,
                         reloadDriver: {}, openInstaller: {}, uninstall: {}, showAbout: {},
                         onDailyHeightChange: { _ in })
}
#endif
