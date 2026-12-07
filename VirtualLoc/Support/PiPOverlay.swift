import AVKit
import AVFoundation
import SwiftUI
import UIKit
import Combine
import CoreMedia
import CoreVideo
import QuartzCore

extension Notification.Name {
    /// 浮動視窗上的暫停／繼續被按下
    static let teleoPiPToggle = Notification.Name("teleoPiPToggle")
    /// 浮動視窗上的「下一點」被按下（跳躍拉金盆用）
    static let teleoPiPNext = Notification.Name("teleoPiPNext")
    /// 浮動視窗上的「上一點」被按下（跳躍拉金盆用）
    static let teleoPiPPrev = Notification.Name("teleoPiPPrev")
}

/// 這顆 view 的 backing layer 就是 `AVSampleBufferDisplayLayer` 本身——
/// 把 `layerClass` 換掉，不是另外用 `addSublayer` 塞一個 displayLayer 進一個
/// 普通的 `UIView` 裡。反組譯 FreeWay 發現這就是他們的 `RouteInfoLayerView`
/// 的做法。
final class PiPDisplayLayerView: UIView {
    override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }
    var displayLayer: AVSampleBufferDisplayLayer { layer as! AVSampleBufferDisplayLayer }
}

/// 把 `PiPDisplayLayerView` 真的放進 SwiftUI 的 View 階層裡（反組譯 FreeWay
/// 發現他們是用一個叫 `RouteInfoSurface` 的 `UIViewRepresentable` 做這件事），
/// 不是像我們原本那樣另外生一個 view、用 `window.addSubview` 事後硬塞進去。
/// 子母畫面要用的 `AVSampleBufferDisplayLayer` 得是畫面渲染管線正常追蹤、
/// 真的在 View 階層裡的東西，系統才會確實合成、顯示我們送進去的內容——
/// 這正是修了座標翻轉、`isReadyForMoreMediaData`、送幀頻率都沒用，浮動視窗
/// 依然整塊黑的真正原因。放在 App 最外層（見 `VirtualLocApp.swift`），
/// 整個 App 生命週期都存在，不會因為切分頁而被拆掉重建。
struct PiPSurfaceHost: UIViewRepresentable {
    func makeUIView(context: Context) -> PiPDisplayLayerView {
        let view = PiPDisplayLayerView()
        view.backgroundColor = .clear
        view.isOpaque = false
        view.isUserInteractionEnabled = false
        PiPOverlay.shared.attach(view.displayLayer)
        return view
    }

    func updateUIView(_ uiView: PiPDisplayLayerView, context: Context) {}
}

/// 讓路線進度能用「子母畫面（Picture in Picture）」的方式浮在其他 App 最上面，
/// 離開 Teleo（例如切回 Pikmin Bloom）時還能看到走到第幾點、剩多久。
///
/// === 這一版改了什麼、為什麼 ===
/// 第一版、第二版都是用 AVKit 給「視訊通話」App 用的子母畫面
/// （`AVPictureInPictureVideoCallViewController` + 自己畫的 SwiftUI／UIButton
/// 按鈕疊在上面）。這條路有個我們一直沒抓到的根本問題：視訊通話樣式的子母畫面，
/// 在真的「浮在別的 App 上面」（不是停留在自己 App 裡）的狀態下，整塊浮動視窗
/// 的觸控是系統保留給「點一下恢復 App」這個手勢用的，不管裡面是 SwiftUI 按鈕
/// 還是原生 UIButton，自己畫的子視圖都收不到點擊——這也是為什麼兩次修法實機
/// 測試起來都一樣，一按就跳回 Teleo。
///
/// 真正能在浮在其他 App 時還正常運作的按鈕，是「播放樣式」子母畫面
/// （一般影片／Podcast App 用的那種）內建的播放控制列：暫停/繼續、
/// 快轉、倒轉這幾顆按鈕是系統自己畫、自己接住點擊的，不是我們的 View
/// 階層收到的，所以不會被「恢復 App」手勢搶走。這才是其他 App（包含你
/// 影片裡那個）做得到的真正原因。
///
/// 做法：不再用 `AVPictureInPictureVideoCallViewController`，改用
/// `AVPictureInPictureController.ContentSource(sampleBufferDisplayLayer:playbackDelegate:)`
/// 這種「播放樣式」子母畫面。我們沒有真的影片，所以把目前要顯示的狀態
/// （圖示、標題、進度條、時速——用原本那份 `PiPOverlayWidgetView` 畫面）
/// 用 `ImageRenderer` 定期拍成一張圖，包成一格「影片畫面」塞進
/// `AVSampleBufferDisplayLayer`，系統就會把它當成影片內容顯示，並在
/// 使用者點一下時自動疊出播放控制列。使用者按下控制列時，系統會呼叫
/// `PiPPlaybackDelegate` 的方法，我們在裡面轉發成跟以前一樣的
/// `NotificationCenter` 通知，`SimulationEngine` 完全不用改。
///
/// 只有「跳躍拉金盆」（`showStepControls == true`）才需要上一點／下一點，
/// 這裡用 `requiresLinearPlayback` 控制：設 `false` 才會出現快轉／倒轉，
/// 設 `true`（一般路線／跳躍收果）就只剩暫停／繼續，很像直播節目的子母畫面。
///
/// 限制／風險：
/// - 這招一樣不是官方保證給「非影片」App 用的正式用法，只是借用播放樣式子母畫面
///   的介面；如果之後系統行為改變，仍有可能需要再調整。
/// - 子母畫面能不能被使用者拖動、縮放，由系統控制，App 自己不能決定位置。
/// - 如果系統環境不支援（例如低電量模式、裝置設定限制），子母畫面可能根本開不起來；
///   這種情況下 App 其他功能完全不受影響，只是看不到那條浮動列。
@MainActor
final class PiPOverlay: NSObject, ObservableObject, AVPictureInPictureControllerDelegate {
    static let shared = PiPOverlay()

    @Published var isActive = false
    @Published var title = "Teleo"
    @Published var subtitle = ""
    @Published var speedText = ""
    @Published var isPaused = false {
        didSet {
            playbackDelegate.isPaused = isPaused
            // 暫停時把 timebase 的速率釘成 0，子母畫面的進度列才會跟著凍結在
            // 目前位置，而不是視覺上停了、但系統內部的「目前時間」還在往前跑。
            if let controlTimebase {
                CMTimebaseSetRate(controlTimebase, rate: isPaused ? 0 : 1)
            }
        }
    }
    /// 路線完成度 0...1；搖桿模式或沒有固定路線時是 nil，不顯示進度條。
    @Published var progress: Double?
    /// 跳躍拉金盆才會是 true：true 時系統子母畫面才會出現「上一點／下一點」。
    @Published var showStepControls = false

