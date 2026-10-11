import AVFoundation
import MediaPlayer
import SwiftUI

/// 手势拖动模式。一次拖动只锁定一种模式, 锁定后不再随手指方向漂移。
enum PlayerDragMode { case none, seek, brightness, volume }

// MARK: - 系统亮度

/// 屏幕亮度读写。iOS 17 起 `UIScreen.main` 已废弃, 改为从当前活跃 windowScene 取 screen。
enum ScreenBrightness {
    static var value: Double {
        get { Double(keyScreen?.brightness ?? 1) }
        set { keyScreen?.brightness = CGFloat(min(max(newValue, 0), 1)) }
    }

    private static var keyScreen: UIScreen? {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first(where: { $0.activationState == .foregroundActive })?
            .screen
    }
}

// MARK: - 系统音量

/// 系统音量读写。
///
/// iOS 没有直接设置音量的 API, 业界通用做法是塞一个隐藏的 `MPVolumeView` 到窗口里,
/// 操作它的内部 UISlider。读音量则用 `AVAudioSession.outputVolume`(KVO 可用但这里按需读)。
final class SystemVolume {
    static let shared = SystemVolume()

    private let volumeView = MPVolumeView(frame: CGRect(x: -2000, y: -2000, width: 40, height: 40))

    private init() {
        volumeView.showsRouteButton = false
        volumeView.alpha = 0.001
    }

    private var slider: UISlider? {
        volumeView.subviews.compactMap { $0 as? UISlider }.first
    }

    /// MPVolumeView 必须在视图层级里才会真正作用到系统音量, 首次使用时挂到当前窗口。
    private func attachIfNeeded() {
        guard volumeView.superview == nil,
              let scene = UIApplication.shared.connectedScenes
                  .compactMap({ $0 as? UIWindowScene })
                  .first(where: { $0.activationState == .foregroundActive }),
              let window = scene.keyWindow ?? scene.windows.first
        else { return }
        window.addSubview(volumeView)
    }

    var value: Double {
        get { Double(AVAudioSession.sharedInstance().outputVolume) }
        set {
            attachIfNeeded()
            let clamped = Float(min(max(newValue, 0), 1))
            // slider 值变更需等下一个 runloop 才生效, 否则偶发不更新
            DispatchQueue.main.async { [weak self] in
                guard let self, let slider = self.slider else { return }
                slider.value = clamped
                slider.sendActions(for: .valueChanged)
            }
        }
    }
}

// MARK: - 手势层

/// 播放器手势层: 横向拖动=快进/快退, 左侧竖拖=亮度, 右侧竖拖=音量, 单击=显隐控制层。
///
/// 播放页与直播页共用。直播是实时流, 传 `seekEnabled: false` 只保留亮度/音量与单击。
/// 手势层应垫在控制按钮之下(同原先的点击层位置), 否则会吃掉按钮点击。
struct PlayerGestureOverlay: View {
    var seekEnabled: Bool = true
    /// 当前播放位置 (秒), 仅 seekEnabled 时使用
    var position: Double = 0
    /// 总时长 (秒), 仅 seekEnabled 时使用
    var duration: Double = 0
    /// 松手时提交跳转目标
    var onSeek: (Double) -> Void = { _ in }
    /// 单击画面 (显隐控制层)
    var onTap: () -> Void
    /// 手势开始/结束回调, 用于重置控制层自动隐藏计时
    var onInteraction: () -> Void = {}

    @State private var mode: PlayerDragMode = .none
    @State private var hudVisible = false
    /// 拖动起点的快照, 拖动期间不随播放进度变化
    @State private var startPosition: Double = 0
    @State private var startBrightness: Double = 1
    @State private var startVolume: Double = 0
    /// seek 模式下的目标位置与相对偏移
    @State private var targetSeconds: Double = 0
    @State private var deltaSeconds: Double = 0
    /// 亮度/音量当前值
    @State private var brightnessLevel: Double = 1
    @State private var volumeLevel: Double = 0
    /// 本次触摸是否已记录起点快照 (只在触摸下落时记一次)
    @State private var startRecorded = false
    @State private var hideTask: Task<Void, Never>?

    /// 拖动判定的最小位移, 低于此值视为点击
    private let threshold: CGFloat = 14

    var body: some View {
        GeometryReader { geo in
            Color.clear
                .contentShape(Rectangle())
                .gesture(dragGesture(width: geo.size.width, height: geo.size.height))
                .overlay { hud }
        }
    }

    // MARK: 手势

