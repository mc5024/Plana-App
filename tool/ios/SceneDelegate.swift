import Accelerate
import BackgroundTasks
import CoreML
import Flutter
import ImageIO
import MobileCoreServices
import UIKit
import UniformTypeIdentifiers

class SceneDelegate: FlutterSceneDelegate, UIDropInteractionDelegate {
  private var dropChannel: FlutterMethodChannel?
  private var imageDropInteraction: UIDropInteraction?
  private var cloudFolderBridge: CloudFolderBridge?
  private var documentExportBridge: DocumentExportBridge?
  private var backgroundTaskBridge: BackgroundTaskBridge?
  private var censorModelBridge: CensorModelBridge?
  private var upscaleModelBridge: UpscaleModelBridge?

  override func scene(
    _ scene: UIScene,
    willConnectTo session: UISceneSession,
    options connectionOptions: UIScene.ConnectionOptions
  ) {
    super.scene(scene, willConnectTo: session, options: connectionOptions)
    installPlatformBridges()
    // Storyboard 的根控制器可能在 willConnect 返回后才完成挂载。
    DispatchQueue.main.async { [weak self] in
      self?.installPlatformBridges()
    }
  }

  override func sceneDidBecomeActive(_ scene: UIScene) {
    super.sceneDidBecomeActive(scene)
    installPlatformBridges()
  }

  private func installPlatformBridges() {
    installImageDropInteraction()
    installCloudFolderBridge()
    installDocumentExportBridge()
    installBackgroundTaskBridge()
    installCensorModelBridge()
    installUpscaleModelBridge()
  }

  private func installCloudFolderBridge() {
    guard cloudFolderBridge == nil,
          let controller = window?.rootViewController as? FlutterViewController
    else { return }
    cloudFolderBridge = CloudFolderBridge(controller: controller)
  }

  private func installDocumentExportBridge() {
    guard documentExportBridge == nil,
          let controller = window?.rootViewController as? FlutterViewController
    else { return }
    documentExportBridge = DocumentExportBridge(controller: controller)
  }

  private func installBackgroundTaskBridge() {
    guard backgroundTaskBridge == nil,
          let controller = window?.rootViewController as? FlutterViewController
    else { return }
    backgroundTaskBridge = BackgroundTaskBridge(messenger: controller.binaryMessenger)
  }

  private func installCensorModelBridge() {
    guard censorModelBridge == nil,
          let controller = window?.rootViewController as? FlutterViewController
    else { return }
    censorModelBridge = CensorModelBridge(messenger: controller.binaryMessenger)
  }

  private func installUpscaleModelBridge() {
    guard upscaleModelBridge == nil,
          let controller = window?.rootViewController as? FlutterViewController
    else { return }
    upscaleModelBridge = UpscaleModelBridge(messenger: controller.binaryMessenger)
  }

  private func installImageDropInteraction() {
    guard imageDropInteraction == nil,
          let controller = window?.rootViewController as? FlutterViewController
    else { return }

    dropChannel = FlutterMethodChannel(
      name: "plana/drop_import",
      binaryMessenger: controller.binaryMessenger
    )
    let interaction = UIDropInteraction(delegate: self)
    controller.view.addInteraction(interaction)
    imageDropInteraction = interaction
  }

  func dropInteraction(
    _ interaction: UIDropInteraction,
    canHandle session: UIDropSession
  ) -> Bool {
    sessionContainsImage(session)
  }

  func dropInteraction(
    _ interaction: UIDropInteraction,
    sessionDidEnter session: UIDropSession
  ) {
    sendDropState("hover")
  }

  func dropInteraction(
    _ interaction: UIDropInteraction,
    sessionDidExit session: UIDropSession
  ) {
    sendDropState("idle")
  }

  func dropInteraction(
    _ interaction: UIDropInteraction,
    sessionDidEnd session: UIDropSession
  ) {
    sendDropState("idle")
  }

  func dropInteraction(
    _ interaction: UIDropInteraction,
    sessionDidUpdate session: UIDropSession
  ) -> UIDropProposal {
    UIDropProposal(operation: sessionContainsImage(session) ? .copy : .forbidden)
  }

  func dropInteraction(
    _ interaction: UIDropInteraction,
    performDrop session: UIDropSession
  ) {
    guard let provider = session.items
      .map(\.itemProvider)
      .first(where: { imageTypeIdentifier(for: $0) != nil }),
      let typeIdentifier = imageTypeIdentifier(for: provider)
    else {
      sendDropState("idle")
      return
    }

    sendDropState("loading")
    provider.loadDataRepresentation(forTypeIdentifier: typeIdentifier) {
      [weak self] data, _ in
      guard let self else { return }
      guard let data, !data.isEmpty else {
        DispatchQueue.main.async { self.sendDropState("idle") }
        return
      }
      let name = self.fileName(for: provider, typeIdentifier: typeIdentifier)
      DispatchQueue.main.async {
        self.dropChannel?.invokeMethod(
          "importImage",
          arguments: [
            "bytes": FlutterStandardTypedData(bytes: data),
            "name": name,
          ]
        )
      }
    }
  }

  private func sessionContainsImage(_ session: UIDropSession) -> Bool {
    session.hasItemsConforming(toTypeIdentifiers: [kUTTypeImage as String])
  }

  private func imageTypeIdentifier(for provider: NSItemProvider) -> String? {
    let preferred = ["public.png", "public.jpeg", "public.heic", "public.webp"]
    if let type = preferred.first(where: {
      provider.hasItemConformingToTypeIdentifier($0)
    }) {
      return type
    }
    return provider.registeredTypeIdentifiers.first(where: {
      UTTypeConformsTo($0 as CFString, kUTTypeImage)
    })
  }

  private func sendDropState(_ state: String) {
    dropChannel?.invokeMethod("dropState", arguments: state)
  }

  private func fileName(
    for provider: NSItemProvider,
    typeIdentifier: String
  ) -> String {
    let ext = UTTypeCopyPreferredTagWithClass(
      typeIdentifier as CFString,
      kUTTagClassFilenameExtension
    )?.takeRetainedValue() as String?
    let suggested = provider.suggestedName?.trimmingCharacters(
      in: .whitespacesAndNewlines
    )

    if let suggested, !suggested.isEmpty {
      if URL(fileURLWithPath: suggested).pathExtension.isEmpty, let ext {
        return "\(suggested).\(ext)"
      }
      return suggested
    }
    return "dropped_image.\(ext ?? "png")"
  }
}

/// iCloud 同步文件夹。用户在系统「文件」里选一个文件夹(通常在 iCloud Drive),
/// 这里存它的书签并代做读写,同步逻辑全在 Dart 侧(lib/features/cloud_sync)。
///
/// **为什么不是 CloudKit**:重签用的描述文件里 iCloud 容器列表是空的,带
/// iCloud entitlement 的包装上去直接起不来。用户选中的文件夹授权不需要任何
/// entitlement,iCloud Drive 负责真正的上传与多设备分发。
///
/// 和 Flutter 文件 API 的分工:所有读写走 NSFileCoordinator,iCloud Drive 才能
/// 感知到变动;读只读已下载的文件,占位文件由 `download` 请求系统后台拉取,
/// 不在这里阻塞等待 —— 离线时协调读会一直挂着,串行队列就全堵死了。
final class CloudFolderBridge: NSObject, UIDocumentPickerDelegate {
  private static let bookmarkKey = "plana.cloudFolder.bookmark"