    /// 使用者是否想要這個功能（設定頁開關），預設關閉，因為會持續耗一點電。
    @AppStorage("pipOverlayEnabled") var enabled = false

    private var pip: AVPictureInPictureController?
    /// 反組譯 FreeWay 發現他們的 `AVSampleBufferDisplayLayer` 不是另外生一個
    /// `UIView` 用 `addSublayer` 塞進去、再用 `window.addSubview` 硬掛上去
    /// （我們原本的做法）。他們是自訂一個 `UIView` 子類別，把 `layerClass`
    /// 換成 `AVSampleBufferDisplayLayer`（見下面 `PiPDisplayLayerView`），
    /// 再用 SwiftUI 的 `UIViewRepresentable`（見 `PiPSurfaceHost`）把這顆 view
    /// 真的放進畫面的 SwiftUI View 階層裡，走正常的版面配置流程。我們原本那種
    /// 「硬塞進 window」的 view，不是真的被畫面渲染管線正常追蹤的一部分，
    /// 很可能這就是不管怎麼修，浮動視窗永遠整塊黑、系統根本沒有真的去合成
    /// 顯示我們送進去內容的根本原因。現在改成等 `PiPSurfaceHost` 在真正的
    /// SwiftUI 階層裡建立出這顆 view 之後，呼叫 `attach(_:)` 把 layer 接起來，
    /// 接起來之前都是 nil。
    private(set) var displayLayer: AVSampleBufferDisplayLayer?
    private let playbackDelegate = PiPPlaybackDelegate()
    private var silentPlayer: AVAudioPlayer?
    private var pixelBufferPool: CVPixelBufferPool?
    /// 定期重新送一張畫面進子母畫面，不管內容有沒有變。反組譯同類型的真實 App
    /// （用一模一樣的 AVSampleBufferDisplayLayer + 播放樣式子母畫面做法）發現它們
    /// 也有一個固定頻率的 refresh timer；我們原本只有在 `update()` 被呼叫時才
    /// 送畫面，太久沒送新的一幀，系統大概率會判斷「播放卡住了」，於是系統自己的
    /// 控制列卡在展開狀態收不回去——這才是浮動視窗「整個癱瘓」的真正原因。
    private var refreshTimer: Timer?
    /// 每一幀的時間戳不能直接拿「開機到現在」的絕對時間——那會是幾萬秒起跳，
    /// 跟我們跟系統宣告的「這是一段 0～3600 秒的影片」(`pictureInPictureControllerTimeRangeForPlayback`)
    /// 完全對不上。子母畫面的快轉／倒轉鍵能不能按、按下去要跳到哪，是系統拿
    /// 「目前播放時間」對著這段宣告的時間範圍去算的；時間戳基準不對，倒轉鍵
    /// 判斷永遠在邊界（所以按不下去），快轉鍵狀態也會算錯（按了系統內部覺得
    /// 沒有變化，所以看起來「沒反應」）。這裡自己建一個獨立的 CMTimebase，
    /// 從 0 秒開始算，每一幀都拿這個 timebase「現在」的時間當時間戳，確保跟
    /// 宣告的時間範圍是同一套座標。
    private var controlTimebase: CMTimebase?

    /// 診斷用：同一種事件只記錄一次，避免 `renderFrame()` 這種每秒跑好幾次的
    /// 函式把錯誤日誌洗版，但又能讓使用者把「設定 → 錯誤日誌」複製給我們時，
    /// 看得出到底是哪一個 guard 擋住了、卡在哪個環節，而不用再靠反組譯用猜的。
    private var loggedEvents: Set<String> = []
    private func logOnce(_ key: String, _ message: String) {
        guard !loggedEvents.contains(key) else { return }
        loggedEvents.insert(key)
        AppLog.shared.add("浮動視窗除錯：\(message)")
    }
    /// 連續失敗的次數也記一下，跟 logOnce 搭配：第一次失敗會記，之後每失敗
    /// 滿 300 次（背景 1/60 秒一次大約是 5 秒、前景 0.25 秒一次大約是 75 秒）
    /// 再追加記一次，確認「是真的一直失敗」還是「只有一開始失敗一下就好了」。
    private var renderFailCounts: [String: Int] = [:]
    private func logRepeating(_ key: String, _ message: String) {
        let n = (renderFailCounts[key] ?? 0) + 1
        renderFailCounts[key] = n
        if n == 1 || n % 300 == 0 {
            AppLog.shared.add("浮動視窗除錯：\(message)（累計第 \(n) 次）")
        }
    }

    private let renderSize = CGSize(width: 340, height: 84)
    /// 反組譯 FreeWay 的 `refreshTimer()` 發現送幀頻率不是固定的，是看 App
    /// 在不在背景動態切換：**切到背景時（也就是浮動視窗真的浮在別的 App 上
    /// 給人看的時候）用 1/60 秒一幀**（幾乎是每個畫面更新都送一次），**在前景
    /// 時才放慢成 0.25 秒一次**。我們原本不管前後台都固定每 1 秒送一幀，比它
    /// 背景時的頻率慢了快 60 倍——`isReadyForMoreMediaData` 這類系統內部的
    /// 「準備好了沒」訊號，很可能需要夠高的餵幀頻率才會正常循環、不卡住；
    /// 餵太慢，一旦卡在「沒準備好」就可能再也等不到下一次真正準備好的瞬間，
    /// 這正是加了那個檢查之後「只有開始那一瞬間看得到，之後全黑」的原因。
    private static let backgroundRefreshInterval: TimeInterval = 1.0 / 60.0
    private static let foregroundRefreshInterval: TimeInterval = 0.25
    /// 目前這一幀實際用的間隔，給 `makeSampleBuffer` 當作這一幀的 duration。
    private var currentRefreshInterval: TimeInterval = PiPOverlay.foregroundRefreshInterval

    private override init() {
        super.init()
        playbackDelegate.onToggle = { [weak self] in
            NotificationCenter.default.post(name: .teleoPiPToggle, object: nil)
            Task { @MainActor in self?.isPaused.toggle() }
        }
        playbackDelegate.onSkip = { goBack in
            NotificationCenter.default.post(name: goBack ? .teleoPiPPrev : .teleoPiPNext, object: nil)
        }
    }

