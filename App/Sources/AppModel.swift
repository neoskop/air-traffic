import AirTrafficCore
import AppKit
import Observation
import SwiftUI

/// Tabs des Einstellungsfensters in Toolbar-Reihenfolge.
enum SettingsTab: Hashable, CaseIterable {
    case general, browsers, rules, safari, cli, updates

    var label: String {
        switch self {
        case .general: "Allgemein"
        case .browsers: "Browser"
        case .rules: "Regeln"
        case .safari: "Safari"
        case .cli: "CLI & MCP"
        case .updates: "Updates"
        }
    }

    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .browsers: "globe"
        case .rules: "point.topleft.down.to.point.bottomright.curvepath"
        case .safari: "safari"
        case .cli: "terminal"
        case .updates: "arrow.triangle.2.circlepath"
        }
    }
}

/// Hält die Konfiguration und speichert Änderungen debounced (300 ms).
@MainActor
@Observable
final class AppModel {
    let store: ConfigStore

    var config: Config {
        didSet {
            if config != oldValue, !isApplyingExternalChange { scheduleSave() }
            if config.appearance != oldValue.appearance { applyAppearanceIfEnabled() }
            switch RuleListRefresh.needed(from: oldValue, to: config) {
            case .none: break
            case .deferred: refreshRuleListSoon()
            case .immediate: refreshRuleList()
            }
        }
    }

    /// Letzter Lade-/Speicherfehler für die Anzeige in den Einstellungen.
    var problem: String?

    // MARK: Änderungen von außen

    /// Hinweis „Regeln wurden von außen geändert und neu geladen.“ (orange Zeile, 6 s oder Klick).
    private(set) var showsExternalChangeNotice = false
    /// Zusammenfassung, wenn der Hinweis von iCloud-Sync stammt; `nil` = Änderung von außen (CLI/MCP, Hand).
    private(set) var externalChangeSyncSummary: String?
    /// Zählt Neuladen von außen.
    private(set) var externalReloadCount = 0
    /// Zählt nur Neuladen, bei denen sich die ausgewählte Regel geändert hat (bzw. Import „Ersetzen“);
    /// der Regel-Editor baut seinen eigenen Zustand nur dann neu auf.
    private(set) var editorResetCount = 0
    /// Fingerabdruck der zuletzt geladenen/gespeicherten Datei; Grundlage der Konfliktentscheidung.
    @ObservationIgnored private var knownFingerprint: String?
    @ObservationIgnored private var isApplyingExternalChange = false
    @ObservationIgnored private var watcher: ConfigFileWatcher?
    @ObservationIgnored private var noticeTask: Task<Void, Never>?
    /// Nach jeder Übernahme einer Änderung von außen: macOS-Mitteilung. Setzt der AppDelegate.
    @ObservationIgnored var onExternalChange: ((Config) -> Void)?
    /// Nach Übernahme eines Stands aus iCloud: macOS-Mitteilung mit Zusammenfassung. Setzt der AppDelegate.
    @ObservationIgnored var onSyncedChange: ((Config, String) -> Void)?
    /// Nach eigenem Speichern (`external == false`) und nach Übernahme einer Änderung von außen
    /// (`external == true`), nicht nach `adoptSynced`: Anstoß für iCloud-Sync. Setzt der AppDelegate.
    @ObservationIgnored var onDiskStateChanged: ((_ external: Bool) -> Void)?
    /// Fingerabdruck des Stands, der zuletzt vor einem iCloud-Sync gesichert wurde – derselbe Stand wird
    /// nicht bei jedem neuen Versuch erneut gesichert.
    @ObservationIgnored private var lastSyncBackupFingerprint: String?
    /// iCloud-Sync; `nil` in `--snapshot` und Debug-Schaltern (Abschnitt zeigt dann „Aus“).
    @ObservationIgnored weak var iCloudSync: ICloudSync?

    /// Ausgewählter Tab im Einstellungsfenster (z. B. Sprung zu „Allgemein“ aus dem Regel-Editor).
    var settingsTab: SettingsTab = .general

    /// Ausgewählte Regel im Tab „Regeln“ (bleibt beim Tab-Wechsel erhalten).
    var selectedRuleID: UUID?

    // MARK: Suche und URL-Prüfung der Regel-Liste

    /// Inhalt des Suchfelds im Tab „Regeln“: Text oder zu prüfende URL.
    var ruleQuery = "" {
        didSet {
            // „Als Text suchen“ gilt nur für den Inhalt, für den es gewählt wurde.
            if ruleQueryForcedText != nil, ruleQueryForcedText != ruleQuery { ruleQueryForcedText = nil }
            resetRuleCheckIfInactive()
            if ruleQuery != oldValue { refreshRuleList() }
        }
    }