  private let channel: FlutterMethodChannel
  private weak var controller: UIViewController?
  private let queue = DispatchQueue(label: "plana.cloud_folder", qos: .utility)
  private var folder: URL?
  private var accessing = false
  private var pendingPick: FlutterResult?
  private var activePicker: UIDocumentPickerViewController?

  init(controller: FlutterViewController) {
    channel = FlutterMethodChannel(
      name: "plana/cloud_folder",
      binaryMessenger: controller.binaryMessenger
    )
    self.controller = controller
    super.init()
    channel.setMethodCallHandler { [weak self] call, result in
      self?.handle(call, result: result)
    }
  }

  private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any]
    switch call.method {
    case "status":
      result(statusPayload())
    case "pick":
      pick(result)
    case "clear":
      UserDefaults.standard.removeObject(forKey: Self.bookmarkKey)
      releaseFolder()
      result(nil)
    case "list":
      perform(result) { folder in try Self.list(in: folder) }
    case "read":
      guard let name = args?["name"] as? String else {
        return result(FlutterError(code: "args", message: "缺少文件名", details: nil))
      }
      perform(result) { folder in
        try FlutterStandardTypedData(bytes: Self.read(name, in: folder))
      }
    case "write":
      guard let name = args?["name"] as? String,
            let bytes = args?["bytes"] as? FlutterStandardTypedData
      else {
        return result(FlutterError(code: "args", message: "缺少文件名或内容", details: nil))
      }
      perform(result) { folder in
        try Self.write(name, data: bytes.data, in: folder)
        return nil
      }
    case "download":
      let names = args?["names"] as? [String] ?? []
      perform(result) { folder in
        for name in names {
          if let url = try? Self.child(name, of: folder) {
            try? FileManager.default.startDownloadingUbiquitousItem(at: url)
          }
        }
        return nil
      }
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  // MARK: 书签

  private func statusPayload() -> [String: Any] {
    guard let folder = resolvedFolder() else {
      let configured = UserDefaults.standard.data(forKey: Self.bookmarkKey) != nil
      return ["configured": configured, "available": false]
    }
    let reachable = (try? folder.checkResourceIsReachable()) == true
    return [
      "configured": true,
      "available": reachable,
      "name": folder.lastPathComponent,
    ]
  }

  private func resolvedFolder() -> URL? {
    if let folder { return folder }
    guard let data = UserDefaults.standard.data(forKey: Self.bookmarkKey) else {
      return nil
    }
    var stale = false
    guard let url = try? URL(
      resolvingBookmarkData: data,
      bookmarkDataIsStale: &stale
    ) else { return nil }
    accessing = url.startAccessingSecurityScopedResource()
    if stale, let fresh = try? url.bookmarkData(
      options: .minimalBookmark,
      includingResourceValuesForKeys: nil,
      relativeTo: nil
    ) {
      UserDefaults.standard.set(fresh, forKey: Self.bookmarkKey)
    }
    folder = url
    return url
  }

  private func releaseFolder() {
    if accessing { folder?.stopAccessingSecurityScopedResource() }
    folder = nil
    accessing = false
  }

  private func pick(_ result: @escaping FlutterResult) {
    if pendingPick != nil {
      if activePicker?.presentingViewController != nil {
        return result(FlutterError(code: "busy", message: "文件夹选择器已打开", details: nil))
      }
      // 面板下滑关掉时不一定回调 wasCancelled;旧请求不清掉,之后每次点都只会报「已打开」
      finishPick(nil)
    }
    guard let presenter = topPresenter() else {
      return result(FlutterError(code: "no_window", message: "界面还没准备好，请稍后再试", details: nil))
    }
    let picker = UIDocumentPickerViewController(
      forOpeningContentTypes: [.folder],
      asCopy: false
    )
    picker.delegate = self
    picker.allowsMultipleSelection = false
    pendingPick = result
    activePicker = picker
    presenter.present(picker, animated: true)
    // UIKit 拒绝弹出(上一个弹窗正在收起、界面不在窗口里)时只在控制台打一行警告,
    // 不兜底就是「点了没反应」,Dart 那边的 await 也永远等不到结果。
    DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
      guard let self, self.activePicker === picker,
            picker.presentingViewController == nil
      else { return }
      self.finishPick(FlutterError(code: "present", message: "文件夹选择器没能弹出来，请再点一次", details: nil))
    }
  }

  private func topPresenter() -> UIViewController? {
    guard var top = controller, top.viewIfLoaded?.window != nil else { return nil }
    while let next = top.presentedViewController, !next.isBeingDismissed { top = next }
    return top
  }

  private func finishPick(_ value: Any?) {
    let result = pendingPick
    pendingPick = nil
    activePicker = nil
    result?(value)
  }

  func documentPicker(
    _ controller: UIDocumentPickerViewController,
    didPickDocumentsAt urls: [URL]
  ) {
    guard pendingPick != nil else { return }
    guard let url = urls.first else { return finishPick(nil) }
    let started = url.startAccessingSecurityScopedResource()
    do {
      let data = try url.bookmarkData(
        options: .minimalBookmark,
        includingResourceValuesForKeys: nil,
        relativeTo: nil
      )
      releaseFolder()
      UserDefaults.standard.set(data, forKey: Self.bookmarkKey)
      folder = url
      accessing = started
      finishPick(statusPayload())
    } catch {
      if started { url.stopAccessingSecurityScopedResource() }
      finishPick(FlutterError(
        code: "bookmark",
        message: "无法记住这个文件夹：\(error.localizedDescription)",
        details: nil
      ))
    }
  }

  func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
    finishPick(nil)
  }

  // MARK: 文件操作(后台串行队列)

  private func perform(
    _ result: @escaping FlutterResult,
    _ job: @escaping (URL) throws -> Any?
  ) {
    guard let folder = resolvedFolder() else {
      return result(FlutterError(code: "no_folder", message: "还没有选择同步文件夹", details: nil))
    }
    queue.async {
      let reply: Any?
      do {
        reply = try job(folder)
      } catch {
        reply = FlutterError(code: "io", message: error.localizedDescription, details: nil)
      }
      DispatchQueue.main.async { result(reply) }
    }
  }

  private static func child(_ name: String, of folder: URL) throws -> URL {
    guard !name.isEmpty, !name.hasPrefix("."), !name.contains("/") else {
      throw CocoaError(.fileNoSuchFile)
    }
    return folder.appendingPathComponent(name, isDirectory: false)
  }

  private static func coordinate(
    _ body: (NSFileCoordinator, inout NSError?) -> Void
  ) throws {
    var error: NSError?
    body(NSFileCoordinator(filePresenter: nil), &error)
    if let error { throw error }
  }

  private static func list(in folder: URL) throws -> [[String: Any]] {
    let keys: [URLResourceKey] = [
      .isRegularFileKey,
      .fileSizeKey,
      .contentModificationDateKey,
      .ubiquitousItemDownloadingStatusKey,
    ]
    var out: [[String: Any]] = []
    var thrown: Error?
    try coordinate { coordinator, error in
      coordinator.coordinate(
        readingItemAt: folder,
        options: .immediatelyAvailableMetadataOnly,
        error: &error
      ) { dir in
        do {
          // 不跳过隐藏文件:iCloud 的未下载占位就是 `.名字.icloud`。
          let urls = try FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: keys,
            options: []
          )
          for url in urls {
            var name = url.lastPathComponent
            var placeholder = false
            if name.hasPrefix("."), name.hasSuffix(".icloud") {
              name = String(name.dropFirst().dropLast(".icloud".count))
              placeholder = true
            } else if name.hasPrefix(".") {
              continue
            }
            let values = try? url.resourceValues(forKeys: Set(keys))
            if values?.isRegularFile == false { continue }
            let status = values?.ubiquitousItemDownloadingStatus
            let downloaded = !placeholder && status != .notDownloaded
            let modified = values?.contentModificationDate?.timeIntervalSince1970 ?? 0
            out.append([
              "name": name,
              "size": placeholder ? 0 : (values?.fileSize ?? 0),
              "modified": Int64(modified * 1000),
              "downloaded": downloaded,
            ])
          }
        } catch {
          thrown = error
        }
      }
    }
    if let thrown { throw thrown }
    return out
  }

  private static func read(_ name: String, in folder: URL) throws -> Data {
    let target = try child(name, of: folder)
    var data: Data?
    var thrown: Error?
    try coordinate { coordinator, error in
      coordinator.coordinate(readingItemAt: target, options: [], error: &error) { url in
        do { data = try Data(contentsOf: url) } catch { thrown = error }
      }
    }
    if let thrown { throw thrown }
    guard let data else { throw CocoaError(.fileReadUnknown) }
    return data
  }

  private static func write(_ name: String, data: Data, in folder: URL) throws {
    let target = try child(name, of: folder)
    var thrown: Error?
    try coordinate { coordinator, error in
      coordinator.coordinate(
        writingItemAt: target,
        options: .forReplacing,
        error: &error
      ) { url in
        do { try data.write(to: url, options: .atomic) } catch { thrown = error }
      }
    }
    if let thrown { throw thrown }
  }
}