    /// 由 `PiPSurfaceHost`（SwiftUI 的 `UIViewRepresentable`）在真的建立那顆
    /// view 時呼叫一次，把它的 backing layer（就是 `AVSampleBufferDisplayLayer`
    /// 本身，不是另外塞進去的 sublayer）接起來。在這之前 `displayLayer` 是
    /// nil，`prepare()` 會先等著、什麼都不做。
    func attach(_ layer: AVSampleBufferDisplayLayer) {
        guard displayLayer == nil else {
            logOnce("attach.alreadyAttached", "attach() 被呼叫了不只一次，第二次(含)之後都被 guard 擋掉（這本身是正常的，只是記一下）")
            return
        }
        logOnce("attach.ok", "attach() 成功接上 displayLayer")
        layer.videoGravity = .resizeAspect
        // 跟反組譯 FreeWay 看到的一樣：layer 本身設成透明、不透明度 false，
        // 這樣這顆幾乎看不見的 host view 才不會在正常畫面上露出任何痕跡。
        layer.backgroundColor = UIColor.clear.cgColor
        layer.isOpaque = false
        layer.controlTimebase = PiPOverlay.makeControlTimebase()
        self.controlTimebase = layer.controlTimebase
        self.displayLayer = layer
        if enabled { renderFrame() }
    }

    /// 在 App 啟動時呼叫一次，準備好（但不會立刻顯示）子母畫面。
    func prepare() {
        guard enabled, pip == nil else {
            if pip != nil { logOnce("prepare.alreadyPrepared", "prepare() 被重複呼叫，pip controller 已經存在了") }
            return
        }
        // `PiPSurfaceHost` 還沒在 SwiftUI 階層裡真的建立出 view、呼叫
        // `attach(_:)` 之前，這裡先放棄，下次 `start()` 會再試一次。
        guard let displayLayer else {
            logOnce("prepare.noDisplayLayer", "prepare() 失敗：displayLayer 還是 nil，PiPSurfaceHost 這顆 view 可能還沒被 SwiftUI 真的建立出來、或 attach() 根本沒被呼叫到")
            return
        }
        guard AVPictureInPictureController.isPictureInPictureSupported() else {
            logOnce("prepare.notSupported", "prepare() 失敗：這支裝置／這個情境回報 isPictureInPictureSupported() 是 false")
            return
        }

        let source = AVPictureInPictureController.ContentSource(
            sampleBufferDisplayLayer: displayLayer, playbackDelegate: playbackDelegate)
        let controller = AVPictureInPictureController(contentSource: source)
        controller.delegate = self
        controller.canStartPictureInPictureAutomaticallyFromInline = true
        controller.requiresLinearPlayback = !showStepControls
        self.pip = controller
        logOnce("prepare.ok", "prepare() 成功建立 AVPictureInPictureController")

        renderFrame()
    }

    /// 兩次嘗試「開始浮動」之間，至少要間隔這麼久。
    ///
    /// 抓到的真正 bug：`SimulationEngine.updatePiPOverlay()` 每個 tick（大約
    /// 每秒一次）都會呼叫一次 `start()`，原本想法是「已經在顯示就不重做」靠
    /// `pip.isPictureInPictureActive` 擋掉，重複呼叫沒副作用。但如果
    /// `pip.startPictureInPicture()` 失敗了（例如系統當下拒絕），
    /// `isPictureInPictureActive` 永遠不會變成 true，於是「已經在顯示」這個
    /// guard 擋不住，下一個 tick 又會再呼叫一次 `startPictureInPicture()`，
    /// 又失敗，再下一個 tick 又呼叫……變成每秒狂打 `startPictureInPicture()`
    /// 的迴圈。而 iOS 在短時間內收到重複的 `startPictureInPicture()` 呼叫、
    /// 尤其是前一次才剛失敗，會直接拒絕（這就是日誌裡連續一分多鐘「Failed to
    /// start picture in picture」的來源），要等一段時間系統內部的狀態恢復
    /// 才會再放行——這也可能是之前浮動視窗「看起來整塊黑」的部分原因：使用者
    /// 看到的其實是這個失敗/重試迴圈中間，畫面根本來不及顯示任何內容就又被
    /// 中斷的那個瞬間，不一定每次都是真的黑屏。
    ///
    /// 修法：加個簡單的冷卻時間，同一次失敗之後至少等 3 秒才讓下一個 tick
    /// 真的去呼叫 `startPictureInPicture()`，不要每秒狂打。
    private static let minRetryInterval: TimeInterval = 3
    private var lastStartAttemptAt: Date?

    /// 開始浮動（通常在路線開始跑、或 App 要切到背景時呼叫）。
    func start() {
        guard enabled else { return }
        prepare()
        guard let pip else {
            logOnce("start.noPip", "start() 失敗：prepare() 之後 pip controller 還是 nil（通常代表上面 prepare.noDisplayLayer 或 prepare.notSupported 其中一個發生了）")
            return
        }
        guard !pip.isPictureInPictureActive else { return }
        if let lastStartAttemptAt, Date().timeIntervalSince(lastStartAttemptAt) < PiPOverlay.minRetryInterval {
            logRepeating("start.cooldown", "start() 被跳過：距離上次嘗試還不到 \(Int(PiPOverlay.minRetryInterval)) 秒的冷卻時間，避免每個 tick 狂打 startPictureInPicture()")
            return
        }
        lastStartAttemptAt = Date()
        logOnce("start.possible", "start() 當下 pip.isPictureInPicturePossible = \(pip.isPictureInPicturePossible)")
        logOnce("start.ok", "start() 呼叫了 pip.startPictureInPicture()")
        startSilentAudio()
        pip.startPictureInPicture()
        startRefreshTimer()
    }

    func stop() {
        pip?.stopPictureInPicture()
        stopSilentAudio()
        stopRefreshTimer()
    }

    /// 重畫、重送一幀，讓系統一直覺得「畫面持續在播」，不會卡在控制列展開的
    /// 狀態。即使內容完全沒變，也要送，這點是刻意的。
    ///
    /// 不用固定頻率的 repeating Timer，改成「送一幀→排下一次→送一幀→...」
    /// 這種自己重新排程的寫法，每次排程時都重新看一下 App 在不在背景，決定
    /// 下一幀要多快送（見 `backgroundRefreshInterval`／`foregroundRefreshInterval`
    /// 上面的註解）。
    private func startRefreshTimer() {
        stopRefreshTimer()
        scheduleNextRefresh()
    }