    /// Inhalt, für den „Als Text suchen“ gewählt wurde; nil = automatische Erkennung.
    var ruleQueryForcedText: String? {
        didSet {
            resetRuleCheckIfInactive()
            if ruleQueryForcedText != oldValue { refreshRuleList() }
        }
    }

    /// Prüfmodus: „Alle Regeln“ statt „Nur Treffer“.
    var ruleCheckShowsAll = false {
        didSet { if ruleCheckShowsAll != oldValue { refreshRuleList() } }
    }
    /// Simulation im Prüfmodus (Quell-App, Modifier); gilt für Liste und Editor.
    var ruleCheckSource = "" {
        didSet { if ruleCheckSource != oldValue { refreshRuleList() } }
    }
    var ruleCheckModifiers: ModifierSet = [] {
        didSet { if ruleCheckModifiers != oldValue { refreshRuleList() } }
    }

    /// Geprüfte URL, wenn das Suchfeld eine vollständige URL enthält und nicht als Text erzwungen ist.
    var ruleCheckURL: URL? {
        ruleQueryForcedText == ruleQuery ? nil : RuleCheck.url(from: ruleQuery)
    }

    var ruleCheckContext: LinkContext {
        let id = ruleCheckSource.trimmingCharacters(in: .whitespaces)
        return LinkContext(sourceBundleIdentifier: id.isEmpty ? nil : id, modifiers: ruleCheckModifiers)
    }

    /// Verlassen des Prüfmodus setzt Ansicht und Simulation zurück.
    private func resetRuleCheckIfInactive() {
        guard ruleCheckURL == nil else { return }
        if ruleCheckShowsAll { ruleCheckShowsAll = false }
        if !ruleCheckSource.isEmpty { ruleCheckSource = "" }
        if !ruleCheckModifiers.isEmpty { ruleCheckModifiers = [] }
    }

    /// `false` = nichts speichern (`--snapshot`); die Konfiguration bleibt unangetastet.
    @ObservationIgnored let persists: Bool

    /// `true` = `config.appearance` steuert `NSApp.appearance`. Aus in `--snapshot`,
    /// das die Darstellung selbst setzt.
    @ObservationIgnored var appliesAppearance = false {
        didSet { applyAppearanceIfEnabled() }
    }

    /// Schlüsselbund-Ablage des OpenRouter-Keys.
    @ObservationIgnored let keyStore: any APIKeyStore
    /// Key vorhanden (Schlüsselbund oder `OPENROUTER_API_KEY`); ohne Inhalt zu lesen.
    private(set) var hasAssistantKey = false

    /// Ergebnis der Binärsuche je CLI; fehlt = noch nicht gesucht.
    private(set) var cliStatus: [AssistantCLI: CLIStatus] = [:]
    @ObservationIgnored let cliLocator: CLILocator

    /// Sparkle-Updater; `nil` in `--snapshot` und Debug-Schaltern.
    @ObservationIgnored var updates: UpdateController?

    /// Start bei der Anmeldung; `nil` in `--snapshot`, Debug-Schaltern und mit Test-Datei. Fragt das System ab,
    /// deshalb erst kurz nach dem App-Start oder beim Öffnen der Einstellungen angelegt.
    @ObservationIgnored private(set) lazy var loginItem: LoginItem? =
        persists && !ConfigStore.usesTestFile() ? LoginItem() : nil

    @ObservationIgnored private var saveTask: Task<Void, Never>?

    /// Die Datei ließ sich beim Start nicht laden und darf nicht überschrieben werden (neuere Version,
    /// nicht lesbar): Es wird nichts gespeichert, bis ein Stand von der Platte übernommen wurde.
    @ObservationIgnored private(set) var isReadOnly = false

