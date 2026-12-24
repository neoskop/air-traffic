import AirTrafficCore
import AppKit
import UserNotifications

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model: AppModel
    let chooser: ChooserController
    let opener: Opener
    let intake: LinkIntake
    let updates: UpdateController
    let iCloudSync: ICloudSync
    private let notifier = ExternalChangeNotifier()
    private var settingsController: SettingsWindowController?

    var settings: SettingsWindowController {
        if let settingsController { return settingsController }
        let controller = SettingsWindowController(model: model)
        controller.onClose = { [weak self] in self?.updates.windowsDidClose() }
        settingsController = controller
        return controller
    }

    /// Auswahlfenster erst vorbereiten, wenn ein Kaltstart per Link abgearbeitet ist.
    private static let prewarmDelay: Duration = .seconds(2)

    /// Kam seit dem Start ein Link? Dann beim Kaltstart kein Einstellungsfenster.
    private var receivedLink = false

    override init() {
        model = AppModel(store: .makeDefault())
        chooser = ChooserController(model: model)
        opener = Opener(model: model, chooser: chooser)
        intake = LinkIntake(model: model, opener: opener)
        updates = UpdateController(startingUpdater: true)
        iCloudSync = ICloudSync(model: model)
        super.init()
        // Darstellung aus der Config, bevor das erste Fenster (Auswahl oder Einstellungen) erscheint.
        model.appliesAppearance = true
        chooser.opener = opener
        model.updates = updates
        chooser.onClose = { [weak self] in self?.updates.windowsDidClose() }
        updates.isBusy = { [weak self] in
            guard let self else { return false }
            return self.chooser.isShowing || self.settingsController?.window?.isVisible == true
        }
        // Mitteilung bei Änderungen von außen; Klick öffnet die erste wartende Regel.
        model.onExternalChange = { [weak self] config in self?.notifier.post(for: config) }
        model.onSyncedChange = { [weak self] config, summary in self?.notifier.post(for: config, syncSummary: summary) }
        // iCloud-Sync: nach eigenem Speichern und nach Übernahme von außen entprellt anstoßen.
        model.iCloudSync = iCloudSync
        model.onDiskStateChanged = { [weak self] external in self?.iCloudSync.diskStateChanged(external: external) }
        UNUserNotificationCenter.current().delegate = self
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Log.app.info("Gestartet, Konfiguration: \(self.model.store.fileURL.path, privacy: .public)")
        // Jetzt lesen: Nur hier ist das Start-Ereignis noch das aktuelle.
        let launchedAtLogin = LoginItem.launchedAtLogin
        iCloudSync.start()
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard let self, LoginStart.showsSettings(receivedLink: receivedLink, launchedAtLogin: launchedAtLogin) else { return }
            self.showSettings()
        }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: AppDelegate.prewarmDelay)
            // Legt fest, ob macOS die App beim Anmelden selbst wieder öffnen darf (`LoginItem.updateRelaunch`).
            _ = self?.model.loginItem
            self?.chooser.prewarm()
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        receivedLink = true
        intake.receive(urls)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showSettings()
        return false
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
        true
    }

    func applicationWillTerminate(_ notification: Notification) {
        model.flushPendingSave()
    }

    func showSettings() {
        settings.show()
    }

    /// Einstellungen → Regeln mit der Regel aus der Mitteilung bzw. der ersten wartenden.
    func showPendingRule(_ id: UUID?) {
        let target = id.flatMap { model.rule(withID: $0)?.id } ?? model.firstPendingRuleID
        model.ruleQuery = ""
        model.settingsTab = .rules
        if let target { model.selectedRuleID = target }
        showSettings()
    }
}

extension AppDelegate: UNUserNotificationCenterDelegate {
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        let id = (response.notification.request.content.userInfo[ExternalChangeNotifier.ruleIDKey] as? String)
            .flatMap(UUID.init(uuidString:))
        await MainActor.run { self.showPendingRule(id) }
    }

    /// Auch zeigen, wenn Air Traffic gerade vorne ist.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .list]
    }
}
