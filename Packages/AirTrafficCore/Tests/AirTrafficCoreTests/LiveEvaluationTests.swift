import Foundation
import Synchronization
import Testing
@testable import AirTrafficCore

/// Katastrophales Backtracking: läuft garantiert ins Zeitbudget.
private let evilPattern = "^https://example\\.com/\\?q=(a|aa)+$"
private let evilURL = URL(string: "https://example.com/?q=" + String(repeating: "a", count: 3000) + "b")!

/// Auswertung im Test: „langsam“ = verbraucht jedes kleine Budget, im Hintergrund (ohne Budget) dauert sie `slowDuration`.
private struct Probe: Equatable, Sendable {
    var id: Int
    var slow = false
}

/// Zählt Läufe je Art; der Hintergrund-Lauf lässt sich anhalten.
private final class Recorder: Sendable {
    private let state = Mutex((quick: [Int](), full: [Int]()))
    var quick: [Int] { state.withLock { $0.quick } }
    var full: [Int] { state.withLock { $0.full } }

    static let slowDuration: TimeInterval = 0.03

    func evaluate(_ probe: Probe, _ budget: MatchBudget?) -> String {
        if let budget {
            state.withLock { $0.quick.append(probe.id) }
            if probe.slow { budget.markExhausted() }
        } else {
            state.withLock { $0.full.append(probe.id) }
            if probe.slow { Thread.sleep(forTimeInterval: Recorder.slowDuration) }
        }
        return "Ergebnis \(probe.id)"
    }
}