    init(
        store: ConfigStore,
        keyStore: any APIKeyStore = KeychainAPIKeyStore(),
        cliLocator: CLILocator = .system,
        persists: Bool = true
    ) {
        self.store = store
        self.keyStore = keyStore
        self.cliLocator = cliLocator
        self.persists = persists
        do {
            if let loaded = try store.loadSnapshot() {
                config = loaded.config
                knownFingerprint = loaded.fingerprint
                Log.config.info("Konfiguration geladen: \(store.fileURL.path, privacy: .public)")
                // Regeln ohne `id`: vergebene IDs sofort zurückschreiben, damit sie stabil bleiben.
                if loaded.hasRulesWithoutID { saveNow() }
            } else {
                config = AppModel.firstRunConfig()
                Log.config.info("Erster Start – Browser erkannt: \(self.config.browsers.count)")
                saveNow()
            }
        } catch where !persists {
            config = AppModel.firstRunConfig()
            problem = "Konfiguration war nicht lesbar (\(error.localizedDescription))."
        } catch {
            Log.config.error("Konfiguration nicht lesbar: \(String(describing: error), privacy: .private)")
            config = AppModel.firstRunConfig()
            switch ConfigStore.loadFailure(for: error) {
            case .corrupt:
                // Defekte Datei sichern statt überschreiben.
                let backup = store.fileURL.deletingPathExtension()
                    .appendingPathExtension("broken-\(Int(Date().timeIntervalSince1970)).json")
                do {
                    try FileManager.default.moveItem(at: store.fileURL, to: backup)
                    problem = "Konfiguration war nicht lesbar (\(error.localizedDescription)). Gesichert als \(backup.lastPathComponent); Air Traffic startet ohne Regeln."
                    saveNow()
                } catch let moveError {
                    isReadOnly = true
                    problem = "Konfiguration ist nicht lesbar (\(error.localizedDescription)) und ließ sich nicht sichern (\(moveError.localizedDescription)). Es gelten keine Regeln, und Änderungen werden nicht gespeichert."
                }
            case .newerSchema(let version):
                isReadOnly = true
                problem = "Konfiguration stammt von einer neueren Air-Traffic-Version (Schema \(version)). Bitte Air Traffic aktualisieren. Bis dahin gelten keine Regeln, und Änderungen werden nicht gespeichert."
            case .unreadable:
                isReadOnly = true
                problem = "Konfiguration konnte nicht gelesen werden (\(error.localizedDescription)). Es gelten keine Regeln, und Änderungen werden nicht gespeichert."
            }
        }
        ruleCheck.onChange = { [weak self] in self?.refreshRuleList() }
        refreshRuleList()
        refreshAssistantKey()
        if persists {
            watcher = ConfigFileWatcher(fileURL: store.fileURL) { [weak self] in self?.checkForExternalChange() }
        }
    }

    /// Erster Start: installierte Browser erkennen, Auswahl zeigen, keine Regeln.
    static func firstRunConfig() -> Config {
        Config(browsers: Apps.installedBrowsers(), rules: [], defaultAction: .prompt(.all))
    }

    /// Browserliste ohne Air Traffic selbst; leer → installierte Browser.
    var effectiveBrowsers: [AppRef] {
        let list = config.browsers.filter { !Apps.isSelf($0) }
        return list.isEmpty ? Apps.installedBrowsers() : list
    }

    func rule(withID id: UUID?) -> Rule? {
        guard let index = ruleIndex(id) else { return nil }
        return config.rules[index]
    }

    // MARK: Regeln per ID

    /// Aktueller Stand für Bindungen: Wer hiermit liest, wird nicht bei jeder Änderung an `config` neu gebaut.
    func untrackedRule(_ id: UUID) -> Rule? { _config.rules.first { $0.id == id } }

    @ObservationIgnored private var indexCache: (rules: [Rule], index: [UUID: Int])?

    /// Index einer Regel über ein zwischengespeichertes `id → index`-Dictionary.
    func ruleIndex(_ id: UUID?) -> Int? {
        guard let id else { return nil }
        let rules = config.rules
        if let cache = indexCache, cache.rules == rules { return cache.index[id] }
        let index = Dictionary(rules.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { a, _ in a })
        indexCache = (rules, index)
        return index[id]
    }

    /// Ändert die Regel mit dieser ID (nicht über einen Index, der inzwischen woanders hinzeigt).
    func updateRule(_ id: UUID, _ change: (inout Rule) -> Void) {
        guard let index = ruleIndex(id) else { return }
        var rule = config.rules[index]
        change(&rule)
        guard rule != config.rules[index] else { return }
        config.rules[index] = rule
    }

    // MARK: Liste im Tab „Regeln“

    /// Sichtbare Zeilen samt URL-Prüfung und allem, was die Seitenleiste sonst aus der Konfiguration braucht.
    ///
    /// Gespeicherter Stand statt Berechnung im `body`: Die Seitenleiste hängt so nur von diesem Wert ab und
    /// nicht von jedem Zeichen, das im Editor getippt wird. Struktur (Zeilen, Reihenfolge, An/Aus, Aktion,
    /// Freigabe) stimmt immer sofort, reine Textänderungen ziehen nach einer kurzen Tipppause nach.
    private(set) var ruleList = RuleListState()
    /// Tipppause, nach der die Liste reine Textänderungen übernimmt.
    static let ruleListDelay: Duration = .milliseconds(150)
    @ObservationIgnored private var ruleListTask: Task<Void, Never>?
    /// Neu angelegte Regel, die nach der laufenden Prüfung sichtbar bleiben soll.
    @ObservationIgnored private var ruleToReveal: UUID?
    @ObservationIgnored private let ruleCheck = LiveEvaluation<RuleCheckInput, RuleCheckResult> { $0.result(budget: $1) }

    private func refreshRuleListSoon() {
        ruleListTask?.cancel()
        ruleListTask = Task { [weak self] in
            try? await Task.sleep(for: AppModel.ruleListDelay)
            guard !Task.isCancelled else { return }
            self?.refreshRuleList()
        }
    }