/// 当前最上层、能再弹一层的控制器;界面还不在窗口里时为 nil。
private func topPresenter(from root: UIViewController?) -> UIViewController? {
  guard var top = root, top.viewIfLoaded?.window != nil else { return nil }
  while let next = top.presentedViewController, !next.isBeingDismissed { top = next }
  return top
}

/// 把磁盘上的文件经系统「存储到文件」面板导出(Dart 侧 `saveFileAs`)。
///
/// **只收路径**:file_picker 的 saveFile 在 iOS 上要整份字节过通道,还会先在
/// App 的 Documents 里落一份、事后不删 —— 几百 MB 的图库包内存翻倍,
/// 每导出一次磁盘就多占一份,用户在「文件」里还看不到、删不掉。
/// 这里交给系统直接从路径拷到用户挑的位置(asCopy),不经 Dart 堆。
final class DocumentExportBridge: NSObject, UIDocumentPickerDelegate,
  UIAdaptivePresentationControllerDelegate
{
  private let channel: FlutterMethodChannel
  private weak var controller: UIViewController?
  private var pending: FlutterResult?
  private var activePicker: UIDocumentPickerViewController?
  /// 为了让面板显示想要的文件名临时建的硬链接,导出结束(含取消)就删。
  private var staged: URL?

  init(controller: FlutterViewController) {
    channel = FlutterMethodChannel(
      name: "plana/document",
      binaryMessenger: controller.binaryMessenger
    )
    self.controller = controller
    super.init()
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self else { return result(FlutterMethodNotImplemented) }
      switch call.method {
      case "saveAs":
        let args = call.arguments as? [String: Any]
        guard let path = args?["path"] as? String,
              let name = args?["name"] as? String
        else {
          return result(FlutterError(code: "args", message: "缺少路径或文件名", details: nil))
        }
        self.saveAs(path: path, name: name, result: result)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  private func saveAs(path: String, name: String, result: @escaping FlutterResult) {
    if pending != nil {
      if activePicker?.presentingViewController != nil {
        return result(FlutterError(code: "busy", message: "保存面板已打开", details: nil))
      }
      // 面板被下滑关掉又没回调时,旧请求留着会让之后每次都报「已打开」
      finish(nil)
    }
    guard let presenter = topPresenter(from: controller) else {
      return result(FlutterError(code: "no_window", message: "界面还没准备好，请稍后再试", details: nil))
    }
    let url: URL
    do {
      url = try stage(URL(fileURLWithPath: path), as: name)
    } catch {
      return result(FlutterError(code: "io", message: error.localizedDescription, details: nil))
    }
    let picker = UIDocumentPickerViewController(forExporting: [url], asCopy: true)
    picker.delegate = self
    picker.presentationController?.delegate = self
    pending = result
    activePicker = picker
    presenter.present(picker, animated: true)
    // 同 CloudFolderBridge.pick:UIKit 拒绝弹出时只打一行警告,Dart 那边会永远等下去
    DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
      guard let self, self.activePicker === picker,
            picker.presentingViewController == nil
      else { return }
      self.finish(FlutterError(code: "present", message: "保存面板没能弹出来，请再试一次", details: nil))
    }
  }

  /// 面板里显示的文件名取自 URL 的最后一段。源文件名不对时在临时目录建个
  /// 同盘硬链接改名(不多占空间),建不了才整份拷贝。
  private func stage(_ source: URL, as name: String) throws -> URL {
    let clean = (name as NSString).lastPathComponent
    if clean.isEmpty || source.lastPathComponent == clean { return source }
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent("plana_export", isDirectory: true)
    try? fm.removeItem(at: dir)
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    let target = dir.appendingPathComponent(clean, isDirectory: false)
    do {
      try fm.linkItem(at: source, to: target)
    } catch {
      try fm.copyItem(at: source, to: target)
    }
    staged = target
    return target
  }

  private func finish(_ value: Any?) {
    let result = pending
    pending = nil
    activePicker = nil
    if let staged { try? FileManager.default.removeItem(at: staged) }
    staged = nil
    result?(value)
  }

  func documentPicker(
    _ controller: UIDocumentPickerViewController,
    didPickDocumentsAt urls: [URL]
  ) {
    guard controller === activePicker else { return }
    finish(urls.first?.path)
  }

  func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
    guard controller === activePicker else { return }
    finish(nil)
  }

  func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
    guard presentationController.presentedViewController === activePicker else { return }
    finish(nil)
  }
}

