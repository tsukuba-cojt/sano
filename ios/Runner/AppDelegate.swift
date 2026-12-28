import CoreLocation
import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  /// BLE エンジン。状態復元（willRestoreState）が働くよう、Flutter エンジンより先に
  /// didFinishLaunching 内で生成する。
  private(set) var bleEngine: BleEngine?
  private var bleBridge: BleBridge?

  /// iOS がアプリを終了させたあと、Bluetooth の出来事でバックグラウンド起動されたときに
  /// 動かす画面なしの Flutter エンジン。このときはシーンがつながらず暗黙のエンジンが作られない
  /// ため、これが無いと Dart（すれ違いの同期）が動かず、メッセージが中継されない。
  /// 利用者が開いて画面のエンジンができたら止める（同じ保存ファイルを 2 つで触らない）。
  private var backgroundEngine: FlutterEngine?

  /// 近くの Android や、アプリを開いている iPhone が出す iBeacon で、終了したアプリを起こし直す
  /// （「アプリを 閉じても 受け取る」）。あわせて「画面を 消していても 探す」（位置情報で背面に
  /// 起きたまま、iBeacon の測距つき）も受け持つ。位置情報の「常に」が許可されているときだけ働く。
  /// 起動のたびに作らないと領域の出来事を受け取れない。
  let beaconWake = BeaconWake()
  private var wakeTask: UIBackgroundTaskIdentifier = .invalid

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    // 復元起動で渡される識別子はログ用。マネージャ自体は常に固定の識別子
    // （jp.kairanban.central / jp.kairanban.peripheral）で初期化する。
    let restoredCentrals = launchOptions?[.bluetoothCentrals] as? [String] ?? []
    let restoredPeripherals = launchOptions?[.bluetoothPeripherals] as? [String] ?? []
    bleEngine = BleEngine(
      restoredCentralIdentifiers: restoredCentrals,
      restoredPeripheralIdentifiers: restoredPeripherals)
    let result = super.application(application, didFinishLaunchingWithOptions: launchOptions)
    let launchedForBluetooth = !restoredCentrals.isEmpty || !restoredPeripherals.isEmpty
    let launchedForLocation = launchOptions?[.location] != nil
    if (launchedForBluetooth || launchedForLocation) && application.applicationState == .background {
      startBackgroundEngine()
    }
    beaconWake.onWake = { [weak self] in self?.wokenByBeacon() }
    // 「画面を 消していても 探す」は、通信が動いていて長持ちでないときだけ。
    beaconWake.onKeepAliveChanged = { [weak self] alive in self?.bleEngine?.setBackgroundAlive(alive) }
    beaconWake.onBeaconsRanged = { [weak self] count in self?.bleEngine?.noteBeaconsInRange(count) }
    bleEngine?.setRunStateHandler { [weak self] running, lowPower in
      DispatchQueue.main.async {
        self?.beaconWake.setBleState(running: running, lowPower: lowPower)
      }
    }
    return result
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    stopBackgroundEngine()
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    guard let engine = bleEngine,
      let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "jp.kairanban.BleBridge")
    else { return }
    bleBridge = BleBridge(messenger: registrar.messenger(), engine: engine)
  }

  /// 画面なしのエンジンで main() を動かし、BLE ブリッジをつなぐ。
  private func startBackgroundEngine() {
    guard backgroundEngine == nil, let ble = bleEngine else { return }
    let engine = FlutterEngine(name: "jp.kairanban.background", project: nil, allowHeadlessExecution: true)
    guard engine.run() else { return }
    GeneratedPluginRegistrant.register(with: engine)
    bleBridge = BleBridge(messenger: engine.binaryMessenger, engine: ble)
    backgroundEngine = engine
  }

  /// iBeacon の領域に入った。画面のエンジンも画面なしのエンジンも無ければ（終了していた）、
  /// 画面なしのエンジンで Dart を動かし、すれ違いの交換を始める。起動と最初の交換の間だけ
  /// 背面の実行時間をもらう（その後は Bluetooth の出来事で起こされる）。
  private func wokenByBeacon() {
    let application = UIApplication.shared
    guard application.applicationState == .background else { return }
    if bleBridge == nil {
      startBackgroundEngine()
    }
    guard wakeTask == .invalid else { return }
    wakeTask = application.beginBackgroundTask(withName: "jp.kairanban.beacon") { [weak self] in
      self?.endWakeTask()
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 25) { [weak self] in
      self?.endWakeTask()
    }
  }

  private func endWakeTask() {
    guard wakeTask != .invalid else { return }
    UIApplication.shared.endBackgroundTask(wakeTask)
    wakeTask = .invalid
  }

  private func stopBackgroundEngine() {
    guard let engine = backgroundEngine else { return }
    bleBridge = nil
    engine.destroyContext()
    backgroundEngine = nil
  }
}