    private func refreshRuleList() {
        ruleListTask?.cancel()
        ruleListTask = nil
        let next: RuleListState
        if let url = ruleCheckURL {
            let check = ruleCheck.value(for: RuleCheckInput(url: url, context: ruleCheckContext, config: config))
            next = RuleListState.checking(config, result: check.latest, isPending: check.isPending, showsAll: ruleCheckShowsAll)
        } else {
            ruleCheck.reset()
            ruleToReveal = nil
            next = RuleListState.searching(config, query: ruleQuery)
        }
        if next != ruleList { ruleList = next }
        if !next.isCheckPending, let id = ruleToReveal {
            ruleToReveal = nil
            if !next.contains(id) { ruleCheckShowsAll = true }
        }
    }

    /// Übernimmt noch ausstehende Textänderungen in die Liste, bevor sich etwas auf ihre Zeilen stützt.
    private func flushRuleList() {
        if ruleListTask != nil { refreshRuleList() }
    }

    /// Sorgt dafür, dass die Regel in der Liste steht: im Prüfmodus notfalls über „Alle Regeln“ (bei
    /// laufender Prüfung nach deren Ergebnis), sonst durch Leeren der Suche.
    func revealInRuleList(_ id: UUID) {
        flushRuleList()
        if ruleList.isCheckPending {
            ruleToReveal = id
        } else if !ruleList.contains(id) {
            if ruleCheckURL != nil { ruleCheckShowsAll = true } else { ruleQuery = "" }
        }
    }

    /// Nächste Auswahl nach dem Entfernen: aus den sichtbaren Regeln.
    private func selectionAfterRemoving(_ id: UUID) -> UUID? {
        flushRuleList()
        return RuleListEditing.selection(afterRemoving: id, visible: ruleList.rows.map(\.id))
    }

    // MARK: Löschen, Duplizieren, Umsortieren mit Rückgängig

    /// Löscht die Regel; vorher Sicherung des Stands. Rückgängig über den UndoManager des Fensters.
    func deleteRule(_ id: UUID, undoManager: UndoManager?) {
        guard let index = ruleIndex(id) else { return }
        backupBeforeDelete()
        let rule = config.rules[index]
        let next = selectedRuleID == id ? selectionAfterRemoving(id) : selectedRuleID
        config.rules.remove(at: index)
        selectedRuleID = next
        registerUndo(undoManager, name: "Regel löschen") { model, undo in
            RuleListEditing.reinsert(rule, at: index, into: &model.config.rules)
            model.selectedRuleID = rule.id
            model.registerUndo(undo, name: "Regel löschen") { model, redo in model.deleteRule(rule.id, undoManager: redo) }
        }
    }

    /// Kopie hinter der Regel bzw. an `index`; wird ausgewählt.
    func insertRule(_ rule: Rule, at index: Int, undoManager: UndoManager?, actionName: String) {
        RuleListEditing.reinsert(rule, at: index, into: &config.rules)
        selectedRuleID = rule.id
        registerUndo(undoManager, name: actionName) { model, undo in
            let previous = model.selectedRuleID == rule.id ? model.selectionAfterRemoving(rule.id) : model.selectedRuleID
            model.config.rules.removeAll { $0.id == rule.id }
            model.selectedRuleID = previous
            model.registerUndo(undo, name: actionName) { model, redo in
                model.insertRule(rule, at: index, undoManager: redo, actionName: actionName)
            }
        }
    }

    func moveRules(fromOffsets from: IndexSet, toOffset to: Int, undoManager: UndoManager?) {
        let before = config.rules.map(\.id)
        config.rules.move(fromOffsets: from, toOffset: to)
        registerReorderUndo(undoManager, restoring: before)
    }

    private func registerReorderUndo(_ undoManager: UndoManager?, restoring order: [UUID]) {
        registerUndo(undoManager, name: "Regeln umsortieren") { model, undo in
            let current = model.config.rules.map(\.id)
            model.config.rules = RuleListEditing.reorder(model.config.rules, to: order)
            model.registerReorderUndo(undo, restoring: current)
        }
    }

    /// Undo-Schritt, der beim Ausführen den Gegenschritt (Wiederholen) selbst registriert.
    private func registerUndo(
        _ undoManager: UndoManager?, name: String, _ action: @escaping @MainActor (AppModel, UndoManager) -> Void
    ) {
        guard let undoManager else { return }
        undoManager.registerUndo(withTarget: self) { model in
            MainActor.assumeIsolated { action(model, undoManager) }
        }
        undoManager.setActionName(name)
    }

    private func backupBeforeDelete() {
        guard persists, !isReadOnly else { return }
        do {
            try store.writeBackup(of: config)
        } catch {
            Log.config.error("Sicherung vor dem Löschen fehlgeschlagen: \(String(describing: error), privacy: .private)")
        }
    }

    // MARK: Speichern

