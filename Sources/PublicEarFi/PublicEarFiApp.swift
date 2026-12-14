import AppKit
import PublicEarFiCore
import SwiftUI

@main
enum RoomCastMain {
  static func main() {
    if CommandLine.arguments.contains("--listener-page-self-test") {
      exit(ListenerPageSelfTest.run())
    }
    PublicEarFiApp.main()
  }
}

struct PublicEarFiApp: App {
  @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
  @StateObject private var model = AppModel()

  var body: some Scene {
    WindowGroup("RoomCast", id: "main") {
      RootView()
        .environmentObject(model)
        .roomCastThemed()
        .background(MainWindowLifecycle(model: model, appDelegate: appDelegate))
    }
    .windowResizability(.contentSize)
    .commands {
      AppMenus(model: model)
    }

    // Resizable Settings. Default ~900×620 content (~950×660 with title bar,
    // about 3:2). Autosave name bumps when the default changes (see chrome).
    Settings {
      SettingsTab()
        .environmentObject(model)
        .roomCastThemed()
        .frame(minWidth: 720, minHeight: 480)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    .defaultSize(width: 900, height: 620)
    .windowResizability(.contentMinSize)

    Window("Poster", id: "poster") {
      PosterTab()
        .environmentObject(model)
        .roomCastThemed()
        .frame(minWidth: 860, minHeight: 640)
    }
    .defaultSize(width: 980, height: 720)

    Window("Log", id: "log") {
      LogWindow()
        .environmentObject(model)
        .frame(minWidth: 520, minHeight: 320)
        .preferredColorScheme(.dark)
    }
    .defaultSize(width: 720, height: 480)

    // Getting Started: fixed size, not drag-resizable.
    Window("Getting Started", id: "getting-started") {
      FirstRunSheet()
        .environmentObject(model)
        .roomCastThemed()
        .frame(width: 560, height: 390)
    }
    .defaultSize(width: 560, height: 390)
    .windowResizability(.contentSize)
  }
}

/// Hooks openWindow and AppKit lifecycle into the main WindowGroup.
private struct MainWindowLifecycle: View {
  @ObservedObject var model: AppModel
  var appDelegate: AppDelegate
  @Environment(\.openWindow) private var openWindow

  var body: some View {
    Color.clear
      .frame(width: 0, height: 0)
      .accessibilityHidden(true)
      .onAppear {
        AppDelegate.shared = appDelegate
        appDelegate.model = model
        appDelegate.openMainWindow = { openWindow(id: "main") }
        MiniPlayerController.shared.attach(model: model)
        BroadcastNotifier.requestPermission()
        model.refreshChrome()
        if model.showFirstRun { openWindow(id: "getting-started") }
      }
      .onChange(of: model.showFirstRun) { show in
        if show { openWindow(id: "getting-started") }
      }
      .onReceive(NotificationCenter.default.publisher(for: .roomCastOpenMainWindow)) { _ in
        openWindow(id: "main")
      }
      .onReceive(
        NotificationCenter.default.publisher(for: NSWindow.didMiniaturizeNotification)
      ) { _ in
        model.refreshChrome()
      }
      .onReceive(
        NotificationCenter.default.publisher(for: NSWindow.didDeminiaturizeNotification)
      ) { _ in
        model.refreshChrome()
      }
  }
}

struct AppMenus: Commands {
  @ObservedObject var model: AppModel
  @Environment(\.openWindow) private var openWindow

