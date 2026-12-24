import Foundation

// MARK: - Start bei der Anmeldung

/// Zustand des Anmeldeobjekts, unabhängig von `ServiceManagement` (das nur die App kennt).
public enum LoginItemStatus: Sendable, Equatable {
    case enabled
    case disabled
    /// Eingetragen, aber in den Systemeinstellungen abgeschaltet: Nur dort lässt es sich wieder erlauben.
    case requiresApproval

    /// Schalter in „Allgemein“: an, solange Air Traffic eingetragen ist.
    public var isRegistered: Bool { self != .disabled }
}

/// Entscheidungen rund um den Start bei der Anmeldung.
public enum LoginStart {
    /// Nach „Als Standardbrowser festlegen“ den Start bei der Anmeldung anbieten? Nicht, wenn er schon
    /// eingetragen ist – auch nicht, wenn er in den Systemeinstellungen bewusst abgeschaltet wurde.
    public static func shouldOffer(becameDefaultBrowser: Bool, status: LoginItemStatus) -> Bool {
        becameDefaultBrowser && status == .disabled
    }

    /// Einstellungen kurz nach dem Start zeigen? Nur wenn Air Traffic selbst geöffnet wurde: nicht für einen
    /// Link und nicht beim Start durch die Anmeldung.
    public static func showsSettings(receivedLink: Bool, launchedAtLogin: Bool) -> Bool {
        !receivedLink && !launchedAtLogin
    }
}

extension Config {
    /// Kann ein Link mit dieser Konfiguration das Auswahlfenster öffnen? Zählt nur, was gilt: aktive,
    /// freigegebene Regeln, die Standardaktion und die Aktion der Safari-Erweiterung.
    public var canPrompt: Bool {
        func prompts(_ action: Action) -> Bool { if case .prompt = action { true } else { false } }
        if prompts(defaultAction) { return true }
        if let fallback = extensionSettings?.fallbackAction, prompts(fallback) { return true }
        return rules.contains { stored in
            guard let rule = stored.effective, rule.enabled else { return false }
            return prompts(rule.action)
        }
    }
}