    private func scheduleSave() {
        guard persists, !isReadOnly else { return }
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            self?.saveNow()
        }
    }

    func flushPendingSave() {
        guard saveTask != nil else { return }
        saveTask?.cancel()
        saveNow()
    }

    /// Koordiniert und atomar; wurde die Datei inzwischen von außen geändert, wird nicht
    /// überschrieben, sondern neu geladen.
    private func saveNow() {
        saveTask = nil
        guard persists, !isReadOnly else { return }
        switch persist() {
        case .saved:
            onDiskStateChanged?(false)
        case .conflict(let current):
            Log.config.info("Speichern übersprungen: Konfiguration wurde von außen geändert")
            applyExternal(current)
        case .failed:
            break
        }
    }

    private enum PersistOutcome {
        case saved
        case conflict(ConfigSnapshot)
        /// Fehler steht in `problem`.
        case failed
    }

    /// Schreibt `config` über den Konflikt-Speicherweg (`save(_:ifUnchangedSince:)`).
    private func persist() -> PersistOutcome {
        do {
            switch try store.save(config, ifUnchangedSince: knownFingerprint) {
            case .saved(let fingerprint):
                knownFingerprint = fingerprint
                if problem?.hasPrefix("Speichern") == true || problem?.hasPrefix("Von außen") == true { problem = nil }
                return .saved
            case .conflict(let current):
                return .conflict(current)
            case .conflictUnreadable(let message):
                problem = "Von außen geändert, aber nicht lesbar (\(message)) – deine Änderung wurde nicht gespeichert."
                Log.config.error("Speichern übersprungen: Datei von außen geändert und nicht lesbar")
                return .failed
            }
        } catch {
            problem = "Speichern fehlgeschlagen: \(error.localizedDescription)"
            Log.config.error("Speichern fehlgeschlagen: \(String(describing: error), privacy: .private)")
            return .failed
        }
    }

    // MARK: iCloud-Sync

    /// Ergebnis von `adoptSynced`.
    enum SyncAdoption: Equatable {
        case saved
        /// Konfiguration wurde inzwischen von außen geändert; dieser Stand ist jetzt übernommen.
        case conflict
        /// Nicht gesichert oder nicht gespeichert; Text für den Sync-Status.
        case failed(String)
    }

    /// Übernimmt einen Stand aus iCloud und speichert ihn sofort über den Konflikt-Speicherweg; vorher
    /// wird der bisherige Stand gesichert (derselbe Stand nur einmal). Bei allem außer `.saved` bricht der
    /// Aufrufer die Runde ab.
    func adoptSynced(_ synced: Config, summary: String) -> SyncAdoption {
        guard persists, !isReadOnly else { return .failed("Konfiguration ist schreibgeschützt.") }
        saveTask?.cancel()
        saveTask = nil
        let previous = config
        do {
            let fingerprint = ConfigStore.fingerprint(try ConfigStore.encode(previous))
            if fingerprint != lastSyncBackupFingerprint {
                try store.writeBackup(of: previous)
                lastSyncBackupFingerprint = fingerprint
            }
        } catch {
            Log.config.error("Sicherung vor iCloud-Sync fehlgeschlagen: \(String(describing: error), privacy: .private)")
            return .failed("Sicherung vor dem Sync fehlgeschlagen: \(error.localizedDescription)")
        }
        let selectedBefore = rule(withID: selectedRuleID)
        isApplyingExternalChange = true
        config = synced
        isApplyingExternalChange = false
        switch persist() {
        case .saved:
            break
        case .conflict(let current):
            Log.config.info("iCloud-Stand nicht gespeichert: Konfiguration wurde inzwischen von außen geändert")
            applyExternal(current)
            return .conflict
        case .failed:
            // Zurück auf den Stand der Platte; der nächste Sync versucht es erneut.
            isApplyingExternalChange = true
            config = previous
            isApplyingExternalChange = false
            return .failed(problem ?? "Speichern fehlgeschlagen.")
        }
        if let id = selectedRuleID, ruleIndex(id) == nil { selectedRuleID = nil }
        externalReloadCount += 1
        if rule(withID: selectedRuleID) != selectedBefore { editorResetCount += 1 }
        Log.config.info("Regeln über iCloud aktualisiert: \(summary, privacy: .public), wartend: \(self.pendingRuleCount)")
        showExternalChangeNotice(syncSummary: summary)
        onSyncedChange?(config, summary)
        return .saved
    }

    // MARK: Änderungen von außen

    /// Nach einer Datei-Benachrichtigung: eigene Speichervorgänge (gleicher Fingerabdruck) ignorieren.
    func checkForExternalChange() {
        guard persists else { return }
        let data: Data?
        do {
            data = try store.coordinatedData()
        } catch {
            Log.config.error("Konfiguration nicht lesbar: \(String(describing: error), privacy: .private)")
            return
        }
        guard ConfigSync.changeDecision(known: knownFingerprint, current: data.map(ConfigStore.fingerprint)) == .reload,
              let data
        else { return }
        do {
            applyExternal(try ConfigSnapshot(data: data))
        } catch {
            // Nicht übernehmen und nicht überschreiben: Speichern meldet den Konflikt, bis die Datei wieder gültig ist.
            problem = "Von außen geändert, aber nicht lesbar (\(error.localizedDescription))."
            Log.config.error("Externe Änderung nicht lesbar: \(String(describing: error), privacy: .private)")
        }
    }

    /// Übernimmt den Stand von der Platte; eine ausstehende eigene Änderung verfällt.
    private func applyExternal(_ snapshot: ConfigSnapshot) {
        saveTask?.cancel()
        saveTask = nil
        knownFingerprint = snapshot.fingerprint
        let selectedBefore = rule(withID: selectedRuleID)
        isApplyingExternalChange = true
        config = snapshot.config
        isApplyingExternalChange = false
        if let id = selectedRuleID, ruleIndex(id) == nil { selectedRuleID = nil }
        if problem?.hasPrefix("Von außen") == true { problem = nil }
        // Ein lesbarer Stand von der Platte beendet den Nur-Lese-Zustand nach einem Ladefehler.
        if isReadOnly {
            isReadOnly = false
            problem = nil
        }
        externalReloadCount += 1
        // Editor nur neu aufbauen, wenn sich die ausgewählte Regel geändert hat.
        if rule(withID: selectedRuleID) != selectedBefore { editorResetCount += 1 }
        // Regeln ohne `id` (von Hand bearbeitet): vergebene IDs zurückschreiben.
        if snapshot.hasRulesWithoutID { scheduleSave() }
        Log.config.info("Konfiguration von außen geändert und neu geladen, wartend: \(self.pendingRuleCount)")
        showExternalChangeNotice(syncSummary: nil)
        onExternalChange?(config)
        onDiskStateChanged?(true)
    }

    private func showExternalChangeNotice(syncSummary: String?) {
        externalChangeSyncSummary = syncSummary
        showsExternalChangeNotice = true
        noticeTask?.cancel()
        noticeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(6))
            guard !Task.isCancelled else { return }
            self?.showsExternalChangeNotice = false
        }
    }

    func dismissExternalChangeNotice() {
        noticeTask?.cancel()
        showsExternalChangeNotice = false
    }

    // MARK: Freigabe

    /// Regeln, die auf Freigabe warten.
    var pendingRuleCount: Int { RuleApproval.pendingCount(in: config) }

    /// Erste wartende Regel (Sprung aus der Mitteilung).
    var firstPendingRuleID: UUID? { config.rules.first(where: \.isPendingApproval)?.id }

    /// „Freigeben“: Änderung gilt ab sofort.
    func approveRule(_ id: UUID) {
        guard let index = config.rules.firstIndex(where: { $0.id == id }) else { return }
        config.rules[index] = RuleApproval.approve(config.rules[index])
        Log.config.info("Regel freigegeben: \(self.config.rules[index].name, privacy: .public)")
    }

    /// „Verwerfen“: neu angelegt → löschen (mit Sicherung), geändert → zuletzt freigegebenen Stand
    /// wiederherstellen. Rückgängig über den UndoManager des Fensters.
    func discardPendingChange(_ id: UUID, undoManager: UndoManager? = nil) {
        guard let index = ruleIndex(id) else { return }
        let original = config.rules[index]
        if let restored = RuleApproval.discard(original) {
            config.rules[index] = restored
        } else {
            backupBeforeDelete()
            // Nächste Auswahl aus den sichtbaren Regeln.
            let next = selectedRuleID == id ? selectionAfterRemoving(id) : selectedRuleID
            config.rules.remove(at: index)
            selectedRuleID = next
        }
        registerUndo(undoManager, name: "Änderung verwerfen") { model, undo in
            if let current = model.ruleIndex(id) {
                model.config.rules[current] = original
            } else {
                RuleListEditing.reinsert(original, at: index, into: &model.config.rules)
            }
            model.selectedRuleID = id
            model.registerUndo(undo, name: "Änderung verwerfen") { model, redo in
                model.discardPendingChange(id, undoManager: redo)
            }
        }
        Log.config.info("Änderung von außen verworfen: \(original.name, privacy: .public)")
    }

    // MARK: Darstellung

    /// Picker in Allgemein → „Darstellung“; `.system` landet als `nil` in der Config.
    var appearance: AppAppearance {
        get { config.effectiveAppearance }
        set { config.appearance = newValue }
    }

    /// Gilt für alle Fenster der App, auch das Auswahlfenster, Sheets, Popover und Alerts.
    private func applyAppearanceIfEnabled() {
        guard appliesAppearance else { return }
        NSApp.appearance = switch config.effectiveAppearance {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }

    // MARK: KI-Assistent

    func refreshAssistantKey() {
        let env = ProcessInfo.processInfo.environment[APIKeyResolver.environmentKey] ?? ""
        hasAssistantKey = keyStore.hasKey() || !env.trimmingCharacters(in: .whitespaces).isEmpty
    }

    func saveAssistantKey(_ key: String) throws {
        try keyStore.saveKey(key.trimmingCharacters(in: .whitespacesAndNewlines))
        refreshAssistantKey()
    }

    func deleteAssistantKey() throws {
        try keyStore.deleteKey()
        refreshAssistantKey()
    }

    // MARK: Anbieter

    var assistantProvider: AssistantProvider { config.assistantProvider }

    /// Ändert die Assistenz-Einstellungen; alles auf Standard → Abschnitt fällt aus der Config.
    func updateAssistant(_ change: (inout AssistantSettings) -> Void) {
        var settings = config.assistant ?? AssistantSettings()
        change(&settings)
        let normalized = settings.normalized()
        config.assistant = normalized.isEmpty ? nil : normalized
    }

    // MARK: Safari-Erweiterung

    var extensionSettings: ExtensionSettings { config.extensionSettings ?? ExtensionSettings() }

    /// Ändert das Verhalten für Links aus der Erweiterung; alles auf Standard → Abschnitt fällt aus der Config.
    func updateExtensionSettings(_ change: (inout ExtensionSettings) -> Void) {
        var settings = extensionSettings
        change(&settings)
        config.extensionSettings = settings.isDefault ? nil : settings
    }

    /// OpenRouter: Key vorhanden; CLI: Binärdatei gefunden (Cache oder schnelle Suche ohne Login-Shell).
    var assistantAvailable: Bool {
        guard let cli = assistantProvider.cli else { return hasAssistantKey }
        if cliStatus[cli]?.url != nil { return true }
        return cliLocator.locateWithoutShell(cli, configuredPath: config.assistant?.path(for: cli)) != nil
    }

    /// Vollständige Prüfung für den aktiven Anbieter (inkl. Login-Shell bei CLIs).
    func refreshAssistantAvailability() async {
        refreshAssistantKey()
        if let cli = assistantProvider.cli { await refreshCLIStatus(cli) }
    }

    /// Sucht die CLI (konfigurierter Pfad → feste Orte → Login-Shell) und liest ihre Version.
    func refreshCLIStatus(_ cli: AssistantCLI) async {
        let path = config.assistant?.path(for: cli)
        let url = await cliLocator.locate(cli, configuredPath: path)
        var version: String?
        if let url { version = await CLITransport.version(of: url) }
        // Pfad inzwischen geändert → Ergebnis verwerfen.
        guard config.assistant?.path(for: cli) == path else { return }
        cliStatus[cli] = CLIStatus(url: url, version: version)
    }

    /// Client für den Anbieter; wirft `LLMError.missingAPIKey` ohne OpenRouter-Key.
    func makeLLMClient(for provider: AssistantProvider) throws -> any LLMClient {
        switch provider {
        case .openRouter:
            return OpenRouterClient(apiKey: try APIKeyResolver.resolve(store: keyStore))
        case .claudeCLI:
            return ClaudeCLIClient(transport: transport(for: .claude))
        case .codexCLI:
            return CodexCLIClient(transport: transport(for: .codex))
        }
    }

    private func transport(for cli: AssistantCLI) -> CLITransport {
        // Gefundener Pfad zuerst, damit die Suche nicht bei jeder Anfrage läuft.
        let path = cliStatus[cli]?.url?.path(percentEncoded: false) ?? config.assistant?.path(for: cli)
        return CLITransport(cli: cli, configuredPath: path, locator: cliLocator)
    }

    /// Assistent für den aktiven Anbieter und dessen Modell.
    func makeRegexAssistant() throws -> RegexAssistant {
        let provider = assistantProvider
        return RegexAssistant(client: try makeLLMClient(for: provider), model: config.assistantModel(for: provider))
    }

    /// „Anbieter · Modell“ für das KI-Sheet.
    var assistantSubtitle: String {
        "\(assistantProvider.displayName) · \(config.assistantModelLabel(for: assistantProvider))"
    }

    // MARK: Import

    func applyImport(_ result: ImportResult, replace: Bool) {
        var next = config
        if replace {
            next.rules = result.config.rules
            next.defaultAction = result.config.defaultAction
            if !result.config.browsers.isEmpty { next.browsers = result.config.browsers }
        } else {
            next.rules += result.config.rules
            for browser in result.config.browsers where !next.browsers.contains(where: { $0.refersToSameApp(as: browser) }) {
                next.browsers.append(browser)
            }
        }
        config = next
        // „Ersetzen“: Auswahl und Editor zurücksetzen wie beim Neuladen von außen.
        if replace {
            if let id = selectedRuleID, ruleIndex(id) == nil { selectedRuleID = nil }
            editorResetCount += 1
        }
    }
}