    private func scheduleNextRefresh() {
        let interval = UIApplication.shared.applicationState == .background
            ? PiPOverlay.backgroundRefreshInterval
            : PiPOverlay.foregroundRefreshInterval
        currentRefreshInterval = interval
        let timer = Timer(timeInterval: interval, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.renderFrame()
                self.scheduleNextRefresh()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        refreshTimer = timer
    }

    private func stopRefreshTimer() {
        refreshTimer?.invalidate()
        refreshTimer = nil
    }

    /// 更新浮動列顯示的文字內容。
    /// - speedText：目前時速，放大顯示在最醒目的位置。
    /// - progress：路線完成度 0...1，傳 nil 就不顯示進度條（例如搖桿模式）。
    /// - showStepControls：是否要出現「上一點／下一點」（跳躍拉金盆才需要）；
    ///   這裡會連動 `requiresLinearPlayback`，決定系統要不要畫快轉／倒轉按鈕。
    func update(title: String, subtitle: String, speedText: String, isPaused: Bool,
                progress: Double? = nil, showStepControls: Bool = false) {
        self.title = title
        self.subtitle = subtitle
        self.speedText = speedText
        self.isPaused = isPaused
        self.progress = progress
        self.showStepControls = showStepControls
        pip?.requiresLinearPlayback = !showStepControls
        renderFrame()
        // 使用者在路線跑的途中，到設定頁把開關關掉的話，這裡會順便把正在顯示的浮動視窗收起來，
        // 不用等下一次路線開始/結束才生效。
        if !enabled, pip?.isPictureInPictureActive == true { stop() }
    }

    // MARK: 把目前狀態畫成一張圖，當作子母畫面的「影片畫面」餵進去

    /// 直接用 Core Graphics／UIKit 的 `draw(in:)` 把目前狀態畫進 pixel buffer，
    /// 不再經過 SwiftUI 的 `ImageRenderer`。反組譯參考的真實 App（跟我們用
    /// 同一套子母畫面技術）就是這樣做的：字型、顏色、段落樣式都只建立一次、
    /// 靜態快取起來（見 `PiPFrameStyle`），不是每一幀都重新跑一次 SwiftUI 的
    /// 版面計算，這樣持續每秒畫一次才不容易卡頓、比較省電。
    private func renderFrame() {
        guard let displayLayer else {
            logOnce("render.noDisplayLayer", "renderFrame() 被呼叫，但 displayLayer 是 nil（還沒 attach）")
            return
        }
        rebaseControlTimebaseIfNeeded()
        // 反組譯 FreeWay 的 render() 發現：他們送每一幀之前，一定先做這兩個檢查，
        // 跟我們原本「每秒硬塞一幀，完全不管 displayLayer 準備好了沒」完全不一樣。
        // `AVSampleBufferDisplayLayer` 在它還沒準備好收下一筆資料時被硬塞，很容易
        // 整個卡住、永遠顯示不出任何畫面（只剩一片黑）——這才是浮動視窗從頭到尾
        // 都「整塊黑、連背景色都沒有」的真正原因，不只是座標翻轉的問題。
        if displayLayer.status == .failed {
            logRepeating("render.statusFailed", "displayLayer.status 是 .failed，已呼叫 flush()")
            displayLayer.flush()
        }
        guard displayLayer.isReadyForMoreMediaData else {
            logRepeating("render.notReady", "displayLayer.isReadyForMoreMediaData 是 false，這一幀被跳過沒有送出")
            return
        }
        guard let pixelBuffer = acquirePixelBuffer() else {
            logRepeating("render.noPixelBuffer", "acquirePixelBuffer() 失敗，拿不到 pixel buffer")
            return
        }
        draw(into: pixelBuffer)
        guard let sampleBuffer = makeSampleBuffer(from: pixelBuffer, duration: currentRefreshInterval) else {
            logRepeating("render.noSampleBuffer", "makeSampleBuffer() 失敗，CMSampleBufferCreateForImageBuffer 沒有成功")
            return
        }
        logOnce("render.enqueuedOnce", "成功 enqueue 第一幀畫面到 displayLayer")
        displayLayer.enqueue(sampleBuffer)
    }

    /// 浮動視窗可能一開就是幾十分鐘（路線很長、或搖桿長時間搖著），但我們跟
    /// 系統宣告的是「這是一段 1 小時（3600 秒）長的影片」。快接近那個 1 小時
    /// 上限時，把 timebase 的時間撥回去一點、留出空間，不然繼續往前只會
    /// 超出宣告的範圍，快轉鍵之後又會開始判斷錯亂（跟最初那個 bug一樣）。
    /// 使用者不會感覺到這個動作（進度列極少數情況下可能輕微跳一下），換來的是
    /// 長時間使用時快轉／倒轉鍵持續正常可按。
    private func rebaseControlTimebaseIfNeeded() {
        guard let controlTimebase else { return }
        let elapsed = CMTimeGetSeconds(CMTimebaseGetTime(controlTimebase))
        guard elapsed >= 3000 else { return }
        CMTimebaseSetTime(controlTimebase, time: CMTime(seconds: 60, preferredTimescale: 600))
    }

    /// 建一個獨立、從 0 秒開始算的 CMTimebase，給 displayLayer 當作
    /// `controlTimebase`，往後每一幀的時間戳都從這裡拿「現在幾秒」，
    /// 跟宣告的 `pictureInPictureControllerTimeRangeForPlayback`（0～3600 秒）
    /// 用同一套座標。理由見 `controlTimebase` 屬性上的註解。
    private static func makeControlTimebase() -> CMTimebase? {
        var timebase: CMTimebase?
        CMTimebaseCreateWithSourceClock(
            allocator: kCFAllocatorDefault,
            sourceClock: CMClockGetHostTimeClock(),
            timebaseOut: &timebase)
        guard let timebase else { return nil }
        CMTimebaseSetTime(timebase, time: .zero)
        CMTimebaseSetRate(timebase, rate: 1.0)
        return timebase
    }

    /// 用一個固定大小的 pool 重複借用 pixel buffer，不要每一幀都重新配置記憶體——
    /// 反組譯參考的 App 也是這樣做，持續每秒送幀時比較不會造成記憶體壓力/掉幀。
    private func pixelBufferPool(width: Int, height: Int) -> CVPixelBufferPool? {
        if let pixelBufferPool { return pixelBufferPool }
        let pixelAttrs: [CFString: Any] = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            // 真正找到的根本原因：這裡原本沒有這個 key。沒有它，
            // CVPixelBufferPool 配出來的 buffer 不會是「IOSurface」後端的記憶體，
            // 只是我們自己 App 行程裡的一塊普通記憶體。我們自己的行程讀寫完全
            // 沒問題——這也是為什麼讀回像素算亮度那段診斷顯示內容是對的
            // （平均 alpha=255、最大亮度=255，代表背景漸層+白色文字都真的畫上去
            // 了）。但子母畫面的浮動視窗，在系統層級其實是由「另一個行程」
            // （系統的視窗合成器）負責畫出來的，不是我們自己的 App 行程直接畫在
            // 螢幕上。要讓另一個行程能存取同一塊畫面記憶體，這塊記憶體必須是
            // IOSurface 後端的（這是 iOS 裡唯一能跨行程分享畫面內容的機制）。
            // 沒有這個 key，`enqueue()` 呼叫本身不會報錯（我們自己的行程端完全
            // 正常），但系統合成器那邊拿到的 buffer 其實存取不到真正的像素內容，
            // 只能顯示空白／黑色——這才是浮動視窗「一直全黑、但畫面內容本身是對
            // 的」的真正原因。加上這個 key（給空字典就等於「用預設方式配置一個
            // IOSurface」）就能解決。
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        ]
        var pool: CVPixelBufferPool?
        CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, pixelAttrs as CFDictionary, &pool)
        pixelBufferPool = pool
        return pool
    }

    private func acquirePixelBuffer() -> CVPixelBuffer? {
        let scale = UIScreen.main.scale
        let width = Int(renderSize.width * scale)
        let height = Int(renderSize.height * scale)
        guard let pool = pixelBufferPool(width: width, height: height) else { return nil }
        var pixelBuffer: CVPixelBuffer?
        let status = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pixelBuffer)
        guard status == kCVReturnSuccess, let buffer = pixelBuffer else { return nil }
        return buffer
    }

    /// 把目前的畫面內容直接畫進 pixel buffer 的 CGContext，座標用「點」為單位
    /// （跟 renderSize 一樣），先把 context 依螢幕倍率放大，畫起來才不用自己
    /// 到處乘 scale。
    ///
    /// 這裡漏掉的一步、也是之前浮動視窗「整塊黑底看不到字」的真正原因：
    /// `CGBitmapContext` 原生座標系是「左下角為原點、y 往上」，但
    /// `NSAttributedString.draw`／`UIBezierPath`／`UIImage.draw` 這些 UIKit
    /// 畫法都假設「左上角為原點、y 往下」，兩邊對不起來。之前只有
    /// `scaleBy(scale, scale)`，完全沒處理這個上下顛倒的問題，所以背景那片
    /// 滿版漸層看起來沒事（本來就對稱、翻不翻都一樣），但圖示、文字、進度條
    /// 這些照「左上角原點」算出來的位置跟形狀，實際畫出來的時候整個上下顛倒、
    /// 位置也對不上，疊在一起幾乎等於什麼都看不到。反組譯真實 App 的
    /// `render()`，看到它在 `UIGraphicsPushContext` 之前多做了
    /// `CGContextTranslateCTM` 再 `CGContextScaleCTM`——這正是標準的「把
    /// CGBitmapContext 轉成 UIKit 座標系」寫法：先把原點平移到左上角高度，
    /// 再把 y 方向乘上負值翻過來（順便套用螢幕倍率）。補上這兩行就是這次的修法。
    private func draw(into pixelBuffer: CVPixelBuffer) {
        let scale = UIScreen.main.scale
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
        guard let context = CGContext(
            data: CVPixelBufferGetBaseAddress(pixelBuffer),
            width: width, height: height,
            bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(pixelBuffer),
            space: PiPFrameStyle.colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return }

        context.clear(CGRect(x: 0, y: 0, width: width, height: height))
        // 翻轉成「左上角原點、y 往下」的 UIKit 座標系，同時套用螢幕倍率，
        // 畫的時候才能直接用 renderSize 這種「點」為單位的座標，不用自己換算。
        //
        // 這裡原本寫 `renderSize.height`（「點」為單位，例如 84），但這個
        // CGContext 本身是用「像素」為單位建出來的（width/height 來自
        // CVPixelBufferGetWidth/Height，在 3x 螢幕上是 84*3=252 像素，不是 84）。
        // `translateBy` 的平移量要跟 context 當下的座標單位一致——也就是要用
        // 「像素高度」而不是「點高度」。用錯成點高度，相當於只把原點往上移了
        // 1/3 該移的距離，後面再乘上 `scaleBy(y: -scale)` 放大 3 倍，結果就是
        // 幾乎所有畫面內容（圖示、文字、進度條）算出來的 y 座標都落在整個
        // pixel buffer 的範圍之外，被 Core Graphics 直接裁掉、完全沒有畫出來；
        // 只有最上緣那條細線剛好卡在邊界附近才看得到一點點。這才是浮動視窗
        // 「整塊黑、只剩系統自己畫的暫停鍵、什麼文字圖示都看不到」真正的原因——
        // 前面幾輪修的 timebase／isReadyForMoreMediaData／UIViewRepresentable
        // 架構都是真的需要修的問題，但這一行的單位換算錯誤才是「畫面內容」
        // 本身完全消失的根本原因。改成用這個 context 實際的像素高度
        // （`CGFloat(height)`）才對。
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: scale, y: -scale)
        UIGraphicsPushContext(context)
        PiPFrameStyle.draw(overlay: self, in: CGRect(origin: .zero, size: renderSize))
        UIGraphicsPopContext()

        // 除錯用：前面的 log 只能證明「enqueue 沒有報錯」，沒辦法證明「buffer
        // 裡面真的畫了東西」。這裡直接讀回剛剛畫好的像素，算一下平均亮度跟
        // 「有沒有不透明(alpha>0)的像素」，藉此分辨到底是：
        //   (a) buffer 裡本來就是空的/全黑/全透明 → bug 還是在我們的畫圖這邊
        //   (b) buffer 裡其實有正常內容（有亮度、有不透明像素）→ 代表我們這邊
        //       畫對了，問題出在更下游、AVKit 怎麼把這個 layer 顯示到浮動
        //       視窗上，不是這份檔案能解的問題了
        // 最多記 10 次（第一幀 + 之後每 900 幀一次），抓到足夠的樣本就好，
        // 不要讓背景 1/60 秒一幀的頻率把日誌洗爆。
        drawDebugFrameCount += 1
        if drawDebugSampleLogCount < 10, drawDebugFrameCount == 1 || drawDebugFrameCount % 900 == 0 {
            drawDebugSampleLogCount += 1
            sampleFrameContent(data: CVPixelBufferGetBaseAddress(pixelBuffer),
                                bytesPerRow: CVPixelBufferGetBytesPerRow(pixelBuffer),
                                width: width, height: height,
                                frameNumber: drawDebugFrameCount)
        }
    }

    private var drawDebugFrameCount = 0
    private var drawDebugSampleLogCount = 0
    /// BGRA、premultipliedFirst 的記憶體排列是 [B,G,R,A, B,G,R,A, ...]，
    /// 每隔一段距離抽樣一些像素，算平均亮度（B+G+R 平均）跟平均 alpha，
    /// 不用整張掃描，避免背景每秒 60 次把 CPU 吃光。
    private func sampleFrameContent(data: UnsafeMutableRawPointer?, bytesPerRow: Int, width: Int, height: Int, frameNumber: Int) {
        guard let data else {
            logOnce("draw.sample.nilData", "第 \(frameNumber) 幀：base address 是 nil，完全讀不到像素資料")
            return
        }
        let buf = data.assumingMemoryBound(to: UInt8.self)
        var sumBrightness = 0
        var sumAlpha = 0
        var sampleCount = 0
        var maxBrightness = 0
        let stepX = max(1, width / 40)
        let stepY = max(1, height / 20)
        var y = 0
        while y < height {
            var x = 0
            let rowBase = y * bytesPerRow
            while x < width {
                let i = rowBase + x * 4
                guard i + 3 < bytesPerRow * height else { break }
                let b = Int(buf[i]); let g = Int(buf[i + 1]); let r = Int(buf[i + 2]); let a = Int(buf[i + 3])
                let brightness = (r + g + b) / 3
                sumBrightness += brightness
                sumAlpha += a
                maxBrightness = max(maxBrightness, brightness)
                sampleCount += 1
                x += stepX
            }
            y += stepY
        }
        guard sampleCount > 0 else { return }
        let avgBrightness = sumBrightness / sampleCount
        let avgAlpha = sumAlpha / sampleCount
        logOnce("draw.sample.\(frameNumber)",
                "第 \(frameNumber) 幀抽樣結果：平均亮度=\(avgBrightness)/255，最大亮度=\(maxBrightness)/255，平均 alpha=\(avgAlpha)/255（抽樣 \(sampleCount) 點）")
        // key 帶了 frameNumber，每次都是新 key，所以不會被 logOnce 擋掉——真正的
        // 節流是靠上面呼叫端的 `drawDebugSampleLogCount < 10` 跟「每 900 幀」控制，
        // 最多只會記 10 筆，不會洗版。
    }

    /// duration 給實際的畫面間隔（不是 `.invalid`），讓系統知道這是持續在播放的
    /// 內容、下一幀大概什麼時候會來，而不是一張「播完就沒了」的單張畫面。
    ///
    /// presentationTimeStamp 改拿 `controlTimebase`「現在」的時間（從 0 秒起算），
    /// 不能用 `CMClockGetTime(CMClockGetHostTimeClock())`——那是裝置開機到現在的
    /// 絕對時間，通常是幾萬秒起跳，跟我們宣告的「0～3600 秒影片」完全對不上，
    /// 這正是快轉／倒轉按鈕判斷錯亂（倒轉永遠灰掉、快轉按了沒反應）的根本原因。
    private func makeSampleBuffer(from pixelBuffer: CVPixelBuffer, duration: TimeInterval) -> CMSampleBuffer? {
        var formatDescription: CMFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault, imageBuffer: pixelBuffer, formatDescriptionOut: &formatDescription)
        guard let formatDescription else { return nil }

        let pts = controlTimebase.map { CMTimebaseGetTime($0) } ?? CMClockGetTime(CMClockGetHostTimeClock())
        var timing = CMSampleTimingInfo(
            duration: CMTime(seconds: duration, preferredTimescale: 600),
            presentationTimeStamp: pts,
            decodeTimeStamp: .invalid)
        var sampleBuffer: CMSampleBuffer?
        let status = CMSampleBufferCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            dataReady: true,
            makeDataReadyCallback: nil,
            refcon: nil,
            formatDescription: formatDescription,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer)
        guard status == noErr else { return nil }
        return sampleBuffer
    }

    // MARK: 無聲音訊，協助背景不被系統中止

    private func startSilentAudio() {
        guard silentPlayer == nil else { silentPlayer?.play(); return }
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default, options: [])
            try AVAudioSession.sharedInstance().setActive(true)
            let data = PiPOverlay.makeSilentWavData(seconds: 1)
            let player = try AVAudioPlayer(data: data, fileTypeHint: AVFileType.wav.rawValue)
            player.numberOfLoops = -1
            player.volume = 0
            player.play()
            silentPlayer = player
        } catch {
            AppLog.shared.add("浮動視窗背景音訊啟動失敗：\(error.localizedDescription)")
        }
    }

    private func stopSilentAudio() {
        silentPlayer?.stop()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    /// 產生一小段靜音的 WAV 資料，不用額外打包音訊檔進 App。
    private static func makeSilentWavData(seconds: Double, sampleRate: Double = 8000) -> Data {
        let frameCount = Int(seconds * sampleRate)
        var data = Data()
        let byteRate = Int32(sampleRate) * 1 * 2
        let blockAlign: Int16 = 2
        let dataSize = Int32(frameCount * 2)
        let chunkSize = 36 + dataSize

        func append(_ s: String) { data.append(s.data(using: .ascii)!) }
        func append(_ v: Int32) { var le = v.littleEndian; data.append(Data(bytes: &le, count: 4)) }
        func append(_ v: Int16) { var le = v.littleEndian; data.append(Data(bytes: &le, count: 2)) }

        append("RIFF"); append(chunkSize); append("WAVE")
        append("fmt "); append(Int32(16))
        append(Int16(1))              // PCM
        append(Int16(1))              // mono
        append(Int32(sampleRate))
        append(byteRate)
        append(blockAlign)
        append(Int16(16))             // bits per sample
        append("data"); append(dataSize)
        data.append(Data(count: frameCount * 2))
        return data
    }

    // MARK: AVPictureInPictureControllerDelegate
    //
    // 這幾個方法原本沒加 `nonisolated`：`PiPOverlay` 整個類別標了 `@MainActor`，
    // 裡面的方法預設都是「main actor-isolated」，但 `AVPictureInPictureControllerDelegate`
    // 這個協定本身的方法簽名是 `nonisolated`（系統可能從任意執行緒呼叫）。在新一點的
    // Xcode / Swift 工具鏈（這次 GitHub Actions 用的跑機顯然比先前 Codemagic 編譯時
    // 用的新）下，這個不一致從「警告」變成直接編譯失敗的 error（`error: main actor-isolated
    // instance method ... cannot be used to satisfy nonisolated requirement from protocol`）。
    // 這跟浮動視窗全黑那個問題完全無關，純粹是這次编译器版本更嚴格了才冒出來的。
    // 修法：方法本身標成 `nonisolated`，裡面要碰 `@MainActor` 的屬性/方法時用
    // `Task { @MainActor in ... }` 包起來，跳回主執行緒做。

    nonisolated func pictureInPictureControllerDidStartPictureInPicture(_ controller: AVPictureInPictureController) {
        Task { @MainActor in
            self.isActive = true
            AppLog.shared.add("浮動視窗除錯：pictureInPictureControllerDidStartPictureInPicture 被呼叫，子母畫面真的開始了")
        }
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
        Task { @MainActor in
            self.isActive = false
            self.stopRefreshTimer()
        }
    }

    nonisolated func pictureInPictureController(_ controller: AVPictureInPictureController,
                                                 failedToStartPictureInPictureWithError error: Error) {
        Task { @MainActor in
            self.isActive = false
            self.stopRefreshTimer()
            AppLog.shared.add("浮動視窗開啟失敗：\(error.localizedDescription)")
        }
    }

    /// 反組譯比對真實 App 後補上的方法，之前完全漏掉了。使用者點一下子母畫面
    /// 要「恢復回 App」時，系統會呼叫這個方法，**要等我們呼叫 completionHandler
    /// 之後，系統才會真的把控制列收掉、完成轉場**。沒實作這個方法，系統在某些
    /// 情況下可能會一直等這個回呼等不到，導致控制列卡住收不回去——這很可能就是
    /// 浮動視窗「整個癱瘓」的真正原因，不是上一版猜的「太久沒送新畫面」而已
    /// （那個也該修，但這個才是關鍵）。我們沒有自訂的「恢復畫面」轉場動畫，
    /// 直接回報完成就好。
    nonisolated func pictureInPictureController(_ controller: AVPictureInPictureController,
                                                 restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
        completionHandler(true)
    }

    nonisolated func pictureInPictureControllerWillStartPictureInPicture(_ controller: AVPictureInPictureController) {}

    nonisolated func pictureInPictureControllerWillStopPictureInPicture(_ controller: AVPictureInPictureController) {}
}

