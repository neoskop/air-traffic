import Foundation

/// Wie dringend die Regel-Liste nach einer Änderung der Konfiguration neu aufgebaut werden muss.
///
/// Tippen im Editor ändert je Zeichen Name, Bedingungswerte, Umschreibungen oder Test-URL. Die Liste zeigt
/// davon nur eine Zusammenfassung und darf kurz nachziehen; alles, was Zeilen, Reihenfolge, Zustand oder
/// Freigabe betrifft, muss sofort stimmen.
public enum RuleListRefresh: Sendable, Equatable {
    /// Die Liste zeigt nichts davon.
    case none
    /// Nur Text innerhalb von Regeln: darf bis zu einer Tipppause warten.
    case deferred
    case immediate

    public static func needed(from old: Config, to new: Config) -> RuleListRefresh {
        guard old.defaultAction == new.defaultAction, old.extensionSettings == new.extensionSettings,
              old.rules.count == new.rules.count
        else { return .immediate }
        if old.rules == new.rules { return .none }
        let onlyText = zip(old.rules, new.rules).allSatisfy { a, b in
            a.id == b.id && a.enabled == b.enabled && a.action == b.action && a.pendingChange == b.pendingChange
        }
        return onlyText ? .deferred : .immediate
    }
}