/// Ergebnis der Binärsuche für eine CLI.
struct CLIStatus: Equatable {
    var url: URL?
    var version: String?
}

// MARK: - Zeilenmodelle der Regel-Liste

/// Eine sichtbare Zeile: Wert der Regel, Position und (im Prüfmodus) Status-Zeile.
struct RuleRowModel: Identifiable, Equatable {
    var rule: Rule
    var position: Int
    var checkLine: RuleCheckLine?
    var id: UUID { rule.id }
}

/// Vorab berechnete Seitenleiste: URL-Prüfung bzw. Textfilter, Zeilen in Anzeigereihenfolge.
struct RuleListState: Equatable {
    /// Ergebnis der URL-Prüfung; nil = Textsuche, oder es gibt noch keins (`isCheckPending`).
    var check: RuleCheckResult?
    /// Die URL-Prüfung läuft im Hintergrund; `check` und die Status-Zeilen sind bis dahin vom letzten Stand.
    var isCheckPending = false
    /// „Alle Regeln“ im Prüfmodus.
    var showsAll = false
    var rows: [RuleRowModel] = []
    /// Position (1-basiert) je Regel, für „Regel n greift zuerst“.
    var positions: [UUID: Int] = [:]
    var ruleCount = 0
    /// Regeln, die auf Freigabe warten.
    var pendingCount = 0
    /// Regel, die für die geprüfte URL greift.
    var winner: Rule?
    var defaultAction: Action = .prompt(.all)
    /// Links aus der Safari-Erweiterung verhalten sich anders als die URL-Prüfung zeigt.
    var hasExtensionSettings = false