/// 系統「播放樣式」子母畫面的控制代理：暫停/繼續、快轉、倒轉這幾顆按鈕
/// 是系統自己畫、自己接住點擊的（跟 Podcast、影片 App 子母畫面上那排按鈕
/// 一樣），所以就算子母畫面浮在別的 App 上面也能正常點——不會被系統
/// 「點一下恢復 App」的手勢搶走，這正是前兩版自己畫按鈕做不到的地方。
///
/// 系統可能在背景執行緒呼叫這幾個方法，所以用鎖保護狀態，並把實際動作
/// （post 通知、更新 @Published）丟回主執行緒處理。
final class PiPPlaybackDelegate: NSObject, AVPictureInPictureSampleBufferPlaybackDelegate {
    private let lock = NSLock()
    private var _isPaused = false
    var isPaused: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _isPaused }
        set { lock.lock(); _isPaused = newValue; lock.unlock() }
    }

    /// 使用者按下系統的暫停／繼續。
    var onToggle: (() -> Void)?
    /// 使用者按下系統的快轉（false）／倒轉（true）。
    var onSkip: ((_ goBack: Bool) -> Void)?

    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
                                     setPlaying playing: Bool) {
        // 系統按鈕「要播放」但我們目前是暫停（或反過來），才真的需要切換；
        // 避免系統重複呼叫時，暫停狀態被來回切兩次。
        if playing == isPaused {
            DispatchQueue.main.async { [weak self] in self?.onToggle?() }
        }
    }

    /// 反組譯真實 App 挖出來的關鍵差異：它們回的不是「無限長」，而是
    /// `CMTime(seconds: 3600, preferredTimescale: 600)`——假裝自己是一段
    /// 1 小時長的影片，不是真的直播。我們原本回傳 `.positiveInfinity`，
    /// 系統會把這個子母畫面當成「直播」處理，介面上才會一直出現「直播」
    /// 字樣跟那條特別長的進度／控制列，而且很可能就是因為這樣，控制列
    /// 展開之後比較容易卡住收不回去（直播樣式的 PiP 本來就比較像一個
    /// 持續開著的面板，不是「播一下、收起來」的一般影片）。改成有限長度，
    /// 系統會把它當一般影片處理，skip 按鈕一樣正常可以用。
    func pictureInPictureControllerTimeRangeForPlayback(
        _ pictureInPictureController: AVPictureInPictureController
    ) -> CMTimeRange {
        CMTimeRange(start: .zero, duration: CMTime(seconds: 3600, preferredTimescale: 600))
    }

    func pictureInPictureControllerIsPlaybackPaused(
        _ pictureInPictureController: AVPictureInPictureController
    ) -> Bool {
        isPaused
    }

    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
                                     didTransitionToRenderSize newRenderSize: CMVideoDimensions) {}

    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
                                     skipByInterval skipInterval: CMTime,
                                     completion completionHandler: @escaping () -> Void) {
        let goBack = CMTimeGetSeconds(skipInterval) < 0
        DispatchQueue.main.async { [weak self] in
            self?.onSkip?(goBack)
            completionHandler()
        }
    }

    func pictureInPictureControllerShouldProhibitBackgroundAudioPlayback(
        _ pictureInPictureController: AVPictureInPictureController
    ) -> Bool {
        false
    }
}

