import AirTrafficCore
import SwiftUI

/// Regel-Editor: Kopf, Ablauf „Wenn → Umschreiben → Öffnen“, Testleiste unten.
///
/// Beim Wechsel der Regel bleibt die View bestehen (`RuleEditorHost`); eigener Zustand wird in
/// `resetForRule` zurückgesetzt. Textfelder tragen die Regel-ID als Identität: Eines, in dem gerade
/// getippt wird, darf seinen Text nicht in die nächste Regel mitnehmen.
///
/// Jede Karte steckt in einem `Memo` und wird nur neu gebaut, wenn sich ihre Werte ändern – sonst baute jedes
/// getippte Zeichen alle Menüs, Felder und Schalter neu. Daraus folgt: Karten zeigen nur, was in ihrem
/// Schlüssel steht (`rule` ist ein Wert, keine Bindung, damit sie nicht an der Konfiguration hängen), und
/// ihre Aktionen lesen den Stand im Moment des Klicks aus dem Model (`currentRule`).
struct RuleEditorView: View {
    /// Gezeigter Stand; Änderungen gehen per ID an das Model (`update`, `binding`).
    let rule: Rule
    @Bindable var model: AppModel
    /// Position in der Gesamtliste (1-basiert).
    let position: Int
    /// „Regel n zeigen“ im Vorrang-Hinweis: diese Regel in der Liste auswählen.
    let onShowRule: (UUID) -> Void
    /// URL-Prüfung aktiv: Testleiste nutzt diese URL und die Simulation aus `model`
    /// statt der gespeicherten Test-URL; `rule.testURL` bleibt unverändert.
    var checkURL: URL?
    @State private var assistRequest: RegexAssistantRequest?
    @State private var showKeyHint = false
    @State private var simulatedSource = ""
    @State private var simulatedModifiers: ModifierSet = []
    @State private var editorHeight: CGFloat = 560
    @State private var resultHeight: CGFloat = 20
    /// Stabile Identität je Bedingung/Umschreibung statt Index (Fokus bleibt beim Löschen).
    @State private var conditionIDs: [UUID] = []
    @State private var rewriteIDs: [UUID] = []
    @State private var evaluation = EditorEvaluation()
    /// Suche nach der KI-CLI vor dem Öffnen des Sheets; ein neuer Klick bricht die alte ab.
    @State private var assistTask: Task<Void, Never>?
    @Environment(\.undoManager) private var undoManager

    init(rule: Rule, model: AppModel, position: Int, onShowRule: @escaping (UUID) -> Void, checkURL: URL? = nil) {
        self.rule = rule
        self.model = model
        self.position = position
        self.onShowRule = onShowRule
        self.checkURL = checkURL
        _conditionIDs = State(initialValue: rule.conditions.map { _ in UUID() })
        _rewriteIDs = State(initialValue: rule.rewrites.map { _ in UUID() })
    }

    // MARK: Lesen und Schreiben der Regel

    /// Aktueller Stand für Aktionen; `rule` ist in einer nicht neu gebauten Karte evtl. älter.
    private var currentRule: Rule { model.rule(withID: rule.id) ?? rule }

    private func update(_ change: (inout Rule) -> Void) {
        model.updateRule(rule.id, change)
    }

    /// Liest und schreibt die aktuelle Regel mit dieser ID, ohne den Aufbau an `config` zu hängen.
    ///
    /// Der Wert vom letzten Rendern genügt nicht: Ein Textfeld schreibt beim Verlassen zurück, was die Bindung
    /// liefert. Kommt der Tabulator vor dem nächsten Rendern, ginge sonst das zuletzt Getippte verloren.
    private func binding<Value>(_ keyPath: WritableKeyPath<Rule, Value>) -> Binding<Value> {
        let (model, shown) = (model, rule)
        return Binding(
            get: { (model.untrackedRule(shown.id) ?? shown)[keyPath: keyPath] },
            set: { new in update { $0[keyPath: keyPath] = new } }
        )
    }

    /// Wie `binding`, für eine Zeile; gibt es sie nicht mehr, wird nichts geschrieben.
    private func binding<Element>(_ list: WritableKeyPath<Rule, [Element]>, at index: Int) -> Binding<Element> {
        let current = binding(list)
        let shown = rule[keyPath: list][index]
        return Binding(
            get: {
                let elements = current.wrappedValue
                return elements.indices.contains(index) ? elements[index] : shown
            },
            set: { new in
                update { if $0[keyPath: list].indices.contains(index) { $0[keyPath: list][index] = new } }
            }
        )
    }

    /// Test-URL der Regel; leer = nil, damit nichts geschrieben wird.
    private var testURLText: Binding<String> {
        let current = binding(\.testURL)
        return Binding(get: { current.wrappedValue ?? "" }, set: { current.wrappedValue = $0.isEmpty ? nil : $0 })
    }

    private var trimmedTestURL: String { Self.trimmedTestURL(of: rule) }