    func contains(_ id: UUID) -> Bool { rows.contains { $0.id == id } }

    private init(_ config: Config) {
        positions = Dictionary(config.rules.enumerated().map { ($1.id, $0 + 1) }, uniquingKeysWith: { a, _ in a })
        ruleCount = config.rules.count
        pendingCount = RuleApproval.pendingCount(in: config)
        defaultAction = config.defaultAction
        hasExtensionSettings = (config.extensionSettings ?? ExtensionSettings()) != ExtensionSettings()
    }

    init() {}

    /// Textsuche (leer = alle Regeln).
    static func searching(_ config: Config, query: String) -> RuleListState {
        var state = RuleListState(config)
        state.rows = RuleSearch.filter(config.rules, query: query).map {
            RuleRowModel(rule: $0, position: state.positions[$0.id] ?? 0, checkLine: nil)
        }
        return state
    }

    /// URL-Prüfung. Die Zeilen folgen immer den aktuellen Regeln, `result` darf bei laufender Prüfung älter
    /// sein. Ohne jedes Ergebnis bleiben alle Regeln ohne Status stehen, statt kurz leer zu sein.
    static func checking(_ config: Config, result: RuleCheckResult?, isPending: Bool, showsAll: Bool) -> RuleListState {
        guard let result else {
            var state = searching(config, query: "")
            state.isCheckPending = isPending
            return state
        }
        var state = RuleListState(config)
        state.check = result
        state.isCheckPending = isPending
        state.showsAll = showsAll
        state.winner = result.winner(in: config.rules)
        state.rows = result.rows(for: config.rules, showsAll: showsAll).map { row in
            RuleRowModel(
                rule: row.rule, position: row.position,
                checkLine: row.entry.map { checkLine(for: row.rule, entry: $0, in: result, positions: state.positions) }
                    ?? RuleCheckLine(kind: .checking, text: "wird geprüft …")
            )
        }
        return state
    }