  var body: some Commands {
    CommandGroup(replacing: .appInfo) {
      Button("About RoomCast") {
        model.showAboutPanel()
      }
    }
    // Settings is the scene below the app name (Cmd-,). It is not in File.
    CommandGroup(replacing: .newItem) {}
    CommandGroup(replacing: .printItem) {
      Button("Poster…") {
        openWindow(id: "poster")
      }
      .keyboardShortcut("p", modifiers: [.command])
    }
    CommandGroup(replacing: .importExport) {
      Button("Export Poster PDF…") {
        model.exportPosterPDF()
      }
      .keyboardShortcut("e", modifiers: [.command, .shift])
    }
    CommandGroup(after: .pasteboard) {
      Button("Copy Listener Link") {
        model.copyLink()
      }
      .disabled(model.listenerURL == nil)
      Button("Copy QR Image") {
        model.copyQRImage()
      }
      .disabled(model.listenerURL == nil)
      Button("Copy Diagnostics") {
        model.copyDiagnostics()
      }
    }
    CommandGroup(after: .toolbar) {
      Button("Show Log") {
        openWindow(id: "log")
      }
      .keyboardShortcut("l", modifiers: [.command])
    }
    CommandMenu("Broadcast") {
      Button(model.isBroadcasting ? "Stop Broadcasting" : "Start Broadcasting") {
        model.toggleBroadcast()
      }
      .keyboardShortcut("b", modifiers: [.command])
      .disabled(!model.isBroadcasting && !model.hasLANAddress)
    }
    CommandGroup(replacing: .help) {
      Button("Getting Started") {
        model.reopenGettingStarted()
      }
      Button("Broadcast music from an app") {
        model.openMusicFAQ()
      }
      Button("RoomCast FAQ") {
        model.openFAQ()
      }
    }
  }
}

enum AppIdentity {
  /// Display name from the bundle, so a rename of the app follows the
  /// default listener title without a stored string.
  static var name: String {
    let info = Bundle.main.infoDictionary
    if let display = info?["CFBundleDisplayName"] as? String,
      !display.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    {
      return display
    }
    if let bundle = info?["CFBundleName"] as? String,
      !bundle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    {
      return bundle
    }
    return BroadcastTitle.fallbackAppName
  }
}

/// The part of quitting that stops capture, FFmpeg, MediaMTX and the
/// listener server. None of these helpers is tied to the main actor, so
/// `run()` can block a background thread while the helpers exit.
final class QuitCleanup: @unchecked Sendable {
  private let controller: BroadcastController
  private let sleepAssertion: SleepAssertion
  private let meter: LevelMeter
  private let hotplug: AudioHotplug
  private let pathWatcher: PathWatcher

  init(
    controller: BroadcastController, sleepAssertion: SleepAssertion, meter: LevelMeter,
    hotplug: AudioHotplug, pathWatcher: PathWatcher
  ) {
    self.controller = controller
    self.sleepAssertion = sleepAssertion
    self.meter = meter
    self.hotplug = hotplug
    self.pathWatcher = pathWatcher
  }

  nonisolated func run() {
    controller.stopAndWait()
    sleepAssertion.release()
    meter.stop()
    hotplug.stop()
    pathWatcher.stop()
  }
}

/// Sends the quit reply to AppKit once, always from the main thread.
private final class QuitReply: @unchecked Sendable {
  private let sender: NSApplication
  private let lock = NSLock()
  private var replied = false

  init(_ sender: NSApplication) {
    self.sender = sender
  }

  func reply() {
    dispatchPrecondition(condition: .onQueue(.main))
    lock.lock()
    let first = !replied
    replied = true
    lock.unlock()
    if first {
      MainActor.assumeIsolated {
        sender.reply(toApplicationShouldTerminate: true)
      }
    }
  }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
  static weak var shared: AppDelegate?
  @MainActor private static var reopenInFlight = false
  weak var model: AppModel?
  var openMainWindow: (() -> Void)?

  private var quitCleanupStarted = false

  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    MainActor.assumeIsolated { shouldTerminate(sender) }
  }