    private static func trimmedTestURL(of rule: Rule) -> String {
        (rule.testURL ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Geprüfte URL bzw. gültige Test-URL (mit Schema) oder nil.
    private var testURL: URL? {
        if let checkURL { return checkURL }
        guard !trimmedTestURL.isEmpty, let url = URL(string: trimmedTestURL),
              let scheme = url.scheme, !scheme.isEmpty
        else { return nil }
        return url
    }

    private var testContext: LinkContext {
        if checkURL != nil { return model.ruleCheckContext }
        let id = simulatedSource.trimmingCharacters(in: .whitespaces)
        return LinkContext(sourceBundleIdentifier: id.isEmpty ? nil : id, modifiers: simulatedModifiers)
    }

    /// Im Prüfmodus gilt die Simulation der URL-Prüfung, sonst die eigene des Editors.
    private var simulationSource: Binding<String> {
        checkURL == nil ? $simulatedSource : $model.ruleCheckSource
    }

    private var simulationModifiers: Binding<ModifierSet> {
        checkURL == nil ? $simulatedModifiers : $model.ruleCheckModifiers
    }

    var body: some View {
        let outcome = testURL.map {
            evaluation.outcome(for: RuleEditorReport.Input(
                rule: rule, url: $0, context: testContext, rules: model.config.rules
            ))
        }
        ScrollViewReader { scroll in
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let pending = rule.pendingChange {
                        PendingApprovalCard(
                            rule: rule,
                            pending: pending,
                            outcome: outcome,
                            onApprove: { model.approveRule(rule.id) },
                            onDiscard: { model.discardPendingChange(rule.id, undoManager: undoManager) }
                        )
                    }
                    Memo(HeaderKey(
                        id: rule.id, name: rule.name, enabled: rule.enabled, action: rule.action,
                        position: position, ruleCount: model.config.rules.count
                    )) { header($0) }
                    pipeline(outcome)
                }
                .padding(.horizontal, 22)
                .padding(.top, 18)
                .padding(.bottom, 20)
                .id(Self.contentID)
            }
            .onChange(of: rule.id) {
                resetForRule()
                scroll.scrollTo(Self.contentID, anchor: .top)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { testBar(outcome) }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { editorHeight = $0 }
        .sheet(item: $assistRequest) { request in
            RegexAssistantSheet(
                request: request,
                subtitle: model.assistantSubtitle,
                recipient: model.assistantProvider.recipient,
                makeAssistant: model.makeRegexAssistant
            )
        }
        .onDisappear { assistTask?.cancel() }
        .alert(unavailableTitle, isPresented: $showKeyHint) {
            Button("Zu „Allgemein“") { model.settingsTab = .general }
            Button("Abbrechen", role: .cancel) {}
        } message: {
            Text(unavailableMessage)
        }
    }

    private static let contentID = "Inhalt"

    /// Andere Regel im selben Editor: nichts von der vorigen übernehmen.
    private func resetForRule() {
        assistTask?.cancel()
        assistTask = nil
        assistRequest = nil
        showKeyHint = false
        simulatedSource = ""
        simulatedModifiers = []
    }

    // MARK: Kopf

    private struct HeaderKey: Equatable {
        var id: UUID
        var name: String
        var enabled: Bool
        var action: Action
        var position: Int
        var ruleCount: Int
    }

    private func header(_ key: HeaderKey) -> some View {
        HStack(alignment: .center, spacing: 12) {
            RuleTargetIcon(action: rule.action, size: 40)
            VStack(alignment: .leading, spacing: 1) {
                InlineNameField(text: binding(\.name)).id(rule.id)
                Text(position == 1
                     ? "Regel 1 von \(key.ruleCount) · wird als erste geprüft"
                     : "Regel \(position) von \(key.ruleCount)")
                    .font(DS.help)
                    .foregroundStyle(.secondary)
                    .padding(.leading, 6)
            }
            Spacer(minLength: 12)
            Toggle("Aktiv", isOn: binding(\.enabled))
                .toggleStyle(.switch)
                .id(rule.id)  // sonst gleitet der Schalter beim Wechsel der Regel
                .font(DS.body)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: Ablauf

    private func pipeline(_ outcome: TestOutcome?) -> some View {
        let result = outcome?.result
        let isStale = outcome?.isPending == true
        let matched = result?.matches == true
        let nodes: [PipelineNode.State] = if let result {
            [
                result.matches ? .passed : .failed,
                result.matches && !rule.rewrites.isEmpty ? .passed : .idle,
                result.matches ? .passed : .idle,
            ]
        } else {
            [.neutral(1), .neutral(2), .neutral(3)]
        }
        let rail = matched ? DS.green.opacity(0.55) : DS.separator
        return VStack(alignment: .leading, spacing: 12) {
            PipelineRow(node: nodes[0], isStale: isStale, railBelow: rail) {
                Memo(ConditionsKey(
                    id: rule.id, match: rule.match, conditions: rule.conditions, rowIDs: conditionIDs,
                    results: result?.conditionResults, isStale: isStale
                )) { conditionsCard($0) }
            }
            PipelineRow(node: nodes[1], isStale: isStale, railBelow: rail) {
                Memo(RewritesKey(
                    id: rule.id, rewrites: rule.rewrites, rowIDs: rewriteIDs,
                    steps: outcome.map(rewriteSteps) ?? []
                )) { rewritesCard($0) }
            }
            PipelineRow(node: nodes[2], isStale: isStale, railBelow: nil) {
                Memo(ActionKey(id: rule.id, action: rule.action, browsers: model.config.browsers)) { actionCard($0) }
            }
        }
    }

    private struct ConditionsKey: Equatable {
        var id: UUID
        var match: MatchMode
        var conditions: [Condition]
        var rowIDs: [UUID]
        /// Ergebnis je Zeile; nil = keine gültige Test-URL.
        var results: [Bool]?
        var isStale: Bool
    }

    private struct RewritesKey: Equatable {
        var id: UUID
        var rewrites: [Rewrite]
        var rowIDs: [UUID]
        /// Leer = keine gültige Test-URL oder noch kein Ergebnis.
        var steps: [RewriteStep]
    }

    private struct ActionKey: Equatable {
        var id: UUID
        var action: Action
        var browsers: [AppRef]
    }

    private struct RowKey<Value: Equatable, Result: Equatable>: Equatable {
        var ruleID: UUID
        var index: Int
        var count: Int
        var value: Value
        var result: Result
        var isStale: Bool
    }

    private func conditionsCard(_ key: ConditionsKey) -> some View {
        StageCard(symbol: "line.3.horizontal.decrease", title: "Wenn", subtitle: "diese Bedingungen zutreffen:") {
            Picker("Passt, wenn", selection: binding(\.match)) {
                Text("alle").tag(MatchMode.all)
                Text("eine").tag(MatchMode.any)
                Text("keine").tag(MatchMode.none)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .help("alle / irgendeine / keine Bedingung muss zutreffen")
        } content: {
            let ids = StableIDs.sync(key.rowIDs, count: rule.conditions.count)
            ForEach(Array(ids.enumerated()), id: \.element) { index, id in
                let result = key.results.flatMap { $0.indices.contains(index) ? $0[index] : nil }
                Memo(RowKey(
                    ruleID: rule.id, index: index, count: ids.count,
                    value: rule.conditions[index], result: result, isStale: key.isStale
                )) { row in
                    ConditionRow(
                        condition: binding(\.conditions, at: index),
                        ruleID: rule.id,
                        testResult: row.result,
                        isStale: row.isStale,
                        onDelete: { removeCondition(id) },
                        onAssist: { target, match in assistCondition(at: index, target: target, match: match) }
                    )
                }
                Divider()
            }
            .onChange(of: ids) { conditionIDs = ids }
            if rule.conditions.isEmpty {
                Text("Ohne Bedingungen passt die Regel immer.")
                    .font(DS.help)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 8)
            }
            TextLinkButton("Bedingung", symbol: "plus") {
                conditionIDs = StableIDs.sync(conditionIDs, count: currentRule.conditions.count) + [UUID()]
                update { $0.conditions.append(.host(TextMatch(op: .equals, value: ""))) }
            }
            .padding(.top, 8)
            .help("Bedingung hinzufügen")
        }
    }

    private var rewriteSubtitle: String {
        switch rule.rewrites.count {
        case 0: "keine – URL bleibt unverändert"
        case 1: "1 Schritt"
        case let n: "\(n) Schritte, nacheinander"
        }
    }

    private func rewritesCard(_ key: RewritesKey) -> some View {
        StageCard(symbol: "wand.and.rays", title: "Umschreiben", subtitle: rewriteSubtitle) {
            Button { assistRewrite(at: nil) } label: {
                Label("Neue mit KI …", systemImage: "sparkles")
            }
            .help("Neue Umschreibung mit KI beschreiben")
        } content: {
            let ids = StableIDs.sync(key.rowIDs, count: rule.rewrites.count)
            ForEach(Array(ids.enumerated()), id: \.element) { index, id in
                let step = key.steps.indices.contains(index) ? key.steps[index] : nil
                Memo(RowKey(
                    ruleID: rule.id, index: index, count: ids.count,
                    value: rule.rewrites[index], result: step, isStale: step?.isStale == true
                )) { row in
                    RewriteRow(
                        rewrite: binding(\.rewrites, at: index),
                        ruleID: rule.id,
                        number: row.count > 1 ? index + 1 : nil,
                        step: row.result,
                        onDelete: { removeRewrite(id) },
                        onAssist: { assistRewrite(at: index) }
                    )
                }
            }
            .onChange(of: ids) { rewriteIDs = ids }
            TextLinkButton("Umschreibung", symbol: "plus") {
                rewriteIDs = StableIDs.sync(rewriteIDs, count: currentRule.rewrites.count) + [UUID()]
                update { $0.rewrites.append(Rewrite(pattern: "^(.*)$", template: "$1")) }
            }
            .padding(.top, 8)
            .help("Umschreibung hinzufügen")
            Text("Regulärer Ausdruck auf die gesamte URL; in der Vorlage stehen $1, $2 … für Gruppen. Umschreibungen laufen nacheinander.")
                .font(DS.small)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 8)
        }
    }

    private func actionCard(_ key: ActionKey) -> some View {
        StageCard(symbol: "arrow.up.forward.app", title: "Öffnen") {
            ActionEditor(action: binding(\.action), browsers: key.browsers)
        } content: {
            EmptyView()
        }
    }

    // MARK: Testleiste

    private func testBar(_ outcome: TestOutcome?) -> some View {
        let shadow = outcome?.result?.shadowedBy.flatMap { id in
            model.ruleIndex(id).map { Shadow(rule: model.config.rules[$0], number: $0 + 1) }
        }
        return VStack(alignment: .leading, spacing: 7) {
            Memo(TestInputKey(id: rule.id, testURL: rule.testURL, checkURL: checkURL)) { _ in testInput }
            ScrollView {
                Memo(TestResultsKey(
                    id: rule.id, enabled: rule.enabled, action: rule.action, isPendingApproval: rule.isPendingApproval,
                    notMatched: outcome?.result.map(notMatchedText) ?? "", hasTestURL: !trimmedTestURL.isEmpty,
                    outcome: outcome.map { TestResultsKey.Outcome(result: $0.result, isPending: $0.isPending) },
                    shadow: shadow
                )) { testResults($0) }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { resultHeight = $0 }
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(height: min(resultHeight, max(editorHeight * 0.4 - 40, 40)))
        }
        .padding(.horizontal, 22)
        .padding(.top, 9)
        .padding(.bottom, 10)
        .background(DS.windowBackground)
        .overlay(alignment: .top) { Divider() }
    }

    private struct TestInputKey: Equatable {
        var id: UUID
        var testURL: String?
        var checkURL: URL?
    }

    /// Frühere Regel, die für die Test-URL zuerst greift.
    private struct Shadow: Equatable {
        var rule: Rule
        var number: Int
    }

    private struct TestResultsKey: Equatable {
        struct Outcome: Equatable {
            var result: RuleTestResult?
            var isPending: Bool
        }

        var id: UUID
        var enabled: Bool
        var action: Action
        var isPendingApproval: Bool
        /// Text, wenn die Regel nicht trifft.
        var notMatched: String
        var hasTestURL: Bool
        /// Nil = keine gültige Test-URL.
        var outcome: Outcome?
        var shadow: Shadow?
    }

    private var testInput: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                Label("Test", systemImage: "flask")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .labelStyle(.titleAndIcon)
                    .frame(width: 52, alignment: .leading)
                if let checkURL {
                    checkURLField(checkURL)
                } else {
                    DSTextField("Test-URL", text: testURLText, prompt: "https://…", mono: true).id(rule.id)
                }
                SimulationButton(source: simulationSource, modifiers: simulationModifiers)
            }
            if let checkURL {
                saveCheckURLRow(checkURL)
            }
        }
    }

    /// Geprüfte URL statt Eingabefeld: nicht editierbar; Pill „aus URL-Prüfung“ in der Zeile darunter.
    private func checkURLField(_ url: URL) -> some View {
        HStack(spacing: 6) {
            Text(url.absoluteString)
                .font(DS.mono)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .help(url.absoluteString)
        }
        .modifier(FieldChrome())
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Test-URL aus URL-Prüfung: \(url.absoluteString)")
    }

    private func saveCheckURLRow(_ url: URL) -> some View {
        let isSaved = trimmedTestURL == url.absoluteString
        return HStack(spacing: 8) {
            StatusPill(.neutral, "aus URL-Prüfung", symbol: "link", small: true)
                .fixedSize()
            Button("Als Test-URL speichern") { update { $0.testURL = url.absoluteString } }
                .controlSize(.small)
                .disabled(isSaved)
                .help(isSaved ? "Ist bereits die Test-URL dieser Regel" : "Geprüfte URL als Test-URL dieser Regel speichern")
        }
        .padding(.leading, 60)
    }

    private func testResults(_ key: TestResultsKey) -> some View {
        let isPending = key.outcome?.isPending == true
        return VStack(alignment: .leading, spacing: 7) {
            if let result = key.outcome?.result {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    if result.matches {
                        StatusPill(.ok, key.shadow == nil ? "Trifft" : "Diese Regel trifft")
                            .fixedSize()
                        ActionText.opens(rule.action, url: result.finalURL, hypothetical: key.shadow != nil)
                            .font(DS.help)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        StatusPill(.neutral, key.notMatched, symbol: "xmark").fixedSize()
                    }
                    if !key.enabled {
                        StatusPill(.neutral, "Regel ist aus – Test läuft trotzdem").fixedSize()
                    }
                    if key.isPendingApproval {
                        StatusPill(.warning, "Vorschau – wirkt erst nach Freigabe", symbol: "clock").fixedSize()
                    }
                    Spacer(minLength: 0)
                }
                if let shadow = key.shadow { shadowRow(shadow.rule, number: shadow.number) }
                ForEach(result.warnings, id: \.self) { warning in
                    Label(warning, systemImage: "exclamationmark.circle")
                        .font(DS.help)
                        .foregroundStyle(DS.red)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .tintedRow(DS.red)
                }
            } else if key.outcome != nil {
                StatusPill(.neutral, "Wird geprüft …", symbol: "hourglass").fixedSize()
            } else if !key.hasTestURL {
                StatusPill(.neutral, "Test-URL eingeben, um die Regel zu prüfen", symbol: nil).fixedSize()
            } else {
                StatusPill(.neutral, "Keine gültige URL", symbol: "exclamationmark.triangle").fixedSize()
            }
        }
        .modifier(StaleResult(isStale: key.outcome?.result != nil && isPending))
        .padding(.leading, 60)
        .overlay(alignment: .topLeading) {
            // Unter der Beschriftung „Test“, damit nichts verrutscht.
            if isPending { PendingSpinner().padding(.top, 3).padding(.leading, 2) }
        }
    }