/// 浮動視窗畫面的樣式與畫法。顏色、字型、段落樣式都是靜態、只建立一次就快取
/// 起來，跟反組譯參考的真實 App 一樣——避免每秒重畫一次時反覆建立這些物件。
/// 版面（圖示圓圈＋狀態小圓點、標題/字幕、進度條、右側時速）照搬原本
/// `PiPOverlayWidgetView` 的 SwiftUI 版型，只是改用 Core Graphics／UIKit 的
/// `draw(in:)` 畫出來，不再是 SwiftUI 的 View。
@MainActor
private enum PiPFrameStyle {
    static let colorSpace = CGColorSpaceCreateDeviceRGB()

    static let titleFont = UIFont.systemFont(ofSize: 13, weight: .semibold)
    static let subtitleFont = UIFont.systemFont(ofSize: 11, weight: .regular)
    static let speedFont = UIFont.monospacedDigitSystemFont(ofSize: 19, weight: .bold)

    static let paragraph: NSParagraphStyle = {
        let p = NSMutableParagraphStyle()
        p.lineBreakMode = .byTruncatingTail
        return p
    }()

    static let backgroundColors: CFArray = [
        UIColor(red: 0.07, green: 0.09, blue: 0.09, alpha: 1).cgColor,
        UIColor.black.cgColor,
    ] as CFArray
    static let backgroundGradient = CGGradient(colorsSpace: colorSpace, colors: backgroundColors, locations: [0, 1])
    static let topHairline = UIColor.white.withAlphaComponent(0.08).cgColor
    static let subtitleColor = UIColor.white.withAlphaComponent(0.65)
    static let progressTrackColor = UIColor.white.withAlphaComponent(0.15)
    static let pausedAccent = UIColor(red: 0.95, green: 0.55, blue: 0.15, alpha: 1)
    static let runningAccent = UIColor(red: 0.20, green: 0.85, blue: 0.80, alpha: 1)

