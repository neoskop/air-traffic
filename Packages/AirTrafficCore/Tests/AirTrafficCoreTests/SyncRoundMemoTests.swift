import Foundation
import Testing
@testable import AirTrafficCore

private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

@Suite("iCloud-Sync: unveränderte Runden")
struct SyncRoundMemoTests {
    private let config = Config(
        browsers: [AppRef(path: "/Applications/Safari.app")],
        rules: [Rule(name: "Eins"), Rule(name: "Zwei")]
    )

    private var memo: SyncRoundMemo { SyncRoundMemo(remoteFingerprint: "abc", config: config, completedAt: t0) }

    private func covers(
        _ change: (inout Config) -> Void = { _ in }, fingerprint: String? = "abc", conflicts: Bool = false, after: TimeInterval = 300
    ) -> Bool {
        var next = config
        change(&next)
        return memo.covers(config: next, remoteFingerprint: fingerprint, hasConflicts: conflicts, now: t0.addingTimeInterval(after))
    }

    @Test func unchangedStateIsCovered() {
        #expect(covers())
        #expect(covers({ $0.browsers = [] }), "Browserliste wird nicht synchronisiert")
        #expect(covers({ $0.assistant = AssistantSettings(model: "x") }), "KI-Assistent wird nicht synchronisiert")
    }

    @Test func everySyncedChangeNeedsAFullRound() {
        #expect(!covers({ $0.rules[0].name = "Eins!" }))
        #expect(!covers({ $0.rules.swapAt(0, 1) }))
        #expect(!covers({ $0.defaultAction = .prompt(.running) }))
        #expect(!covers({ $0.extensionSettings = ExtensionSettings(applyRules: false) }))
        #expect(!covers({ $0.appearance = .dark }))
    }

    @Test func remoteChangeConflictOrAgeNeedsAFullRound() {
        #expect(!covers(fingerprint: "def"))
        #expect(!covers(fingerprint: nil), "Datei gelöscht")
        #expect(!covers(conflicts: true))
        #expect(!covers(after: SyncRoundMemo.maxAge))
        #expect(!covers(after: -1), "Uhr zurückgestellt")
    }

    /// Welcher Fingerabdruck nach der Runde gilt – ein falscher würde fremde Änderungen überspringen.
    @Test func fingerprintAfterARound() {
        func after(read: String?, _ written: SyncFileStore.SaveOutcome?) -> String? {
            SyncRoundMemo(readFingerprint: read, written: written, config: config, completedAt: t0)?.remoteFingerprint
        }
        #expect(after(read: "alt", nil) == "alt", "nichts geschrieben")
        #expect(after(read: "alt", .saved(fingerprint: "neu")) == "neu", "eigenes Schreiben")
        #expect(after(read: nil, .saved(fingerprint: "neu")) == "neu", "Datei neu angelegt")
        #expect(after(read: "alt", .conflict) == nil, "anderer Mac war schneller")
        #expect(after(read: nil, nil) == nil)
    }

    /// Die Annahme hinter dem Überspringen: Gleicher Stand auf beiden Seiten → der Merge ändert nichts.
    @Test func coveredRoundWouldChangeNothing() throws {
        let device = SyncDevice(deviceID: UUID(), name: "A")
        let first = SyncEngine.sync(
            config: config, state: SyncState(enabled: true, deviceID: device.deviceID), remote: [], device: device, now: t0
        )
        for after in [1, 300, SyncRoundMemo.maxAge - 1] {
            let now = t0.addingTimeInterval(after)
            #expect(memo.covers(config: first.config, remoteFingerprint: "abc", hasConflicts: false, now: now))
            let again = SyncEngine.sync(
                config: first.config, state: first.state, remote: [first.document], device: device, now: now
            )
            #expect(!again.localChanged)
            #expect(!again.remoteChanged)
            #expect(again.state.rules == first.state.rules)
            #expect(again.state.deleted == first.state.deleted)
        }
    }

    /// Unveränderte Regeln behalten ihren Zeitpunkt, geänderte bekommen den aktuellen.
    @Test func timestampsFollowTheHash() {
        let device = SyncDevice(deviceID: UUID(), name: "A")
        let first = SyncEngine.sync(
            config: config, state: SyncState(enabled: true, deviceID: device.deviceID), remote: [], device: device, now: t0
        )
        var changed = first.config
        changed.rules[1].name = "Zwei!"
        let later = t0.addingTimeInterval(60)
        let second = SyncEngine.sync(config: changed, state: first.state, remote: [first.document], device: device, now: later)
        #expect(second.state.rules[changed.rules[0].id] == first.state.rules[changed.rules[0].id])
        #expect(second.state.rules[changed.rules[1].id]?.modifiedAt == later)
        #expect(second.state.rules[changed.rules[1].id]?.hash == SyncEngine.hash(changed.rules[1]))
    }
}