/// 回覧板の iBeacon（docs/02_protocol.md §1）の領域を見張る。あわせて「画面を 消していても 探す」を受け持つ。
///
/// **起こし直し**: iOS は、利用者が上に払って終了したアプリを Bluetooth の出来事では起こさないが、
/// 領域の監視（位置情報の「常に」）では起こし直す。Android の端末は iBeacon を常に出し、アプリを
/// 開いている iPhone も前面のあいだ時分割で出すので、近づくとこのアプリが起動し、画面なしの
/// エンジンで交換する。電池への影響は小さい（OS が見張るので、アプリは起きていない）。
///
/// **起きたまま探す**（docs/03_architecture.md §4）: iPhone の背面の広告は overflow 領域に入り、
/// 背面のスキャンは、画面が点いていて（ロック中でもよい）、かつ iBeacon の測距が動いているときしか
/// それを知らせない（Herald・D. G. Young の実測）。そこで、位置情報の背面更新（いちばん粗い 3 km、
/// 移動を知らせない）でアプリを止めずに置き、測距を続ける。こうすると、どちらも アプリを 開いて
/// いない iPhone どうしでも、片方の画面が点いた（通知・時計を見る）ときに見つけて交換できる。
/// 位置は使わない（受け取って捨てる）。電池を多く使うので、利用者が選んだときだけ、通信が動いていて
/// 長持ちでないときだけ動かす。大きく移動したとき（基地局が変わったとき）の起こし直しも併せて頼む。
final class BeaconWake: NSObject, CLLocationManagerDelegate {
  static let uuid = UUID(uuidString: "D6F98894-6EFB-4826-8E17-F7DD7152327A")!

  /// 「画面を 消していても 探す」を利用者が選んでいるか（Dart の設定を写す。既定は選ぶ）。
  /// 画面なしで起こされたとき、Dart より先に使えるよう保存しておく。
  private static let searchPreferredKey = "jp.kairanban.backgroundSearch"

  private let manager = CLLocationManager()
  private var pending: [(String) -> Void] = []

  /// 領域に入った（または画面を点けたときに中にいた）。
  var onWake: (() -> Void)?

  /// 起きたまま探すのを始めた / やめた。
  var onKeepAliveChanged: ((Bool) -> Void)?

  /// 測距で見えた iBeacon の台数。
  var onBeaconsRanged: ((Int) -> Void)?

  /// いま起きたまま探しているか。
  private(set) var keepingAlive = false
  private var bleRunning = false
  private var bleLowPower = false
  private var lastRangedCount = -1

  private lazy var beaconConstraint = CLBeaconIdentityConstraint(uuid: BeaconWake.uuid)

  override init() {
    super.init()
    manager.delegate = self
    startMonitoringIfAllowed()
  }

  /// 「画面を 消していても 探す」を利用者が選んでいるか。
  var searchPreferred: Bool {
    UserDefaults.standard.object(forKey: BeaconWake.searchPreferredKey) as? Bool ?? true
  }

  /// Dart の設定から。
  func setSearchPreferred(_ value: Bool) {
    UserDefaults.standard.set(value, forKey: BeaconWake.searchPreferredKey)
    updateKeepAlive()
  }

  /// BleEngine の動作中・長持ちが変わった（メインスレッドで呼ぶ）。
  func setBleState(running: Bool, lowPower: Bool) {
    bleRunning = running
    bleLowPower = lowPower
    updateKeepAlive()
  }