    /// 点击与拖动共用一个识别器 (`minimumDistance: 0`)。
    ///
    /// 不用 `onTapGesture` + `DragGesture` 并存的写法: 两者会争抢同一个触摸, 拖动时判定不稳定
    /// (实测自动化合成的拖拽被点击手势吃掉, 完全不触发)。这里在 `onChanged` 里按位移量自判:
    /// 位移始终不超阈值 → 松手时当点击; 超过阈值 → 按方向锁定为进度/亮度/音量。
    private func dragGesture(width: CGFloat, height: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { g in
                let dx = g.translation.width
                let dy = g.translation.height

                if !startRecorded {
                    beginDrag()
                    startRecorded = true
                }

                if mode == .none {
                    // 位移还没超过判定阈值: 可能只是点击, 先不锁定模式
                    guard abs(dx) > threshold || abs(dy) > threshold else { return }
                    if abs(dx) > abs(dy) {
                        guard seekEnabled, duration > 0 else { return }
                        mode = .seek
                    } else {
                        mode = g.startLocation.x < width / 2 ? .brightness : .volume
                    }
                    withAnimation(.easeOut(duration: 0.15)) { hudVisible = true }
                    onInteraction()
                }

                let w = max(width, 1), h = max(height, 1)
                switch mode {
                case .seek:
                    // 横向拖满整个宽度 = 跳转整段时长
                    let target = startPosition + Double(dx / w) * duration
                    targetSeconds = min(max(target, 0), duration)
                    deltaSeconds = targetSeconds - startPosition
                case .brightness:
                    // 竖向拖满整个高度 = 调整 1.0 亮度, 向上为增
                    let v = startBrightness - Double(dy / h)
                    brightnessLevel = min(max(v, 0), 1)
                    ScreenBrightness.value = brightnessLevel
                case .volume:
                    let v = startVolume - Double(dy / h)
                    volumeLevel = min(max(v, 0), 1)
                    SystemVolume.shared.value = volumeLevel
                case .none:
                    break
                }
            }
            .onEnded { _ in
                if mode == .none {
                    // 位移始终未超阈值 → 视为点击 (显隐控制层)
                    onTap()
                } else if mode == .seek, seekEnabled {
                    onSeek(targetSeconds)
                }
                mode = .none
                startRecorded = false
                if hudVisible { scheduleHide() }
            }
    }

    private func beginDrag() {
        startPosition = position
        startBrightness = ScreenBrightness.value
        startVolume = SystemVolume.shared.value
        targetSeconds = position
        deltaSeconds = 0
        brightnessLevel = startBrightness
        volumeLevel = startVolume
    }

    // MARK: HUD

    @ViewBuilder
    private var hud: some View {
        if hudVisible {
            Group {
                switch mode {
                case .seek: seekHUD
                case .brightness: levelHUD(icon: "sun.max.fill", value: brightnessLevel)
                case .volume: levelHUD(icon: volumeIcon, value: volumeLevel)
                case .none: EmptyView()
                }
            }
            .allowsHitTesting(false)
            .accessibilityIdentifier("gesture-hud")
        }
    }

    private var volumeIcon: String {
        if volumeLevel <= 0.001 { return "speaker.slash.fill" }
        return volumeLevel < 0.5 ? "speaker.wave.1.fill" : "speaker.wave.3.fill"
    }

    private var seekHUD: some View {
        VStack(spacing: 6) {
            Text(seekDeltaText)
                .font(SMFont.body.weight(.semibold))
                .foregroundStyle(SM.primary)
                .monospacedDigit()
            Text("\(Self.timeText(targetSeconds)) / \(Self.timeText(duration))")
                .font(SMFont.small)
                .foregroundStyle(.white)
                .monospacedDigit()
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .background(.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var seekDeltaText: String {
        let sign = deltaSeconds >= 0 ? "+" : "-"
        return "\(sign)\(Self.timeText(abs(deltaSeconds)))"
    }

    private func levelHUD(icon: String, value: Double) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 24)
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.25)).frame(width: 140, height: 6)
                Capsule().fill(SM.primary).frame(width: 140 * CGFloat(value), height: 6)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    // MARK: 辅助

    private func scheduleHide() {
        hideTask?.cancel()
        hideTask = Task {
            try? await Task.sleep(nanoseconds: 700_000_000)
            if Task.isCancelled { return }
            withAnimation(.easeOut(duration: 0.2)) { hudVisible = false }
        }
        onInteraction()
    }

    private static func timeText(_ s: Double) -> String {
        guard s.isFinite, s >= 0 else { return "00:00" }
        let total = Int(s)
        let h = total / 3600, m = (total % 3600) / 60, sec = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec) : String(format: "%02d:%02d", m, sec)
    }
}