/// 后台收尾时间(Dart 侧 `BackgroundTask`)与持续处理任务(Dart 侧 `ContinuedWork`)。
///
/// **收尾**:切走 App 后系统几秒内就挂起进程,在途的出图流 / WebSocket 当场断掉。
/// 每条在跑的任务各申请一段(begin 返回编号,end 交还),系统给的时间用完前由
/// expirationHandler 自动交还 —— 不交还的话系统会直接杀掉进程。
///
/// **持续处理**(iOS 26+,见 [ContinuedProcessing]):用户点了开始的一串活(循环、
/// 队列、AI 连出、本地超分)切到后台也接着跑,系统在锁屏 / 灵动岛上显示进度。
/// continuedBegin 返回编号(系统不给返回 nil,Dart 侧退回收尾那一套),
/// continuedUpdate 报进度,continuedEnd 收尾;系统叫停(用户在系统界面点了停止,
/// 或资源吃紧)时回调 Dart 的 continuedExpired。
final class BackgroundTaskBridge {
  private let channel: FlutterMethodChannel
  private var tasks: [Int: UIBackgroundTaskIdentifier] = [:]
  private var nextId = 1
  /// iOS 26 才有的 [ContinuedProcessing];旧系统上一直是 nil。
  private var continued: AnyObject?

  init(messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(name: "plana/background_task", binaryMessenger: messenger)
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self else { return result(FlutterMethodNotImplemented) }
      switch call.method {
      case "begin":
        result(self.begin(name: call.arguments as? String ?? "plana"))
      case "end":
        if let id = call.arguments as? Int { self.end(id) }
        result(nil)
      case "continuedSupported":
        result(self.continuedProcessing() != nil)
      case "continuedBegin":
        let args = call.arguments as? [String: Any] ?? [:]
        result(
          self.continuedProcessing()?.begin(
            title: args["title"] as? String ?? "Plana",
            subtitle: args["subtitle"] as? String ?? ""))
      case "continuedUpdate":
        if let args = call.arguments as? [String: Any], let id = args["id"] as? Int {
          self.continuedProcessing()?.update(
            id,
            completed: Int64(args["completed"] as? Int ?? 0),
            total: Int64(args["total"] as? Int ?? 0),
            title: args["title"] as? String,
            subtitle: args["subtitle"] as? String)
        }
        result(nil)
      case "continuedEnd":
        if let args = call.arguments as? [String: Any], let id = args["id"] as? Int {
          self.continuedProcessing()?.end(id, success: args["success"] as? Bool ?? true)
        }
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  /// 申请不到(系统不给)返回 nil,Dart 侧当没申请。
  private func begin(name: String) -> Int? {
    let id = nextId
    nextId += 1
    let task = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
      // 时间到:必须在这里同步交还,否则系统按违规直接杀进程
      self?.end(id)
    }
    if task == .invalid { return nil }
    tasks[id] = task
    return id
  }

  private func end(_ id: Int) {
    guard let task = tasks.removeValue(forKey: id) else { return }
    UIApplication.shared.endBackgroundTask(task)
  }

  /// 系统支持、Info.plist 也登记了标识符时才有;否则 nil(旧系统、重签改了包名)。
  private func continuedProcessing() -> ContinuedProcessingHost? {
    #if compiler(>=6.2)
    if #available(iOS 26.0, *) {
      if let c = continued as? ContinuedProcessing { return c }
      guard let c = ContinuedProcessing(onExpired: { [weak self] id in
        self?.channel.invokeMethod("continuedExpired", arguments: id)
      }) else { return nil }
      continued = c
      return c
    }
    #endif
    return nil
  }
}

/// 持续处理任务的对外接口。单独拎出来是为了让旧 SDK / 旧系统上 [BackgroundTaskBridge]
/// 照样编得过 —— 真正的实现只在 iOS 26 SDK 下编译。
protocol ContinuedProcessingHost: AnyObject {
  func begin(title: String, subtitle: String) -> Int?
  func update(_ id: Int, completed: Int64, total: Int64, title: String?, subtitle: String?)
  func end(_ id: Int, success: Bool)
}

#if compiler(>=6.2)
/// iOS 26 的 BGContinuedProcessingTask:**用户点了开始**的活,切到后台也接着跑,
/// 系统用一条实时活动(锁屏 / 灵动岛)显示标题、副标题与进度,用户可以在那里停。
///
/// 和 BGProcessingTask 不同,它在前台提交、立刻开跑,处理器也不必在启动时注册:
/// 每次提交现注册一个新标识符(Info.plist 里登记的是通配的 `<包名>.continued.*`,
/// 同一个标识符注册两次系统会直接杀进程)。
///
/// 这里不做活本身 —— 活在 Dart 侧照常跑,这条任务只是「替它向系统担保」:
///  - 进度要一直报(系统按进度判断卡没卡住,不报的会被收回),由 Dart 每秒推一次;
///  - 提交策略用 `.fail`:系统一时排不上就当场失败,Dart 退回老办法,
///    不排队 —— 排队排到的时候活多半已经在前台跑完了;
///  - 系统叫停时(用户点停止 / 资源吃紧)立刻交还并告诉 Dart,由 Dart 决定怎么收手
///    (循环跑完这张就停,超分当场取消);
///  - 只要 CPU / 神经网络引擎和网络,不申请后台 GPU(那要额外的权限)。
///
/// 进程被用户从多任务里划掉时系统直接结束,不会有任何回调。
@available(iOS 26.0, *)
final class ContinuedProcessing: ContinuedProcessingHost {
  private final class Entry {
    var task: BGContinuedProcessingTask?
    var title: String
    var subtitle: String
    var completed: Int64 = 0
    var total: Int64 = 0
    /// 系统还没把任务交过来,Dart 就已经收尾了:交过来时直接结束。
    var endedEarly: Bool?

    init(title: String, subtitle: String) {
      self.title = title
      self.subtitle = subtitle
    }
  }

  private let prefix: String
  private let onExpired: (Int) -> Void
  private var entries: [Int: Entry] = [:]  // 只在主线程读写
  private var nextId = 1

  /// Info.plist 没登记 `<包名>.continued.*` 时返回 nil。重签工具改了包名却没改这一项,
  /// 前缀就对不上了,系统会拒收 —— 不如一开始就当不支持。
  init?(onExpired: @escaping (Int) -> Void) {
    guard let bundle = Bundle.main.bundleIdentifier else { return nil }
    let permitted =
      Bundle.main.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers") as? [String]
      ?? []
    guard permitted.contains("\(bundle).continued.*") else { return nil }
    prefix = "\(bundle).continued."
    self.onExpired = onExpired
  }

  func begin(title: String, subtitle: String) -> Int? {
    let id = nextId
    nextId += 1
    let identifier = prefix + UUID().uuidString
    let entry = Entry(title: title, subtitle: subtitle)
    entries[id] = entry
    let registered = BGTaskScheduler.shared.register(
      forTaskWithIdentifier: identifier, using: .main
    ) { [weak self] task in
      self?.launched(id, task)
    }
    guard registered else {
      entries[id] = nil
      return nil
    }
    let request = BGContinuedProcessingTaskRequest(
      identifier: identifier, title: title, subtitle: subtitle)
    request.strategy = .fail
    do {
      try BGTaskScheduler.shared.submit(request)
    } catch {
      NSLog("[continued] 提交失败: \(error)")
      entries[id] = nil
      return nil
    }
    return id
  }

  func update(_ id: Int, completed: Int64, total: Int64, title: String?, subtitle: String?) {
    guard let entry = entries[id] else { return }
    entry.total = max(total, 1)
    entry.completed = min(max(completed, 0), entry.total)
    if let title { entry.title = title }
    if let subtitle { entry.subtitle = subtitle }
    apply(entry)
  }