    private func notMatchedText(_ result: RuleTestResult) -> String {
        guard rule.match == .all, let index = result.conditionResults.firstIndex(of: false),
              rule.conditions.indices.contains(index)
        else { return "Trifft nicht" }
        return "Trifft nicht · Bedingung \(index + 1) (\(RuleText.fieldName(rule.conditions[index]))) nicht erfüllt"
    }

    private func actionPhrase(_ action: Action) -> String {
        switch action {
        case .open(let app): "öffnet \(app.displayName)"
        case .openFirstRunning: "öffnet den ersten laufenden Browser"
        case .prompt: "zeigt die Auswahl"
        }
    }

    private func shadowRow(_ other: Rule, number: Int) -> some View {
        let name = other.name.isEmpty ? "Ohne Namen" : other.name
        let emphasized = Text("„\(name)“ (Regel \(number))").fontWeight(.semibold)
        return HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 12, weight: .semibold))
                .accessibilityHidden(true)
            // Wirksamer Stand: bei wartender Änderung die freigegebene Aktion.
            Text("Bei einem echten Klick greift zuerst \(emphasized) und \(actionPhrase((other.effective ?? other).action)). Diese Regel wird für diese URL nie erreicht.")
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            Spacer(minLength: 8)
            Button("Regel \(number) zeigen") { onShowRule(other.id) }
                .foregroundStyle(.primary)
                .fixedSize()
        }
        .font(DS.help)
        .foregroundStyle(DS.orange)
        .tintedRow(DS.orange)
        .accessibilityElement(children: .combine)
    }

    /// Eingabe und Zwischenergebnis je Umschreibung für die Test-URL.
    private func rewriteSteps(_ outcome: TestOutcome) -> [RewriteStep] {
        guard let report = outcome.report else { return [] }
        var input = testURL?.absoluteString ?? ""
        return zip(report.test.rewriteSteps, report.previews).map { output, match in
            defer { input = output }
            return RewriteStep(input: input, output: output, match: match, isStale: outcome.isPending)
        }
    }

    /// Entfernt genau die Zeile mit dieser Identität.
    private func removeCondition(_ id: UUID) {
        let count = currentRule.conditions.count
        let ids = StableIDs.sync(conditionIDs, count: count)
        guard let index = ids.firstIndex(of: id), index < count else { return }
        conditionIDs = ids.filter { $0 != id }
        update { $0.conditions.remove(at: index) }
    }

    private func removeRewrite(_ id: UUID) {
        let count = currentRule.rewrites.count
        let ids = StableIDs.sync(rewriteIDs, count: count)
        guard let index = ids.firstIndex(of: id), index < count else { return }
        rewriteIDs = ids.filter { $0 != id }
        update { $0.rewrites.remove(at: index) }
    }

    // MARK: KI-Assistent

    /// Alert ohne Verfügbarkeit nennt den aktiven Anbieter.
    private var unavailableTitle: String {
        switch model.assistantProvider {
        case .openRouter: "Kein API-Key für den KI-Assistenten"
        case .claudeCLI, .codexCLI: "\(model.assistantProvider.displayName) nicht gefunden"
        }
    }

    private var unavailableMessage: String {
        switch model.assistantProvider {
        case .openRouter:
            "Trage unter Allgemein → „KI-Assistent“ einen OpenRouter-API-Key ein oder wähle einen anderen Anbieter."
        case .claudeCLI, .codexCLI:
            "Der KI-Assistent nutzt „\(model.assistantProvider.pickerTitle)“, aber die CLI wurde nicht gefunden. "
                + "Unter Allgemein → „KI-Assistent“ kannst du den Pfad wählen oder einen anderen Anbieter einstellen."
        }
    }

    private func openAssistant(_ request: RegexAssistantRequest) {
        assistTask?.cancel()
        assistTask = nil
        model.refreshAssistantKey()
        if model.assistantAvailable {
            assistRequest = request
            return
        }
        // CLI evtl. nur über die Login-Shell auffindbar. Ein weiterer Klick ersetzt diese Suche.
        assistTask = Task {
            await model.refreshAssistantAvailability()
            guard !Task.isCancelled else { return }
            if model.assistantAvailable {
                assistRequest = request
            } else {
                showKeyHint = true
            }
        }
    }

    /// `index == nil` → neue Umschreibung; sonst diese ersetzen/verfeinern.
    ///
    /// Übernahme per Regel-ID und gemerktem Wert der Umschreibung statt festem Index: wurde
    /// die Liste inzwischen geändert, trifft sie dieselbe Umschreibung oder legt eine neue an.
    private func assistRewrite(at index: Int?) {
        let rule = currentRule
        let existing = index.flatMap { rule.rewrites.indices.contains($0) ? rule.rewrites[$0] : nil }
        let ruleID = rule.id
        let model = model
        openAssistant(RegexAssistantRequest(
            mode: .rewrite,
            context: index.map { "Umschreibung \($0 + 1) ersetzen oder verfeinern" } ?? "Neue Umschreibung",
            examples: assistantExamples(for: rule, beforeRewrite: index ?? rule.rewrites.count),
            current: existing.map { RegexSuggestion(pattern: $0.pattern, template: $0.template) },
            caseSensitive: existing?.caseSensitive ?? false,
            apply: { pattern, template, examples in
                let template = template ?? ""
                model.updateRule(ruleID) { rule in
                    if let existing, let target = StableIDs.locate(existing, preferred: index, in: rule.rewrites) {
                        rule.rewrites[target].pattern = pattern
                        rule.rewrites[target].template = template
                    } else {
                        rule.rewrites.append(Rewrite(pattern: pattern, template: template))
                    }
                    Self.adoptTestURL(examples, into: &rule)
                }
            }
        ))
    }

    private func assistCondition(at index: Int, target: RegexTarget, match: TextMatch) {
        let rule = currentRule
        guard rule.conditions.indices.contains(index) else { return }
        let original = rule.conditions[index]
        let ruleID = rule.id
        let model = model
        openAssistant(RegexAssistantRequest(
            mode: .condition(target),
            context: "Bedingung \(index + 1): \(target == .url ? "URL" : target == .host ? "Host" : "Pfad") passt auf Regex",
            examples: assistantExamples(for: rule, beforeRewrite: 0),
            current: match.value.isEmpty ? nil : RegexSuggestion(pattern: match.value, template: nil),
            caseSensitive: match.caseSensitive,
            apply: { pattern, _, examples in
                model.updateRule(ruleID) { rule in
                    guard let target = StableIDs.locate(original, preferred: index, in: rule.conditions) else { return }
                    switch rule.conditions[target] {
                    case .url(var m): m.value = pattern; rule.conditions[target] = .url(m)
                    case .host(var m): m.value = pattern; rule.conditions[target] = .host(m)
                    case .path(var m): m.value = pattern; rule.conditions[target] = .path(m)
                    default: return
                    }
                    Self.adoptTestURL(examples, into: &rule)
                }
            }
        ))
    }

    /// Noch keine Test-URL? Dann die erste Beispiel-URL aus dem Sheet übernehmen.
    private static func adoptTestURL(_ examples: [String], into rule: inout Rule) {
        guard trimmedTestURL(of: rule).isEmpty, let first = examples.first else { return }
        rule.testURL = first
    }

    /// Vorbelegung der Beispiel-URLs im KI-Sheet: Test-URL nach den Umschreibungen vor `index`.
    private func assistantExamples(for rule: Rule, beforeRewrite index: Int) -> [String] {
        // Im Prüfmodus die geprüfte URL – dieselbe, die Bedingungen und Zwischenschritte zeigen.
        let base = model.ruleCheckURL?.absoluteString ?? Self.trimmedTestURL(of: rule)
        guard !base.isEmpty else { return [] }
        return [RegexAssistant.prefill(base, after: rule.rewrites.prefix(index))]
    }
}