    /// Status-Zeile einer Regel im Prüfmodus.
    static func checkLine(
        for rule: Rule, entry: RuleCheckEntry, in check: RuleCheckResult, positions: [UUID: Int]
    ) -> RuleCheckLine {
        switch entry.status {
        case .wins:
            let rewrites = check.decision.finalURL != check.decision.originalURL
            return RuleCheckLine(kind: .wins, text: rewrites ? "greift · schreibt um" : "greift")
        case .shadowed(let winnerID):
            let number = positions[winnerID]
            return RuleCheckLine(kind: .shadowed, text: "trifft, aber Regel \(number.map(String.init) ?? "?") greift zuerst")
        case .disabledMatch:
            return RuleCheckLine(kind: .disabledMatch, text: "Aus – würde treffen")
        case .pendingMatch:
            return RuleCheckLine(kind: .pending, text: "trifft, wartet auf Freigabe")
        case .noMatch:
            guard let index = entry.firstFailedCondition, rule.conditions.indices.contains(index) else {
                return RuleCheckLine(kind: .noMatch, text: "trifft nicht")
            }
            return RuleCheckLine(
                kind: .noMatch,
                text: "trifft nicht · Bedingung \(index + 1) (\(RuleText.fieldName(rule.conditions[index])))"
            )
        }
    }
}
