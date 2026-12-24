import AirTrafficCore
import AppKit
import Observation
import ServiceManagement

/// Start bei der Anmeldung über `SMAppService`: kein Hilfsprogramm, sichtbar und abschaltbar unter
/// Systemeinstellungen → Allgemein → Anmeldeobjekte.
///
/// Wird nur auf Klick eingetragen, nie von selbst.
@MainActor
@Observable
final class LoginItem {
    private(set) var status: LoginItemStatus
    /// Fehler beim letzten Umschalten; gilt nur, solange der Stand nicht der gewünschte ist.
    private(set) var problem: String?
    @ObservationIgnored private var preventsRelaunch = false

    init() {
        status = Self.currentStatus
        updateRelaunch()
    }

    /// Der Stand kann sich jederzeit in den Systemeinstellungen ändern.
    func refresh() {
        let current = Self.currentStatus
        guard current != status else { return }
        status = current
        problem = nil
        updateRelaunch()
    }

    func setEnabled(_ enabled: Bool) {
        var failure: String?
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            Log.app.info("Start bei der Anmeldung \(enabled ? "eingetragen" : "ausgetragen", privacy: .public)")
        } catch {
            Log.app.error("Start bei der Anmeldung nicht geändert: \(String(describing: error), privacy: .private)")
            failure = "Nicht geändert: \(error.localizedDescription)"
        }
        refresh()
        // Auch „schon eingetragen“ meldet das System als Fehler; dann stimmt der Stand trotzdem.
        problem = status.isRegistered == enabled ? nil : failure
    }

    /// Sonst kann macOS Air Traffic beim Anmelden zusätzlich selbst wieder öffnen, weil es beim Abmelden lief –
    /// ohne Kennzeichen, an dem `launchedAtLogin` die Anmeldung erkennt.
    private func updateRelaunch() {
        let prevents = status == .enabled
        guard prevents != preventsRelaunch else { return }
        preventsRelaunch = prevents
        if prevents { NSApp.disableRelaunchOnLogin() } else { NSApp.enableRelaunchOnLogin() }
    }

    func openSystemSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    private static var currentStatus: LoginItemStatus {
        switch SMAppService.mainApp.status {
        case .enabled: .enabled
        case .requiresApproval: .requiresApproval
        case .notRegistered, .notFound: .disabled
        @unknown default: .disabled
        }
    }

    /// Hat die Anmeldung diesen Start ausgelöst? Nur in `applicationDidFinishLaunching` aussagekräftig,
    /// solange das Start-Ereignis das aktuelle ist.
    static var launchedAtLogin: Bool {
        guard let event = NSAppleEventManager.shared().currentAppleEvent, event.eventID == kAEOpenApplication else {
            return false
        }
        return event.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
    }
}
