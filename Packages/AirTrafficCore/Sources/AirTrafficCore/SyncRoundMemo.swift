import Foundation

/// Merkt sich die letzte vollständige Sync-Runde. Sind `sync.json` und der lokale Stand seitdem gleich,
/// käme beim Merge wieder dasselbe heraus: Die Runde darf nach dem Lesen enden, ohne zu mergen und ohne den
/// Sync-Zustand zu schreiben.
///
/// Gilt nur im Speicher: Die erste Runde nach dem Start ist immer vollständig. Nach `maxAge` ebenfalls, weil
/// Tombstones mit der Zeit verfallen.
public struct SyncRoundMemo: Sendable, Equatable {
    public static let maxAge: TimeInterval = 24 * 60 * 60

    /// Fingerabdruck von `sync.json` nach der Runde.
    public var remoteFingerprint: String
    /// Lokaler Stand nach der Runde.
    public var config: Config
    public var completedAt: Date

    public init(remoteFingerprint: String, config: Config, completedAt: Date) {
        self.remoteFingerprint = remoteFingerprint
        self.config = config
        self.completedAt = completedAt
    }

    /// Nach einer vollständigen Runde. `readFingerprint` = Stand beim Lesen, `written` = Ausgang des eigenen
    /// Schreibens (nil = nichts zu schreiben). Nach eigenem Schreiben gilt dessen Fingerabdruck: Die Runde, die
    /// das Schreiben über die Ordnerbeobachtung selbst auslöst, liest dann nur noch. Nil = die nächste Runde
    /// muss vollständig laufen (fremder Stand dazwischen oder keine Datei).
    public init?(
        readFingerprint: String?, written: SyncFileStore.SaveOutcome?, config: Config, completedAt: Date
    ) {
        let fingerprint: String? = switch written {
        case .saved(let fingerprint): fingerprint
        case .conflict: nil
        case nil: readFingerprint
        }
        guard let fingerprint else { return nil }
        self.init(remoteFingerprint: fingerprint, config: config, completedAt: completedAt)
    }

    /// Hat sich seit der Runde nichts geändert, was der Merge sieht?
    public func covers(config other: Config, remoteFingerprint: String?, hasConflicts: Bool, now: Date) -> Bool {
        let age = now.timeIntervalSince(completedAt)
        return !hasConflicts
            && remoteFingerprint == self.remoteFingerprint
            && age >= 0 && age < SyncRoundMemo.maxAge
            // Browserliste und KI-Assistent gehören nicht zum Sync.
            && config.rules == other.rules
            && config.defaultAction == other.defaultAction
            && config.extensionSettings == other.extensionSettings
            && config.appearance == other.appearance
    }
}