    static func attributes(font: UIFont, color: UIColor) -> [NSAttributedString.Key: Any] {
        [.font: font, .foregroundColor: color, .paragraphStyle: paragraph]
    }

    static func draw(overlay: PiPOverlay, in rect: CGRect) {
        guard let context = UIGraphicsGetCurrentContext() else { return }
        let accent = overlay.isPaused ? pausedAccent : runningAccent

        // 背景漸層 + 上緣細線
        context.saveGState()
        context.addRect(rect)
        context.clip()
        if let backgroundGradient {
            context.drawLinearGradient(backgroundGradient,
                                        start: CGPoint(x: rect.minX, y: rect.minY),
                                        end: CGPoint(x: rect.maxX, y: rect.maxY),
                                        options: [])
        }
        context.restoreGState()
        context.setFillColor(topHairline)
        context.fill(CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: 1))

        let content = rect.insetBy(dx: 14, dy: 12)

        // 左：狀態圖示圓圈 + 右下角狀態小圓點
        let iconDiameter: CGFloat = 46
        let iconRect = CGRect(x: content.minX, y: content.midY - iconDiameter / 2,
                               width: iconDiameter, height: iconDiameter)
        context.setFillColor(accent.withAlphaComponent(0.18).cgColor)
        context.fillEllipse(in: iconRect)
        let symbolName = overlay.isPaused ? "pause.fill" : "location.fill"
        if let symbol = UIImage(systemName: symbolName,
                                 withConfiguration: UIImage.SymbolConfiguration(pointSize: 18, weight: .bold))?
            .withTintColor(accent, renderingMode: .alwaysOriginal) {
            let size = symbol.size
            symbol.draw(in: CGRect(x: iconRect.midX - size.width / 2, y: iconRect.midY - size.height / 2,
                                    width: size.width, height: size.height))
        }
        let dotDiameter: CGFloat = 11
        let dotRect = CGRect(x: iconRect.maxX - dotDiameter, y: iconRect.maxY - dotDiameter,
                              width: dotDiameter, height: dotDiameter)
        context.setFillColor(accent.cgColor)
        context.fillEllipse(in: dotRect)
        context.setStrokeColor(UIColor.black.cgColor)
        context.setLineWidth(2)
        context.strokeEllipse(in: dotRect.insetBy(dx: 1, dy: 1))