  /// Info.plist の UIBackgroundModes に location が無いと allowsBackgroundLocationUpdates で落ちる。
  private static let hasLocationBackgroundMode: Bool = {
    let modes = Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String] ?? []
    return modes.contains("location")
  }()

  /// 起きたまま探すかを決め直す。「常に」・利用者が選んだ・通信中・長持ちでない、のすべてが要る。
  private func updateKeepAlive() {
    let want = searchPreferred && bleRunning && !bleLowPower
      && manager.authorizationStatus == .authorizedAlways
      && BeaconWake.hasLocationBackgroundMode
      && CLLocationManager.isRangingAvailable()
    if want && !keepingAlive {
      manager.allowsBackgroundLocationUpdates = true
      manager.pausesLocationUpdatesAutomatically = false
      // 位置は使わない。いちばん粗い精度（GPS を使わない）で、移動しても知らせない。
      manager.desiredAccuracy = kCLLocationAccuracyThreeKilometers
      manager.distanceFilter = CLLocationDistanceMax
      manager.showsBackgroundLocationIndicator = false
      manager.startUpdatingLocation()
      manager.startRangingBeacons(satisfying: beaconConstraint)
      if CLLocationManager.significantLocationChangeMonitoringAvailable() {
        // OS に終了させられても、大きく移動したら起こし直してもらう
        manager.startMonitoringSignificantLocationChanges()
      }
      keepingAlive = true
      lastRangedCount = -1
      onKeepAliveChanged?(true)
    } else if !want && keepingAlive {
      manager.stopRangingBeacons(satisfying: beaconConstraint)
      manager.stopUpdatingLocation()
      manager.stopMonitoringSignificantLocationChanges()
      manager.allowsBackgroundLocationUpdates = false
      keepingAlive = false
      onKeepAliveChanged?(false)
    }
  }

  /// "always"（働く）/ "whenInUse"（「常に」が要る）/ "denied" / "notDetermined" / "unavailable"
  var status: String {
    guard CLLocationManager.isMonitoringAvailable(for: CLBeaconRegion.self) else { return "unavailable" }
    switch manager.authorizationStatus {
    case .authorizedAlways: return "always"
    case .authorizedWhenInUse: return "whenInUse"
    case .denied, .restricted: return "denied"
    default: return "notDetermined"
    }
  }

  /// 「常に」の許可を求める。まだ聞いていなければ OS が聞き、終わったら状態を返す。
  /// 「使用中のみ」から「常に」へは、OS が一度だけ聞く（断られていれば設定を開く必要がある）。
  func requestAlways(_ completion: @escaping (String) -> Void) {
    switch manager.authorizationStatus {
    case .notDetermined, .authorizedWhenInUse:
      pending.append(completion)
      manager.requestAlwaysAuthorization()
      // 「使用中のみ」から変わらない（もう聞けない）場合に備えて待ちすぎない。
      DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in self?.flush() }
    default:
      completion(status)
    }
  }

  private func flush() {
    let callbacks = pending
    pending.removeAll()
    callbacks.forEach { $0(status) }
  }

  private func startMonitoringIfAllowed() {
    guard manager.authorizationStatus == .authorizedAlways,
      CLLocationManager.isMonitoringAvailable(for: CLBeaconRegion.self)
    else { return }
    let region = CLBeaconRegion(uuid: BeaconWake.uuid, identifier: "jp.kairanban.beacon")
    region.notifyOnEntry = true
    region.notifyOnExit = true
    region.notifyEntryStateOnDisplay = true
    manager.startMonitoring(for: region)
  }

  func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
    startMonitoringIfAllowed()
    updateKeepAlive()
    if manager.authorizationStatus != .notDetermined {
      flush()
    }
  }

  func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
    // 位置は使わない（背面で起きたままでいるためだけに受け取る）。記録も送信もしない。
  }

  func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
    // 位置が取れなくても（圏外・機内モード）起きたままでいられる。止めずに続ける。
  }

  func locationManager(
    _ manager: CLLocationManager, didRange beacons: [CLBeacon],
    satisfying beaconConstraint: CLBeaconIdentityConstraint
  ) {
    guard beacons.count != lastRangedCount else { return }
    lastRangedCount = beacons.count
    onBeaconsRanged?(beacons.count)
  }

  func locationManager(
    _ manager: CLLocationManager, didFailRangingFor beaconConstraint: CLBeaconIdentityConstraint,
    error: Error
  ) {
    onBeaconsRanged?(0)
  }

  func locationManager(_ manager: CLLocationManager, didDetermineState state: CLRegionState, for region: CLRegion) {
    if state == .inside {
      onWake?()
    }
  }

  func locationManager(_ manager: CLLocationManager, didEnterRegion region: CLRegion) {
    onWake?()
  }
}