  func end(_ id: Int, success: Bool) {
    guard let entry = entries[id] else { return }
    guard let task = entry.task else {
      entry.endedEarly = success
      return
    }
    entries[id] = nil
    task.setTaskCompleted(success: success)
  }

  private func launched(_ id: Int, _ bgTask: BGTask) {
    guard let task = bgTask as? BGContinuedProcessingTask, let entry = entries[id] else {
      bgTask.setTaskCompleted(success: false)
      return
    }
    if let success = entry.endedEarly {
      entries[id] = nil
      task.setTaskCompleted(success: success)
      return
    }
    entry.task = task
    task.expirationHandler = { [weak self] in
      DispatchQueue.main.async { self?.expired(id) }
    }
    apply(entry)
  }

  private func expired(_ id: Int) {
    guard let entry = entries.removeValue(forKey: id) else { return }
    entry.task?.setTaskCompleted(success: false)
    onExpired(id)
  }

  private func apply(_ entry: Entry) {
    guard let task = entry.task, entry.total > 0 else { return }
    let progress = task.progress
    if progress.totalUnitCount != entry.total { progress.totalUnitCount = entry.total }
    if progress.completedUnitCount != entry.completed {
      progress.completedUnitCount = entry.completed
    }
    if task.title != entry.title || task.subtitle != entry.subtitle {
      task.updateTitle(entry.title, subtitle: entry.subtitle)
    }
  }
}
#endif

/// 自动打码的检测模型(Dart 侧 lib/features/inpaint/censor_infer.dart)。
///
/// 模型以 Core ML 包(`.mlpackage`)作为 Flutter 资源随包分发,首次使用时在设备上
/// 编译成 `.mlmodelc` 并缓存进 Library/Caches(按构建号区分,系统清掉了就重编)。
/// 不在 Xcode 工程里挂模型:工程每次由 prepare_ios.sh 现生成,资源走 Flutter 更省事。
///
/// 只做「张量进、张量出」:输入 `images` 是 Dart 侧备好的 [1,3,640,640] Float32
/// (letterbox + 归一化),输出 `output0` 原样展平回去,解码与 NMS 仍在 Dart。
/// 推理在一条串行队列上跑,不占主线程。
final class CensorModelBridge {
  private static let asset = "assets/models/censor_n.mlpackage/Manifest.json"
  private static let inputName = "images"
  private static let outputName = "output0"
  private static let side = 640

  private let channel: FlutterMethodChannel
  private let queue = DispatchQueue(label: "plana.censor", qos: .userInitiated)
  private var model: MLModel?