        // 中：標題／字幕／進度條
        let rightColumnWidth: CGFloat = 92
        let middleX = iconRect.maxX + 12
        let middleWidth = max(0, content.maxX - rightColumnWidth - middleX)
        NSAttributedString(string: overlay.title, attributes: attributes(font: titleFont, color: .white))
            .draw(with: CGRect(x: middleX, y: content.minY, width: middleWidth, height: 18),
                  options: [.usesLineFragmentOrigin], context: nil)
        // 字幕如果太長，原本是用 NSAttributedString 的自動截斷，後面看不到的字
        // 直接被「...」吃掉；改成跑馬燈：量出文字實際寬度，比欄位寬的話就照
        // 時間推算目前捲到哪裡，用 clip 把超出欄位的部分裁掉，讓文字慢慢往左捲，
        // 捲完停頓一下再重頭開始，整段內容都看得到。
        let subtitleRect = CGRect(x: middleX, y: content.minY + 20, width: middleWidth, height: 16)
        let subtitleString = NSAttributedString(string: overlay.subtitle, attributes: attributes(font: subtitleFont, color: subtitleColor))
        drawMarqueeIfNeeded(subtitleString, in: subtitleRect, context: context)

        if let progress = overlay.progress, middleWidth > 0 {
            let barRect = CGRect(x: middleX, y: content.minY + 42, width: middleWidth, height: 4)
            progressTrackColor.setFill()
            UIBezierPath(roundedRect: barRect, cornerRadius: 2).fill()
            let fillWidth = max(4, barRect.width * CGFloat(max(0, min(1, progress))))
            accent.setFill()
            UIBezierPath(roundedRect: CGRect(x: barRect.minX, y: barRect.minY, width: fillWidth, height: barRect.height),
                         cornerRadius: 2).fill()
        }

        // 右：大字時速
        NSAttributedString(string: overlay.speedText, attributes: attributes(font: speedFont, color: accent))
            .draw(with: CGRect(x: content.maxX - rightColumnWidth, y: content.minY, width: rightColumnWidth, height: 26),
                  options: [.usesLineFragmentOrigin], context: nil)
    }

    /// 文字沒超過欄位寬度就照原本方式畫一次；超過的話改成跑馬燈：
    /// 停頓一下 → 往左捲到底 → 跳回開頭再停頓，循環播放。
    /// 用 `CACurrentMediaTime()`（跟畫面更新用的是同一種單調時鐘）直接算目前
    /// 捲到哪個位置，不需要額外存狀態，每一幀自己重新算一次就好。
    private static func drawMarqueeIfNeeded(_ text: NSAttributedString, in rect: CGRect, context: CGContext) {
        let textWidth = text.size().width
        guard textWidth > rect.width, rect.width > 0 else {
            text.draw(with: rect, options: [.usesLineFragmentOrigin], context: nil)
            return
        }
        let speed: CGFloat = 26          // 每秒捲動幾個點
        let pause: TimeInterval = 1.2    // 開頭／結尾各停頓幾秒
        let scrollDistance = textWidth - rect.width + 4
        let scrollDuration = TimeInterval(scrollDistance / speed)
        let cycle = pause * 2 + scrollDuration
        let t = CACurrentMediaTime().truncatingRemainder(dividingBy: cycle)
        let offset: CGFloat
        if t < pause {
            offset = 0
        } else if t < pause + scrollDuration {
            offset = CGFloat((t - pause) / scrollDuration) * scrollDistance
        } else {
            offset = scrollDistance
        }
        context.saveGState()
        context.clip(to: rect)
        text.draw(with: CGRect(x: rect.minX - offset, y: rect.minY, width: textWidth, height: rect.height),
                  options: [.usesLineFragmentOrigin], context: nil)
        context.restoreGState()
    }
}