  @MainActor
  private func shouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    // Read the quit reason here, on the main thread, and keep only a Bool.
    let systemQuit = Self.isSystemQuit()
    let model = AppModel.shared ?? self.model
    if let model, model.isBroadcasting, !systemQuit {
      let alert = NSAlert()
      alert.messageText = "Stop broadcasting and quit?"
      let count = model.listeners
      alert.informativeText =
        count > 0
        ? "\(count) listener\(count == 1 ? "" : "s") will be disconnected."
        : "Listeners will be disconnected."
      alert.addButton(withTitle: "Quit")
      alert.addButton(withTitle: "Cancel")
      NSApp.activate(ignoringOtherApps: true)
      if alert.runModal() != .alertFirstButtonReturn {
        return .terminateCancel
      }
    }
    beginQuitCleanup(sender, model: model)
    return .terminateLater
  }
  /// Logout, restart or shutdown: never block macOS with the alert.
  /// Returns a plain Bool; no event or descriptor leaves this function.
  @MainActor
  private static func isSystemQuit() -> Bool {
    guard
      let reason = NSAppleEventManager.shared().currentAppleEvent?
        .attributeDescriptor(forKeyword: AEKeyword(kAEQuitReason))?.enumCodeValue
    else { return false }
    let systemReasons: [OSType] = [
      OSType(kAELogOut), OSType(kAEReallyLogOut), OSType(kAEShowRestartDialog),
      OSType(kAERestart), OSType(kAEShowShutdownDialog), OSType(kAEShutDown),
      OSType(kAEQuitAll),
    ]
    return systemReasons.contains(reason)
  }

  /// Stops capture, FFmpeg, MediaMTX and the listener server off the main
  /// thread, then replies on the main thread. A 3 s limit makes sure the
  /// app always exits.
  @MainActor
  private func beginQuitCleanup(_ sender: NSApplication, model: AppModel?) {
    guard !quitCleanupStarted else { return }
    quitCleanupStarted = true
    // The main-actor model prepares on the main thread and hands back a
    // QuitCleanup object that only touches the nonisolated helpers.
    let cleanup = model?.prepareShutdown()
    // Both replies happen on the main thread; only the first one counts.
    let replyOnce = QuitReply(sender)
    DispatchQueue.global(qos: .userInitiated).async {
      cleanup?.run()
      DispatchQueue.main.async { replyOnce.reply() }
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 3) { replyOnce.reply() }
  }

  func applicationWillTerminate(_ notification: Notification) {
    MainActor.assumeIsolated {
      willTerminate()
    }
  }

  @MainActor
  private func willTerminate() {
    // Already cleaned up unless the 3 s limit cut the cleanup short.
    if !quitCleanupStarted {
      (AppModel.shared ?? model)?.shutdown()
    }
  }
  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    false
  }

  func applicationShouldHandleReopen(
    _ sender: NSApplication, hasVisibleWindows flag: Bool
  ) -> Bool {
    MainActor.assumeIsolated {
      Self.reopenMainWindow()
      model?.refreshChrome()
    }
    return true
  }

  func applicationDidBecomeActive(_ notification: Notification) {
    MainActor.assumeIsolated {
      // Closed main window (not merely miniaturised): bring it back.
      let main = MiniPlayerController.mainWindow()
      if main == nil || !(main?.isVisible ?? false) {
        Self.reopenMainWindow()
      }
      model?.refreshChrome()
    }
  }

  func applicationDidResignActive(_ notification: Notification) {
    MainActor.assumeIsolated {
      model?.refreshChrome()
    }
  }

  /// Brings the main broadcast window back when it was closed or miniaturised.
  /// Idempotent: reuses any existing main window and ignores overlapping reopen calls.
  @MainActor
  static func reopenMainWindow() {
    if reopenInFlight { return }
    reopenInFlight = true
    defer {
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
        reopenInFlight = false
      }
    }

    if let window = MiniPlayerController.mainWindow() {
      if window.isMiniaturized {
        window.deminiaturize(nil)
      }
      window.makeKeyAndOrderFront(nil)
      NSApp.activate(ignoringOtherApps: true)
      return
    }

    // Only one open path — openWindow callback OR notification, never both.
    if let open = shared?.openMainWindow {
      open()
    } else {
      NotificationCenter.default.post(name: .roomCastOpenMainWindow, object: nil)
    }
    NSApp.activate(ignoringOtherApps: true)
  }

}

extension Notification.Name {
  static let roomCastOpenMainWindow = Notification.Name("roomCastOpenMainWindow")
}