// MARK: - Freigabe

/// Orange Karte oben im Editor: Änderung von außen mit Vorher/Nachher, Ergebnis-Vorschau und
/// „Freigeben“/„Verwerfen“. Bearbeiten in der App gibt nicht frei – nur der Knopf.
private struct PendingApprovalCard: View {
    let rule: Rule
    let pending: PendingChange
    /// Auswertung für die Test-URL; nil = keine gültige Test-URL.
    let outcome: TestOutcome?
    let onApprove: () -> Void
    let onDiscard: () -> Void

    private var previous: Rule? { pending.previous }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Von außen geändert – wartet auf Freigabe")
                        .font(DS.cardTitle)
                    Text("\(pending.reason) · seit \(pending.since.formatted(date: .abbreviated, time: .shortened))")
                        .font(DS.small)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
            }
            .foregroundStyle(DS.orange)

            Text(previous == nil
                 ? "Diese Regel wurde über die Kommandozeile oder einen KI-Agenten angelegt. Sie gilt erst, wenn du sie freigibst."
                 : "Umschreibungen oder Aktion wurden über die Kommandozeile oder einen KI-Agenten geändert. Bis zur Freigabe gilt der vorherige Stand.")
                .font(DS.help)
                .fixedSize(horizontal: false, vertical: true)

            Grid(alignment: .topLeading, horizontalSpacing: 10, verticalSpacing: 6) {
                GridRow {
                    Text("").gridColumnAlignment(.leading)
                    columnTitle("Vorher")
                    columnTitle("Nachher")
                }
                Divider().gridCellUnsizedAxes(.horizontal)
                GridRow {
                    rowTitle("Umschreiben")
                    rewrites(previous?.rewrites, isNew: previous == nil)
                    rewrites(rule.rewrites, isNew: false)
                        .modifier(ChangedMark(changed: previous?.rewrites != rule.rewrites))
                }
                GridRow {
                    rowTitle("Öffnen")
                    action(previous?.action)
                    action(rule.action)
                        .modifier(ChangedMark(changed: previous?.action != rule.action))
                }
                if let outcome {
                    Divider().gridCellUnsizedAxes(.horizontal)
                    let stale = StaleResult(isStale: outcome.report != nil && outcome.isPending)
                    GridRow {
                        rowTitle("Test-URL")
                        preview(previous, output: outcome.report?.approvedOutput).modifier(stale)
                        preview(rule, output: outcome.report?.pendingOutput).modifier(stale)
                    }
                }
            }

            HStack(spacing: 8) {
                Spacer(minLength: 0)
                Button(previous == nil ? "Verwerfen (Regel löschen)" : "Verwerfen", role: .destructive, action: onDiscard)
                    .help(previous == nil ? "Neue Regel löschen" : "Vorherigen Stand wiederherstellen")
                Button("Freigeben", action: onApprove)
                    // Eigene Fläche statt `.borderedProminent`: weiße Schrift auf hellem Orange hätte im
                    // Dunkelmodus zu wenig Kontrast.
                    .buttonStyle(OrangeProminentButtonStyle())
                    .help("Änderung übernehmen – gilt danach für echte Links")
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: DS.cardRadius).fill(DS.orange.opacity(DS.tint)))
        .overlay(RoundedRectangle(cornerRadius: DS.cardRadius).strokeBorder(DS.orange.opacity(0.55), lineWidth: 1))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Von außen geändert – wartet auf Freigabe")
    }

    private func columnTitle(_ text: String) -> some View {
        Text(text).font(DS.small.weight(.semibold)).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func rowTitle(_ text: String) -> some View {
        Text(text).font(DS.small).foregroundStyle(.secondary).frame(width: 82, alignment: .leading)
    }

    @ViewBuilder private func rewrites(_ list: [Rewrite]?, isNew: Bool) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            if isNew {
                Text("– (neu angelegt)").font(DS.help).foregroundStyle(.secondary)
            } else if let list, !list.isEmpty {
                ForEach(Array(list.enumerated()), id: \.offset) { _, rewrite in
                    VStack(alignment: .leading, spacing: 1) {
                        Text(rewrite.pattern).font(DS.monoSmall)
                        Text("→ \(rewrite.template)").font(DS.monoSmall).foregroundStyle(.primary)
                    }
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                Text("keine").font(DS.help).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func action(_ action: Action?) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            if let action {
                Text(ActionText.describe(action)).font(DS.help)
                if let app = Self.targetApp(action) {
                    ResolvedTarget(app: app)
                }
            } else {
                Text("–").font(DS.help).foregroundStyle(.secondary)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// `output == nil`: wird noch berechnet.
    @ViewBuilder private func preview(_ rule: Rule?, output: Rewriter.Output?) -> some View {
        Group {
            if let rule, let output {
                VStack(alignment: .leading, spacing: 2) {
                    ActionText.opens(rule.action, url: output.url)
                    ForEach(output.warnings, id: \.self) { warning in
                        Text(warning).foregroundStyle(DS.red)
                    }
                }
            } else {
                Text(rule == nil ? "Regel gilt nicht" : "Wird geprüft …").foregroundStyle(.secondary)
            }
        }
        .font(DS.help)
        .textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Ziel-App der Aktion, falls sie eine nennt.
    static func targetApp(_ action: Action) -> AppRef? {
        switch action {
        case .open(let app): app
        case .openFirstRunning(let fallback): fallback
        case .prompt: nil
        }
    }
}

/// Zeigt, welche App beim Freigeben tatsächlich geöffnet würde (`Apps.url(for:)`: erst Bundle-ID,
/// sonst Pfad) – nicht die Angaben aus der Regel. Weichen Name oder Pfad der Regel davon ab, steht
/// das rot darunter.
private struct ResolvedTarget: View {
    let app: AppRef

    var body: some View {
        if let url = Apps.url(for: app) {
            let resolved = Apps.appRef(for: url)
            VStack(alignment: .leading, spacing: 1) {
                Text((resolved.path as NSString).standardizingPath)
                    .font(DS.monoSmall).foregroundStyle(.secondary).textSelection(.enabled)
                if let id = resolved.bundleIdentifier {
                    Text(id).font(DS.monoSmall).foregroundStyle(.secondary).textSelection(.enabled)
                }
                if let discrepancy = app.discrepancy(to: resolved) {
                    Label(discrepancy, systemImage: "exclamationmark.triangle.fill")
                        .font(DS.small)
                        .foregroundStyle(DS.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        } else {
            Label(
                "App nicht gefunden: \(app.path.isEmpty ? app.bundleIdentifier ?? "" : app.path)",
                systemImage: "exclamationmark.triangle.fill"
            )
            .font(DS.small)
            .foregroundStyle(DS.orange)
            .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// Hebt geänderte Werte in der Spalte „Nachher“ hervor.
private struct ChangedMark: ViewModifier {
    let changed: Bool

    func body(content: Content) -> some View {
        content
            .padding(changed ? 4 : 0)
            .background {
                if changed { RoundedRectangle(cornerRadius: 5).fill(DS.orange.opacity(0.12)) }
            }
            .accessibilityHint(changed ? "geändert" : "")
    }
}

// MARK: - Bausteine

/// Baut den Inhalt nur neu, wenn sich `key` ändert.
///
/// Regeln für den Inhalt: Alles Gezeigte steht im Schlüssel (`@State`-Bindungen wie die Simulation erneuern
/// sich selbst). Closures lesen beim Auslösen aus dem Model oder aus `@State`. Im Aufbau kein Zugriff auf
/// `model.config`, sonst hinge der Inhalt an jeder Änderung; Bindungen lesen deshalb über `untrackedRule`.
private struct Memo<Key: Equatable, Content: View>: View {
    private let gate: Gate

    init(_ key: Key, @ViewBuilder content: @escaping (Key) -> Content) {
        gate = Gate(key: key, content: content)
    }

    var body: some View { gate.equatable() }

    private struct Gate: View, Equatable {
        let key: Key
        let content: (Key) -> Content

        nonisolated static func == (a: Gate, b: Gate) -> Bool {
            MainActor.assumeIsolated { a.key == b.key }
        }

        var body: some View { content(key) }
    }
}

/// Zeile im Ablauf: Knoten links, Schiene zur nächsten Stufe, Karte rechts.
private struct PipelineRow<Content: View>: View {
    let node: PipelineNode.State
    let isStale: Bool
    let railBelow: Color?
    @ViewBuilder let content: Content

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            PipelineNode(state: node).modifier(StaleResult(isStale: isStale)).padding(.top, 8)
            content
        }
        .background(alignment: .topLeading) {
            if let railBelow {
                // Von Knotenmitte bis zur Mitte des nächsten Knotens (Zeilenabstand 12).
                Rectangle()
                    .fill(railBelow)
                    .frame(width: 2)
                    .padding(.top, 20)
                    .padding(.bottom, -32)
                    .offset(x: 11)
                    .accessibilityHidden(true)
            }
        }
    }
}

/// Regelname als Inline-Textfeld (Titel 20 semibold, feiner Rahmen bei Hover und Fokus).
private struct InlineNameField: View {
    @Binding var text: String
    @FocusState private var focused: Bool
    @State private var hovering = false

    var body: some View {
        TextField("Name", text: $text, prompt: Text("Ohne Namen"))
            .textFieldStyle(.plain)
            .font(DS.title)
            .focused($focused)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(
                RoundedRectangle(cornerRadius: DS.fieldRadius)
                    .fill(focused ? DS.textBackground : (hovering ? DS.neutralFill : .clear))
            )
            .overlay(
                RoundedRectangle(cornerRadius: DS.fieldRadius)
                    .strokeBorder(
                        focused ? Color.accentColor : DS.hairline,
                        lineWidth: focused ? 1 : (hovering ? 0.5 : 0)
                    )
            )
            .onHover { hovering = $0 }
            .accessibilityLabel("Regelname")
    }
}

/// Eingabe und Ergebnis einer Umschreibung für die Test-URL.
private struct RewriteStep: Equatable {
    let input: String
    let output: String
    /// Erster Treffer des Musters in `input`.
    let match: Rewriter.PreviewMatch
    /// Gehört zu einer älteren Eingabe; das neue Ergebnis wird berechnet.
    let isStale: Bool
}

private struct ConditionRow: View {
    @Binding var condition: Condition
    /// Identität der Textfelder (siehe `RuleEditorView`).
    let ruleID: UUID
    /// Ergebnis für die Test-URL; nil = keine gültige Test-URL.
    let testResult: Bool?
    let isStale: Bool
    let onDelete: () -> Void
    let onAssist: (RegexTarget, TextMatch) -> Void

    private enum Kind: Hashable, CaseIterable {
        case url, host, path, sourceApp, modifiers, linkType
    }

    private var kind: Binding<Kind> {
        Binding(
            get: {
                switch condition {
                case .url: .url
                case .host: .host
                case .path: .path
                case .sourceApp: .sourceApp
                case .modifiers: .modifiers
                case .linkType: .linkType
                }
            },
            set: { newKind in
                let text: TextMatch = switch condition {
                case .url(let m), .host(let m), .path(let m): m
                default: TextMatch(op: .equals, value: "")
                }
                switch newKind {
                case .url: condition = .url(text)
                case .host: condition = .host(text)
                case .path: condition = .path(text)
                case .sourceApp: condition = .sourceApp(bundleIdentifier: "", negated: false)
                case .modifiers: condition = .modifiers([.command], negated: false)
                case .linkType: condition = .linkType(.web)
                }
            }
        )
    }

    var body: some View {
        // Einmal je Render statt in Feld und Fehlerzeile getrennt.
        let regexError = regexError
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Picker("Feld", selection: kind) {
                    Text("URL").tag(Kind.url)
                    Text("Host").tag(Kind.host)
                    Text("Pfad").tag(Kind.path)
                    Text("Quell-App").tag(Kind.sourceApp)
                    Text("Modifier").tag(Kind.modifiers)
                    Text("Linktyp").tag(Kind.linkType)
                }
                .labelsHidden()
                .fixedSize()
                .help("Feld")

                operatorPicker

                Spacer(minLength: 0)
                if let testResult { ConditionStatus(passed: testResult).modifier(StaleResult(isStale: isStale)) }
            }
            HStack(spacing: 6) {
                valueEditor(isError: regexError != nil)
                tools
            }
            if let error = regexError {
                Text(error).font(DS.small).foregroundStyle(DS.red).textSelection(.enabled)
            }
        }
        .padding(.vertical, 8)
    }

    @ViewBuilder private var operatorPicker: some View {
        switch condition {
        case .url(let m), .host(let m), .path(let m):
            Picker("Operator", selection: textBinding(m, \.op)) {
                ForEach(TextOp.allCases, id: \.self) { Text(RuleText.opName($0)).tag($0) }
            }
            .labelsHidden()
            .fixedSize()
            .help("Operator")
        case .sourceApp(let id, let negated):
            Picker("Operator", selection: Binding(
                get: { negated },
                set: { condition = .sourceApp(bundleIdentifier: id, negated: $0) }
            )) {
                Text("ist").tag(false)
                Text("ist nicht").tag(true)
            }
            .labelsHidden()
            .fixedSize()
        case .modifiers(let set, let negated):
            Picker("Operator", selection: Binding(
                get: { negated },
                set: { condition = .modifiers(set, negated: $0) }
            )) {
                Text("sind genau").tag(false)
                Text("sind nicht genau").tag(true)
            }
            .labelsHidden()
            .fixedSize()
        case .linkType:
            EmptyView()
        }
    }

    @ViewBuilder private func valueEditor(isError: Bool) -> some View {
        switch condition {
        case .url(let m), .host(let m), .path(let m):
            DSTextField("Wert", text: textBinding(m, \.value), mono: true, isError: isError).id(ruleID)
        case .sourceApp(let id, _):
            SourceAppField(bundleIdentifier: Binding(
                get: { if case .sourceApp(let current, _) = condition { current } else { id } },
                set: { new in
                    guard case .sourceApp(_, let negated) = condition else { return }
                    condition = .sourceApp(bundleIdentifier: new, negated: negated)
                }
            ))
            .id(ruleID)
        case .modifiers(let set, let negated):
            ModifierToggles(modifiers: Binding(
                get: { set },
                set: { condition = .modifiers($0, negated: negated) }
            ))
            Spacer(minLength: 0)
        case .linkType(let type):
            Picker("Linktyp", selection: Binding(
                get: { type },
                set: { condition = .linkType($0) }
            )) {
                Text("Web (http/https)").tag(LinkType.web)
                Text("Datei").tag(LinkType.file)
            }
            .labelsHidden()
            .fixedSize()
            Spacer(minLength: 0)
        }
    }

    @ViewBuilder private var tools: some View {
        switch condition {
        case .url(let m), .host(let m), .path(let m):
            AaToggle(isOn: textBinding(m, \.caseSensitive))
            if m.op == .regex {
                IconButton("sparkles", help: "Regex mit KI erstellen", tint: DS.brand) { onAssist(regexTarget, m) }
            }
        default:
            EmptyView()
        }
        IconButton("minus", help: "Bedingung entfernen", action: onDelete)
    }

    private var regexTarget: RegexTarget {
        switch condition {
        case .host: .host
        case .path: .path
        default: .url
        }
    }

    private var regexError: String? {
        switch condition {
        case .url(let m), .host(let m), .path(let m):
            guard m.op == .regex else { return nil }
            return Rewriter.validationError(for: Rewrite(pattern: m.value, template: "", caseSensitive: m.caseSensitive))
                .map { "Ungültiger regulärer Ausdruck: \($0)" }
        default:
            return nil
        }
    }

    /// Liest und schreibt den aktuellen Stand; `shown` nur, wenn die Bedingung inzwischen keinen Text mehr hat.
    private func textBinding<T>(_ shown: TextMatch, _ keyPath: WritableKeyPath<TextMatch, T>) -> Binding<T> {
        Binding(
            get: {
                switch condition {
                case .url(let m), .host(let m), .path(let m): m[keyPath: keyPath]
                default: shown[keyPath: keyPath]
                }
            },
            set: { newValue in
                switch condition {
                case .url(var m):
                    m[keyPath: keyPath] = newValue
                    condition = .url(m)
                case .host(var m):
                    m[keyPath: keyPath] = newValue
                    condition = .host(m)
                case .path(var m):
                    m[keyPath: keyPath] = newValue
                    condition = .path(m)
                default: break
                }
            }
        )
    }
}

private struct RewriteRow: View {
    @Binding var rewrite: Rewrite
    /// Identität der Textfelder (siehe `RuleEditorView`).
    let ruleID: UUID
    /// Schrittnummer (ab 2 Schritten), sonst nil.
    let number: Int?
    /// Zwischenergebnis für die Test-URL; nil = keine gültige Test-URL oder noch kein Ergebnis.
    let step: RewriteStep?
    let onDelete: () -> Void
    let onAssist: () -> Void

    var body: some View {
        // Fehler einmal je Render; der Treffer für die Vorschau kommt fertig aus `RuleEditorReport`.
        let error = Rewriter.validationError(for: rewrite)
        VStack(alignment: .leading, spacing: 0) {
            if let number {
                HStack(spacing: 6) {
                    Text("\(number)")
                        .font(.system(size: 10, weight: .semibold))
                        .frame(width: 16, height: 16)
                        .background(Circle().fill(DS.neutralFill))
                    Text("Schritt \(number)")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .padding(.top, 8)
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isHeader)
            }
            HStack(spacing: 8) {
                label("Muster")
                DSTextField("Muster", text: $rewrite.pattern, prompt: "Regex", mono: true, isError: error != nil).id(ruleID)
                AaToggle(isOn: $rewrite.caseSensitive)
                IconButton("sparkles", help: "Diesen Schritt mit KI verfeinern", tint: DS.brand, action: onAssist)
                IconButton("minus", help: "Umschreibung entfernen", action: onDelete)
            }
            .padding(.vertical, 5)
            HStack(spacing: 8) {
                label("Vorlage")
                DSTextField("Vorlage", text: $rewrite.template, prompt: "Vorlage mit $1 …", mono: true).id(ruleID)
                Color.clear.frame(width: 24 + 22 + 22 + 16, height: 1)
            }
            .padding(.vertical, 5)
            preview(error: error)
        }
    }

    private func label(_ text: String) -> some View {
        Text(text).font(DS.small).foregroundStyle(.secondary).frame(width: 52, alignment: .leading)
    }

    @ViewBuilder private func preview(error: String?) -> some View {
        Group {
            if let error {
                Text("Ungültiger regulärer Ausdruck: \(error)")
                    .font(DS.small)
                    .foregroundStyle(DS.red)
                    .textSelection(.enabled)
            } else if let step {
                switch step.match {
                case .noMatch, .invalidPattern:
                    Text("Muster trifft nicht – URL bleibt unverändert")
                        .font(DS.small)
                        .foregroundStyle(.secondary)
                case .timeout:
                    Text("Zeitlimit überschritten – keine Vorschau für dieses Muster")
                        .font(DS.small)
                        .foregroundStyle(DS.red)
                case .match(let groups):
                    VStack(alignment: .leading, spacing: 6) {
                        groupLegend(groups)
                        resultBlock(step)
                        if Rewriter.validURL(step.output) == nil {
                            Text("Ergebnis ist keine gültige URL – es würde die Original-URL verwendet.")
                                .font(DS.small)
                                .foregroundStyle(DS.red)
                        }
                    }
                }
            }
        }
        .modifier(StaleResult(isStale: step?.isStale == true))
        .padding(.leading, 60)
        .padding(.vertical, 2)
    }

    /// „Gruppen: $1 = … $2 = …“ für den ersten Treffer des Musters.
    @ViewBuilder private func groupLegend(_ groups: [String]) -> some View {
        if !groups.isEmpty {
            FlowLayout(spacing: 6, lineSpacing: 4) {
                Text("Gruppen:").font(DS.small).foregroundStyle(.secondary)
                ForEach(Array(groups.enumerated()), id: \.offset) { index, value in
                    let color = DS.groupColors[index % DS.groupColors.count]
                    Text("$\(index + 1) = \(value)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(color)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(RoundedRectangle(cornerRadius: 3).fill(color.opacity(0.14)))
                        .textSelection(.enabled)
                }
            }
            .accessibilityElement(children: .combine)
        }
    }

    /// Eingabe (sekundär) und „→ Ausgabe“, geänderter Mittelteil grün hinterlegt; immer vollständig.
    private func resultBlock(_ step: RewriteStep) -> some View {
        var output = AttributedString("→ ")
        if let changed = TextDiff.changedRange(from: step.input, to: step.output) {
            output += AttributedString(String(step.output[..<changed.lowerBound]))
            var middle = AttributedString(String(step.output[changed]))
            middle.backgroundColor = DS.green.opacity(DS.tint)
            middle.foregroundColor = DS.green
            output += middle
            output += AttributedString(String(step.output[changed.upperBound...]))
        } else {
            output += AttributedString(step.output)
        }
        return VStack(alignment: .leading, spacing: 2) {
            Text(step.input).foregroundStyle(.secondary)
            Text(output).foregroundStyle(.primary)
        }
        .font(DS.monoSmall)
        .lineSpacing(2)
        .textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(DS.neutralFill))
    }
}

// MARK: - Stabile Zeilen-IDs

/// Identitäten für Listen ohne eigene ID (Bedingungen, Umschreibungen), solange der Editor lebt.
enum StableIDs {
    /// Passt die Liste an die Anzahl an: fehlende hinten ergänzen, überzählige hinten streichen.
    static func sync(_ ids: [UUID], count: Int) -> [UUID] {
        if ids.count == count { return ids }
        if ids.count > count { return Array(ids.prefix(count)) }
        return ids + (ids.count..<count).map { _ in UUID() }
    }

    /// Index des gemerkten Elements: bevorzugt an `preferred`, sonst das erste gleiche; nil, wenn weg.
    static func locate<Element: Equatable>(_ element: Element, preferred: Int?, in list: [Element]) -> Int? {
        if let preferred, list.indices.contains(preferred), list[preferred] == element { return preferred }
        return list.firstIndex(of: element)
    }
}