/// Wartet auf eine Bedingung (höchstens 5 s), ohne den Main Actor festzuhalten.
@MainActor
private func eventually(_ condition: () -> Bool) async -> Bool {
    for _ in 0..<1000 {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return condition()
}

@MainActor
@Suite("Auswertung für die Oberfläche")
struct LiveEvaluationTests {
    @Test func fastInputIsCurrentAtOnceAndEvaluatedOnce() {
        let recorder = Recorder()
        let live = LiveEvaluation(evaluate: recorder.evaluate)
        for _ in 0..<3 {
            guard case .current("Ergebnis 1") = live.value(for: Probe(id: 1)) else {
                Issue.record("kein sofortiges Ergebnis")
                return
            }
        }
        #expect(recorder.quick == [1])
        #expect(recorder.full.isEmpty)
    }

    @Test func slowInputContinuesInBackground() async {
        let recorder = Recorder()
        let live = LiveEvaluation(evaluate: recorder.evaluate)
        var changes = 0
        live.onChange = { changes += 1 }
        _ = live.value(for: Probe(id: 1))

        let pending = live.value(for: Probe(id: 2, slow: true))
        #expect(pending.isPending)
        #expect(pending.latest == "Ergebnis 1", "bis dahin gilt das letzte Ergebnis")
        #expect(await eventually { changes == 1 })
        guard case .current("Ergebnis 2") = live.value(for: Probe(id: 2, slow: true)) else {
            Issue.record("Ergebnis fehlt")
            return
        }
        #expect(recorder.full == [2])
    }

    @Test func onlyNewestInputIsEvaluatedAfterASlowRun() async {
        let recorder = Recorder()
        let live = LiveEvaluation(evaluate: recorder.evaluate)
        for id in 1...5 { #expect(live.value(for: Probe(id: id, slow: true)).isPending) }
        #expect(await eventually { !live.value(for: Probe(id: 5, slow: true)).isPending })
        #expect(recorder.quick == [1], "nach einem langsamen Lauf kein sofortiger Versuch mehr")
        #expect(recorder.full == [1, 5], "Zwischenstände werden übersprungen")
    }

    @Test func returnsToImmediateEvaluationWhenFastAgain() async {
        let recorder = Recorder()
        let live = LiveEvaluation(evaluate: recorder.evaluate)
        _ = live.value(for: Probe(id: 1, slow: true))
        #expect(await eventually { !live.value(for: Probe(id: 1, slow: true)).isPending })
        // Der erste schnelle Lauf danach findet noch im Hintergrund statt …
        #expect(await eventually { !live.value(for: Probe(id: 2)).isPending })
        // … der nächste wieder sofort.
        #expect(!live.value(for: Probe(id: 3)).isPending)
        #expect(recorder.quick == [1, 3])
        #expect(recorder.full == [1, 2])
    }

    @Test func resetDropsRunningResult() async {
        let recorder = Recorder()
        let live = LiveEvaluation(evaluate: recorder.evaluate)
        var changes = 0
        live.onChange = { changes += 1 }
        _ = live.value(for: Probe(id: 1, slow: true))
        live.reset()
        #expect(await eventually { recorder.full == [1] })
        try? await Task.sleep(for: .milliseconds(80))
        #expect(changes == 0)
        let next = live.value(for: Probe(id: 2, slow: true))
        #expect(next.isPending)
        #expect(next.latest == nil)
    }

    /// Regelwechsel im Editor: Das langsame Muster der vorigen Regel hält die nächste nicht auf.
    @Test func fastInputAfterResetIsCurrentWhileOldRunContinues() async {
        let recorder = Recorder()
        let live = LiveEvaluation(evaluate: recorder.evaluate)
        var changes = 0
        live.onChange = { changes += 1 }
        #expect(live.value(for: Probe(id: 1, slow: true)).isPending)
        #expect(live.value(for: Probe(id: 2)).isPending, "ohne reset() wartet sie")
        live.reset()
        guard case .current("Ergebnis 2") = live.value(for: Probe(id: 2)) else {
            Issue.record("kein sofortiges Ergebnis")
            return
        }
        #expect(await eventually { recorder.full == [1] })
        try? await Task.sleep(for: .milliseconds(80))
        #expect(changes == 0)
        #expect(recorder.full == [1])
        #expect(!live.value(for: Probe(id: 2)).isPending)
    }

    /// Zurück zur alten Eingabe, während die neue noch rechnet: Das vorhandene Ergebnis bleibt gültig.
    @Test func lateResultDoesNotReplaceCurrentOne() async {
        let recorder = Recorder()
        let live = LiveEvaluation(evaluate: recorder.evaluate)
        var changes = 0
        live.onChange = { changes += 1 }
        _ = live.value(for: Probe(id: 1))
        _ = live.value(for: Probe(id: 2, slow: true))
        #expect(!live.value(for: Probe(id: 1)).isPending)
        #expect(await eventually { recorder.full == [2] })
        try? await Task.sleep(for: .milliseconds(80))
        #expect(changes == 0)
        #expect(!live.value(for: Probe(id: 1)).isPending)
        #expect(recorder.quick == [1, 2])
    }

    /// Das Ziel der Übung: Ein langsames Muster hält den Aufrufer nicht auf, das Ergebnis kommt trotzdem.
    @Test func evilPatternDoesNotBlockTheCaller() async {
        let rule = Rule(
            name: "Langsam",
            conditions: [.url(TextMatch(op: .regex, value: evilPattern))],
            rewrites: [Rewrite(pattern: evilPattern, template: "https://example.org")]
        )
        let input = RuleEditorReport.Input(rule: rule, url: evilURL, context: LinkContext(), rules: [rule])
        let live = LiveEvaluation<RuleEditorReport.Input, RuleEditorReport> { RuleEditorReport.make($0, budget: $1) }
        let clock = ContinuousClock()
        let start = clock.now
        let first = live.value(for: input)
        let blocked = clock.now - start
        #expect(first.isPending)
        #expect(blocked < .milliseconds(250), "Main Thread \(blocked) blockiert")
        #expect(await eventually { !live.value(for: input).isPending })
        let report = live.value(for: input).latest
        #expect(report?.test.matches == false)
        #expect(report?.test.warnings.contains { $0.contains(TextMatcher.timeoutMessage) } == true)
        #expect(report?.previews == [.timeout])
    }

    /// Dasselbe für die Live-Prüfung im KI-Sheet, mit mehreren Beispielen.
    @Test func evilPatternDoesNotBlockTheAssistantSheet() async {
        let input = RegexValidationInput(
            pattern: evilPattern, template: "https://example.org", caseSensitive: false, mode: .rewrite,
            examples: [evilURL.absoluteString, "https://example.com/?q=aa"]
        )
        let live = LiveEvaluation<RegexValidationInput, RegexValidation> { $0.result(budget: $1) }
        let clock = ContinuousClock()
        let start = clock.now
        let first = live.value(for: input)
        let blocked = clock.now - start
        #expect(first.isPending)
        #expect(blocked < .milliseconds(250), "Main Thread \(blocked) blockiert")
        #expect(await eventually { !live.value(for: input).isPending })
        let validation = live.value(for: input).latest
        #expect(validation?.results.map(\.matches) == [false, true], "das langsame Beispiel nimmt dem nächsten nichts weg")
        #expect(validation?.patternCompiles == true)
    }
}

@Suite("Bericht für den Regel-Editor")
struct RuleEditorReportTests {
    private let url = URL(string: "https://github.com/acme/repo/pull/7")!

    @Test func matchesTheSeparateEvaluations() {
        let earlier = Rule(name: "Früher", conditions: [.host(TextMatch(op: .contains, value: "github"))])
        let rule = Rule(
            name: "Review",
            conditions: [.host(TextMatch(op: .equals, value: "github.com")), .path(TextMatch(op: .contains, value: "/issues/"))],
            rewrites: [
                Rewrite(pattern: "^https://github\\.com/(.+)/pull/(\\d+)$", template: "https://review.example.com/$1/$2"),
                Rewrite(pattern: "review", template: "code"),
                Rewrite(pattern: "nicht da", template: ""),
            ]
        )
        let config = Config(rules: [earlier, rule])
        let input = RuleEditorReport.Input(rule: rule, url: url, context: LinkContext(), rules: config.rules)
        let report = RuleEditorReport.make(input)

        #expect(report.ruleID == rule.id)
        #expect(report.test == RuleEngine.test(rule: rule, url: url, context: LinkContext(), config: config))
        #expect(report.test.shadowedBy == earlier.id)
        #expect(report.previews == [.match(groups: ["acme/repo", "7"]), .match(groups: []), .noMatch])
        #expect(report.approvedOutput == nil)
        #expect(report.pendingOutput == nil)
        #expect(RuleEditorReport.make(input, budget: MatchBudget()) == report, "mit gemeinsamem Budget dasselbe")
    }

    @Test func pendingChangeShowsBothSides() {
        var rule = Rule(name: "R", rewrites: [Rewrite(pattern: "github", template: "gitlab")])
        rule.pendingChange = PendingChange(since: Date(timeIntervalSince1970: 0), reason: "Test", previous: Rule(id: rule.id, name: "R"))
        let changed = RuleEditorReport.make(.init(rule: rule, url: url, context: LinkContext(), rules: [rule]))
        #expect(changed.approvedOutput?.url == url)
        #expect(changed.pendingOutput?.url.absoluteString == "https://gitlab.com/acme/repo/pull/7")

        rule.pendingChange = PendingChange(since: Date(timeIntervalSince1970: 0), reason: "neu", previous: nil)
        let added = RuleEditorReport.make(.init(rule: rule, url: url, context: LinkContext(), rules: [rule]))
        #expect(added.approvedOutput == nil)
        #expect(added.pendingOutput != nil)
    }

    @Test func checkInputEqualsEngineCheck() {
        let rules = [
            Rule(name: "A", conditions: [.host(TextMatch(op: .equals, value: "example.com"))]),
            Rule(name: "B", conditions: [.host(TextMatch(op: .equals, value: "github.com"))]),
        ]
        let config = Config(rules: rules, defaultAction: .prompt(.running))
        let input = RuleCheckInput(url: url, context: LinkContext(), config: config)
        #expect(input.result() == RuleEngine.check(url: url, context: LinkContext(), config: config))
        let miss = RuleCheckInput(url: evilURL, context: LinkContext(), config: Config(defaultAction: .prompt(.running)))
        #expect(miss.result().decision.action == .prompt(.running))
    }
}