  init(messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(name: "plana/censor", binaryMessenger: messenger)
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self else { return result(FlutterMethodNotImplemented) }
      switch call.method {
      case "load":
        self.perform(result) { try self.loaded(); return nil }
      case "run":
        guard let input = call.arguments as? FlutterStandardTypedData else {
          return result(FlutterError(code: "args", message: "缺少输入张量", details: nil))
        }
        self.perform(result) { try self.run(input.data) }
      case "dispose":
        self.queue.async { self.model = nil }
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  private func perform(_ result: @escaping FlutterResult, _ job: @escaping () throws -> Any?) {
    queue.async {
      let reply: Any?
      do {
        reply = try job()
      } catch {
        reply = FlutterError(code: "coreml", message: error.localizedDescription, details: nil)
      }
      DispatchQueue.main.async { result(reply) }
    }
  }

  /// 已加载的模型;没有就从缓存读,缓存也没有就现编(只在串行队列上调)。
  private func loaded() throws -> MLModel {
    if let model { return model }
    let config = MLModelConfiguration()
    config.computeUnits = .all
    let compiled = try compiledModelURL()
    let m = try MLModel(contentsOf: compiled, configuration: config)
    model = m
    return m
  }

  private func compiledModelURL() throws -> URL {
    let fm = FileManager.default
    let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"
    let dir = try fm.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
      .appendingPathComponent("coreml", isDirectory: true)
    let target = dir.appendingPathComponent("censor_n-\(build).mlmodelc", isDirectory: true)
    if fm.fileExists(atPath: target.path) { return target }

    let key = FlutterDartProject.lookupKey(forAsset: Self.asset)
    guard let manifest = Bundle.main.path(forResource: key, ofType: nil) else {
      throw CocoaError(.fileNoSuchFile)
    }
    let package = URL(fileURLWithPath: manifest).deletingLastPathComponent()
    let temp = try MLModel.compileModel(at: package)
    // 旧构建号编出来的那份一并清掉
    try? fm.removeItem(at: dir)
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    try fm.moveItem(at: temp, to: target)
    return target
  }

  private func run(_ data: Data) throws -> FlutterStandardTypedData {
    let model = try loaded()
    let count = 3 * Self.side * Self.side
    guard data.count == count * MemoryLayout<Float>.size else {
      throw CocoaError(.coderInvalidValue)
    }
    let input = try MLMultiArray(
      shape: [1, 3, NSNumber(value: Self.side), NSNumber(value: Self.side)],
      dataType: .float32
    )
    data.withUnsafeBytes { raw in
      input.dataPointer.copyMemory(from: raw.baseAddress!, byteCount: raw.count)
    }
    let features = try MLDictionaryFeatureProvider(
      dictionary: [Self.inputName: MLFeatureValue(multiArray: input)]
    )
    let out = try model.prediction(from: features)
    guard let array = out.featureValue(for: Self.outputName)?.multiArrayValue else {
      throw CocoaError(.coderValueNotFound)
    }
    return FlutterStandardTypedData(float32: try Self.flatten(array))
  }

  /// 输出按逻辑顺序展平成连续的 Float32。神经网络引擎给的数组可能带行尾填充
  /// (strides 不连续),不能直接整块拷。
  private static func flatten(_ array: MLMultiArray) throws -> Data {
    guard array.dataType == .float32 else { throw CocoaError(.coderInvalidValue) }
    let shape = array.shape.map(\.intValue)
    let strides = array.strides.map(\.intValue)
    let total = shape.reduce(1, *)
    var out = [Float](repeating: 0, count: total)
    array.withUnsafeBufferPointer(ofType: Float.self) { src in
      var index = [Int](repeating: 0, count: shape.count)
      for i in 0..<total {
        var offset = 0
        for d in 0..<shape.count { offset += index[d] * strides[d] }
        out[i] = src[offset]
        // 末维先进位
        var d = shape.count - 1
        while d >= 0 {
          index[d] += 1
          if index[d] < shape[d] { break }
          index[d] = 0
          d -= 1
        }
      }
    }
    return out.withUnsafeBufferPointer { Data(buffer: $0) }
  }
}

/// 本地超分(Dart 侧 lib/features/gallery/upscale_local.dart)。
///
/// 模型是 waifu2x / Real-CUGAN / Real-ESRGAN 转成的 Core ML 包(tool/coreml/convert_upscale.py),
/// 不随包:Dart 侧第一次用到时从本仓库的模型 Release 下载、核完哈希解压好,把
/// `.mlpackage` 的路径传过来,这里在设备上编译一次并缓存。每个模型吃固定的
/// T×T 块(固定形状才排得上神经网络引擎),整图在这里切块跑:
///
/// - 块四周 context 像素是借邻块的上下文,出图时丢掉,只留中心(块与块之间无缝);
///   图边外的上下文按镜像补。scale / tile / context 都从模型元数据读,换模型不改这里。
/// - 透明图:透明处存的颜色(通常是黑)会在超分时渗进边缘,所以先用 push-pull
///   把不透明处的颜色扩散过去;alpha 通道单独用高质量重采样放大。
/// - 每跑完一块回报进度;隔一小段时间顺带回一张缩小的预览(块一块块变清晰)。
///
/// 一次只跑一张(串行队列):同一块神经网络引擎上并发没有好处,只会多占内存。
final class UpscaleModelBridge {
  /// 要用的模型:名字、版本(包的哈希前缀)、已下载解压好的 `.mlpackage` 路径。
  private struct ModelRef {
    let name: String
    let version: String
    let path: String
    var key: String { "\(name)-\(version)" }
  }

  private struct Loaded {
    let model: MLModel
    let scale: Int
    let tile: Int
    let context: Int
  }

  private let channel: FlutterMethodChannel
  private let queue = DispatchQueue(label: "plana.upscale", qos: .userInitiated)
  private var models: [String: Loaded] = [:]  // 只在 queue 上读写
  private let lock = NSLock()
  private var cancelled = Set<String>()
  private var memoryObserver: NSObjectProtocol?

  init(messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(name: "plana/upscale", binaryMessenger: messenger)
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self else { return result(FlutterMethodNotImplemented) }
      switch call.method {
      case "run":
        guard let args = call.arguments as? [String: Any],
              let id = args["id"] as? String,
              let name = args["model"] as? String,
              let version = args["version"] as? String,
              let path = args["path"] as? String,
              let image = args["image"] as? FlutterStandardTypedData
        else {
          return result(FlutterError(code: "args", message: "参数不全", details: nil))
        }
        let target = args["scale"] as? Int ?? 0
        let previewMax = args["previewMax"] as? Int ?? 0
        self.queue.async {
          let reply: Any?
          do {
            reply = try self.run(
              id: id, model: ModelRef(name: name, version: version, path: path),
              data: image.data, target: target, previewMax: previewMax)
          } catch is CancellationError {
            reply = FlutterError(code: "cancelled", message: nil, details: nil)
          } catch {
            reply = FlutterError(code: "coreml", message: error.localizedDescription, details: nil)
          }
          self.lock.lock()
          self.cancelled.remove(id)
          self.lock.unlock()
          DispatchQueue.main.async { result(reply) }
        }
      case "cancel":
        if let id = call.arguments as? String {
          self.lock.lock()
          self.cancelled.insert(id)
          self.lock.unlock()
        }
        result(nil)
      case "release":
        self.queue.async { self.models.removeAll() }
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
    // 内存吃紧时先把模型放掉(下次用再读缓存,一两百毫秒)
    memoryObserver = NotificationCenter.default.addObserver(
      forName: UIApplication.didReceiveMemoryWarningNotification,
      object: nil,
      queue: nil
    ) { [weak self] _ in
      self?.queue.async { self?.models.removeAll() }
    }
  }

  deinit {
    if let memoryObserver { NotificationCenter.default.removeObserver(memoryObserver) }
  }

  private func isCancelled(_ id: String) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    return cancelled.contains(id)
  }

  // MARK: 模型

  private func loaded(_ ref: ModelRef) throws -> Loaded {
    if let m = models[ref.key] { return m }
    // 同时只留一个模型在内存里:换模型时把上一个放掉
    models.removeAll()
    let config = MLModelConfiguration()
    // 只排神经网络引擎(+CPU 兜底),不给 GPU:M4 上实测 .all 会把一部分算子分到 GPU,
    // 反而比纯 ANE 慢一倍;而且切到后台时 GPU 不让用,ANE 可以接着跑完。
    config.computeUnits = .cpuAndNeuralEngine
    let model = try MLModel(contentsOf: try compiledModelURL(ref), configuration: config)
    let meta = model.modelDescription.metadata[.creatorDefinedKey] as? [String: String] ?? [:]
    guard let scale = meta["plana.scale"].flatMap(Int.init),
          let tile = meta["plana.tile"].flatMap(Int.init),
          let context = meta["plana.context"].flatMap(Int.init),
          scale > 0, tile > 2 * context
    else { throw CocoaError(.coderReadCorrupt) }
    let m = Loaded(model: model, scale: scale, tile: tile, context: context)
    models[ref.key] = m
    return m
  }

  /// 编译好的模型缓存在 Library/Caches/coreml-upscale/<名字>-<版本>.mlmodelc。**不和打码模型
  /// 共用目录**:那边换构建号时会把自己的整个目录清掉。系统清了缓存就从下载好的包重编。
  private func compiledModelURL(_ ref: ModelRef) throws -> URL {
    let fm = FileManager.default
    let dir = try fm.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
      .appendingPathComponent("coreml-upscale", isDirectory: true)
    let target = dir.appendingPathComponent("\(ref.key).mlmodelc", isDirectory: true)
    if fm.fileExists(atPath: target.path) { return target }

    let package = URL(fileURLWithPath: ref.path, isDirectory: true)
    guard fm.fileExists(atPath: package.appendingPathComponent("Manifest.json").path) else {
      throw CocoaError(.fileNoSuchFile)
    }
    let temp = try MLModel.compileModel(at: package)
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    // 同一模型旧版本编出来的那份一并清掉
    for old in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? []
    where old.hasPrefix("\(ref.name)-") {
      try? fm.removeItem(at: dir.appendingPathComponent(old))
    }
    try fm.moveItem(at: temp, to: target)
    return target
  }

  // MARK: 推理

  /// 一块 RGBA8 结果缓冲(非预乘)。整张 Float 图不留:4× 时那会是好几百 MB。
  private final class Frame {
    let width: Int
    let height: Int
    let px: UnsafeMutablePointer<UInt8>

    init(width: Int, height: Int) {
      self.width = width
      self.height = height
      px = .allocate(capacity: width * height * 4)
    }

    deinit { px.deallocate() }
  }

  /// [target] 是要的总倍率。模型倍率不够就连跑几遍(waifu2x 4× = 2× 两遍),
  /// 跑过头就高质量缩回去(Real-ESRGAN 2× = 4× 再缩一半,同官方 outscale)。
  private func run(
    id: String, model ref: ModelRef, data: Data, target: Int, previewMax: Int
  ) throws -> [String: Any] {
    if isCancelled(id) { throw CancellationError() }  // 排队期间就被取消了
    let m = try loaded(ref)
    var src = try Self.decode(data)
    let w0 = src.width, h0 = src.height
    let hasAlpha = src.alpha != nil
    let step = m.tile - 2 * m.context

    var passes = 1, factor = m.scale
    while factor < target { factor *= m.scale; passes += 1 }
    var total = 0
    var pw = w0, ph = h0
    for _ in 0..<passes {
      total += ((pw + step - 1) / step) * ((ph + step - 1) / step)
      pw *= m.scale; ph *= m.scale
    }

    var done = 0
    var lastPreview = Date.distantPast
    var frame: Frame! = nil
    for p in 0..<passes {
      if p > 0 { src = Self.source(from: frame, alpha: hasAlpha) }
      frame = try pass(m, src) {
        done += 1
        var msg: [String: Any] = ["id": id, "done": done, "total": total]
        if previewMax > 0, done < total, Date().timeIntervalSince(lastPreview) > 0.5 {
          lastPreview = Date()
          if let jpg = Self.preview($0, maxSide: previewMax) {
            msg["preview"] = FlutterStandardTypedData(bytes: jpg)
          }
        }
        DispatchQueue.main.async { self.channel.invokeMethod("progress", arguments: msg) }
        return !self.isCancelled(id)
      }
    }
    if factor > target {
      frame = try Self.resize(frame, width: w0 * target, height: h0 * target)
    }
    if isCancelled(id) { throw CancellationError() }
    guard let png = Self.encodePNG(frame, alpha: hasAlpha) else {
      throw CocoaError(.fileWriteUnknown)
    }
    return ["png": FlutterStandardTypedData(bytes: png), "width": frame.width, "height": frame.height]
  }

  /// 按模型倍率跑一遍。块一块块写进结果;[tileDone] 每块之后回调,返回 false = 取消。
  private func pass(_ m: Loaded, _ src: Source, tileDone: (Frame) -> Bool) throws -> Frame {
    let w = src.width, h = src.height
    let s = m.scale, t = m.tile, ctx = m.context
    let step = t - 2 * ctx
    let nx = (w + step - 1) / step, ny = (h + step - 1) / step

    // 先用普通插值把整张垫满:预览里没跑到的地方是「糊的原图」而不是黑块,
    // 透明图的 alpha 也就此放大好(高质量重采样),后面的块只覆写 RGB。
    let out = Frame(width: w * s, height: h * s)
    try Self.prefill(out, from: src)

    let input = try MLMultiArray(
      shape: [1, 3, NSNumber(value: t), NSNumber(value: t)], dataType: .float32)
    let inStrides = input.strides.map(\.intValue)
    let inPtr = input.dataPointer.assumingMemoryBound(to: Float.self)
    let ow = out.width

    for ty in 0..<ny {
      for tx in 0..<nx {
        let x0 = tx * step, y0 = ty * step
        let xs = (0..<t).map { Self.mirror(x0 - ctx + $0, w) }
        // 1. 填输入块(图边外按镜像补)
        for c in 0..<3 {
          src.planes[c].withUnsafeBufferPointer { plane in
            for y in 0..<t {
              let row = Self.mirror(y0 - ctx + y, h) * w
              let dst = inPtr + c * inStrides[1] + y * inStrides[2]
              for x in 0..<t { dst[x * inStrides[3]] = plane[row + xs[x]] }
            }
          }
        }
        // 2. 跑一块,只取中心有效区写回(神经网络引擎给的数组可能带行尾填充,按 strides 读)
        try autoreleasepool {
          let features = try MLDictionaryFeatureProvider(
            dictionary: ["input": MLFeatureValue(multiArray: input)])
          let res = try m.model.prediction(from: features)
          guard let arr = res.featureValue(for: "output")?.multiArrayValue,
                arr.dataType == .float32
          else { throw CocoaError(.coderValueNotFound) }
          let st = arr.strides.map(\.intValue)
          let vx1 = min(w, x0 + step), vy1 = min(h, y0 + step)
          arr.withUnsafeBufferPointer(ofType: Float.self) { buf in
            guard let base = buf.baseAddress else { return }
            for oy in (y0 * s)..<(vy1 * s) {
              let iy = oy - (y0 - ctx) * s
              let dstRow = out.px + (oy * ow) * 4
              for ox in (x0 * s)..<(vx1 * s) {
                let o = iy * st[2] + (ox - (x0 - ctx) * s) * st[3]
                let d = dstRow + ox * 4
                d[0] = Self.byte(base[o])
                d[1] = Self.byte(base[o + st[1]])
                d[2] = Self.byte(base[o + 2 * st[1]])
              }
            }
          }
        }
        if !tileDone(out) { throw CancellationError() }
      }
    }
    return out
  }

  @inline(__always)
  private static func byte(_ v: Float) -> UInt8 {
    UInt8(max(0, min(255, (v * 255).rounded())))
  }

  /// 越界下标镜像回 [0, n)(reflect,不重复边上那一像素)。块比图大时会多次反射。
  @inline(__always)
  private static func mirror(_ i: Int, _ n: Int) -> Int {
    if n == 1 { return 0 }
    let period = 2 * (n - 1)
    var k = abs(i) % period
    if k >= n { k = period - k }
    return k
  }

  // MARK: 解码 / 编码

  private struct Source {
    let width: Int
    let height: Int
    /// 三个 Float 平面(0..1,未预乘);透明处已用 push-pull 补好颜色。
    let planes: [[Float]]
    /// 有透明像素时的 alpha 平面;全不透明为 nil。
    let alpha: [UInt8]?
  }

  private static func decode(_ data: Data) throws -> Source {
    guard let isrc = CGImageSourceCreateWithData(data as CFData, nil),
          let img = CGImageSourceCreateImageAtIndex(isrc, 0, nil)
    else { throw CocoaError(.fileReadCorruptFile) }
    let w = img.width, h = img.height
    var rgba = [UInt8](repeating: 0, count: w * h * 4)
    let drawn: Bool = rgba.withUnsafeMutableBytes { raw in
      guard let ctx = CGContext(
        data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
      else { return false }
      ctx.interpolationQuality = .none
      ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
      return true
    }
    guard drawn else { throw CocoaError(.fileReadCorruptFile) }

    let n = w * h
    var hasAlpha = false
    switch img.alphaInfo {
    case .none, .noneSkipFirst, .noneSkipLast:
      break
    default:
      for i in 0..<n where rgba[i * 4 + 3] != 255 { hasAlpha = true; break }
    }
    var r = [Float](repeating: 0, count: n)
    var g = [Float](repeating: 0, count: n)
    var b = [Float](repeating: 0, count: n)
    var alpha: [UInt8]? = nil
    if hasAlpha {
      var a = [UInt8](repeating: 0, count: n)
      for i in 0..<n {
        let av = rgba[i * 4 + 3]
        a[i] = av
        if av > 0 {
          let k = 1 / Float(av)  // 去预乘
          r[i] = min(1, Float(rgba[i * 4]) * k)
          g[i] = min(1, Float(rgba[i * 4 + 1]) * k)
          b[i] = min(1, Float(rgba[i * 4 + 2]) * k)
        }
      }
      fillTransparent(&r, &g, &b, alpha: a, w: w, h: h)
      alpha = a
    } else {
      let k: Float = 1 / 255
      for i in 0..<n {
        r[i] = Float(rgba[i * 4]) * k
        g[i] = Float(rgba[i * 4 + 1]) * k
        b[i] = Float(rgba[i * 4 + 2]) * k
      }
    }
    return Source(width: w, height: h, planes: [r, g, b], alpha: alpha)
  }

  /// push-pull:逐级 2×2 合并(按 alpha 加权),全透明像素取「往上第一级有颜色的那一格」
  /// 的平均色。只改全透明像素,半透明处原色不动。
  private static func fillTransparent(
    _ r: inout [Float], _ g: inout [Float], _ b: inout [Float],
    alpha: [UInt8], w: Int, h: Int
  ) {
    // levels[k] = (宽, 高, 预乘 r/g/b 之和, 权重之和)
    var levels: [(w: Int, h: Int, r: [Float], g: [Float], b: [Float], a: [Float])] = []
    var lw = w, lh = h
    var lr = [Float](repeating: 0, count: w * h), lg = lr, lb = lr, la = lr
    for i in 0..<(w * h) {
      let a = Float(alpha[i]) / 255
      lr[i] = r[i] * a; lg[i] = g[i] * a; lb[i] = b[i] * a; la[i] = a
    }
    levels.append((lw, lh, lr, lg, lb, la))
    while lw > 1 || lh > 1 {
      let nw = (lw + 1) / 2, nh = (lh + 1) / 2
      var nr = [Float](repeating: 0, count: nw * nh), ng = nr, nb = nr, na = nr
      let p = levels[levels.count - 1]
      for y in 0..<lh {
        for x in 0..<lw {
          let si = y * lw + x, di = (y / 2) * nw + x / 2
          nr[di] += p.r[si]; ng[di] += p.g[si]; nb[di] += p.b[si]; na[di] += p.a[si]
        }
      }
      levels.append((nw, nh, nr, ng, nb, na))
      lw = nw; lh = nh
    }
    for y in 0..<h {
      for x in 0..<w where alpha[y * w + x] == 0 {
        var k = 1
        while k < levels.count {
          let l = levels[k]
          let i = (y >> k) * l.w + (x >> k)
          if l.a[i] > 0 {
            r[y * w + x] = l.r[i] / l.a[i]
            g[y * w + x] = l.g[i] / l.a[i]
            b[y * w + x] = l.b[i] / l.a[i]
            break
          }
          k += 1
        }
      }
    }
  }

  /// 上一遍的结果当下一遍的输入(多遍放大时)。结果里的颜色已是补过的,不用再 push-pull。
  private static func source(from f: Frame, alpha: Bool) -> Source {
    let n = f.width * f.height
    var r = [Float](repeating: 0, count: n), g = r, b = r
    var a: [UInt8]? = alpha ? [UInt8](repeating: 0, count: n) : nil
    let k: Float = 1 / 255
    for i in 0..<n {
      r[i] = Float(f.px[i * 4]) * k
      g[i] = Float(f.px[i * 4 + 1]) * k
      b[i] = Float(f.px[i * 4 + 2]) * k
      a?[i] = f.px[i * 4 + 3]
    }
    return Source(width: f.width, height: f.height, planes: [r, g, b], alpha: a)
  }

  /// 用 vImage 把源图整张插值放大垫进结果(RGB 给预览垫底;A 就是最终的 alpha)。
  private static func prefill(_ out: Frame, from src: Source) throws {
    let w = src.width, h = src.height
    var rgba = [UInt8](repeating: 255, count: w * h * 4)
    for i in 0..<(w * h) {
      rgba[i * 4] = byte(src.planes[0][i])
      rgba[i * 4 + 1] = byte(src.planes[1][i])
      rgba[i * 4 + 2] = byte(src.planes[2][i])
      if let a = src.alpha { rgba[i * 4 + 3] = a[i] }
    }
    let err: vImage_Error = rgba.withUnsafeMutableBytes { sp in
      var s = vImage_Buffer(data: sp.baseAddress, height: vImagePixelCount(h),
                            width: vImagePixelCount(w), rowBytes: w * 4)
      var d = vImage_Buffer(data: out.px, height: vImagePixelCount(out.height),
                            width: vImagePixelCount(out.width), rowBytes: out.width * 4)
      return vImageScale_ARGB8888(&s, &d, nil, vImage_Flags(kvImageHighQualityResampling))
    }
    guard err == kvImageNoError else { throw CocoaError(.coderInvalidValue) }
  }

  /// 结果整体缩放(跑过头的倍率缩回去)。
  private static func resize(_ f: Frame, width: Int, height: Int) throws -> Frame {
    let out = Frame(width: width, height: height)
    var s = vImage_Buffer(data: f.px, height: vImagePixelCount(f.height),
                          width: vImagePixelCount(f.width), rowBytes: f.width * 4)
    var d = vImage_Buffer(data: out.px, height: vImagePixelCount(height),
                          width: vImagePixelCount(width), rowBytes: width * 4)
    let err = vImageScale_ARGB8888(&s, &d, nil, vImage_Flags(kvImageHighQualityResampling))
    guard err == kvImageNoError else { throw CocoaError(.coderInvalidValue) }
    return out
  }

  /// 直接引用结果缓冲(不拷贝)。调用方保证 [f] 活得比返回的 CGImage 久、期间不改写 ——
  /// 这里只在串行队列上同步用完即弃。
  private static func cgImage(_ f: Frame, alpha: Bool) -> CGImage? {
    guard let provider = CGDataProvider(
      dataInfo: nil, data: f.px, size: f.width * f.height * 4, releaseData: { _, _, _ in })
    else { return nil }
    let info: CGImageAlphaInfo = alpha ? .last : .noneSkipLast
    return CGImage(
      width: f.width, height: f.height, bitsPerComponent: 8, bitsPerPixel: 32,
      bytesPerRow: f.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
      bitmapInfo: CGBitmapInfo(rawValue: info.rawValue),
      provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
  }

  private static func encodePNG(_ f: Frame, alpha: Bool) -> Data? {
    guard let img = cgImage(f, alpha: alpha) else { return nil }
    let out = NSMutableData()
    guard let dest = CGImageDestinationCreateWithData(
      out as CFMutableData, UTType.png.identifier as CFString, 1, nil)
    else { return nil }
    CGImageDestinationAddImage(dest, img, nil)
    return CGImageDestinationFinalize(dest) ? out as Data : nil
  }

  /// 进行中的缩小预览(JPEG):跑完的块是清晰的,没跑到的是垫底的插值图。
  private static func preview(_ f: Frame, maxSide: Int) -> Data? {
    guard let full = cgImage(f, alpha: false) else { return nil }
    let k = min(1, Double(maxSide) / Double(max(f.width, f.height)))
    let pw = max(1, Int(Double(f.width) * k)), ph = max(1, Int(Double(f.height) * k))
    guard let ctx = CGContext(
      data: nil, width: pw, height: ph, bitsPerComponent: 8, bytesPerRow: 0,
      space: CGColorSpace(name: CGColorSpace.sRGB)!,
      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
    else { return nil }
    ctx.interpolationQuality = .medium
    ctx.draw(full, in: CGRect(x: 0, y: 0, width: pw, height: ph))
    guard let small = ctx.makeImage() else { return nil }
    let out = NSMutableData()
    guard let dest = CGImageDestinationCreateWithData(
      out as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil)
    else { return nil }
    CGImageDestinationAddImage(
      dest, small, [kCGImageDestinationLossyCompressionQuality: 0.82] as CFDictionary)
    return CGImageDestinationFinalize(dest) ? out as Data : nil
  }
}
