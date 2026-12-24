import AirTrafficCore
import SwiftUI

/// `LiveEvaluation` für Views: im `body` aufrufbar, ein fertiger Hintergrund-Lauf stößt neues Rendern an.
@MainActor
@Observable
final class ViewEvaluation<Input: Equatable & Sendable, Output: Sendable> {
    /// Zählt fertige Hintergrund-Läufe.
    private var revision = 0
    @ObservationIgnored private let live: LiveEvaluation<Input, Output>

    init(_ evaluate: @escaping @Sendable (Input, MatchBudget?) -> Output) {
        live = LiveEvaluation(evaluate: evaluate)
        live.onChange = { [weak self] in self?.revision += 1 }
    }

    /// Gleiche Eingabe → gespeichertes Ergebnis.
    func value(for input: Input) -> LiveEvaluation<Input, Output>.Value {
        _ = revision
        return live.value(for: input)
    }

    func reset() { live.reset() }
}

/// Auswertung der Test-URL im Regel-Editor; der Editor selbst gleicht im `body` kein Muster ab.
@MainActor
final class EditorEvaluation {
    private let evaluation = ViewEvaluation<RuleEditorReport.Input, RuleEditorReport> {
        RuleEditorReport.make($0, budget: $1)
    }
    private var ruleID: UUID?

    /// Im `body` aufrufbar.
    func outcome(for input: RuleEditorReport.Input) -> TestOutcome {
        // Andere Regel: Ein langsames Muster der vorigen soll sie nicht aufhalten.
        if ruleID != input.rule.id {
            ruleID = input.rule.id
            evaluation.reset()
        }
        let value = evaluation.value(for: input)
        // Ein älteres Ergebnis taugt nur, solange es zur selben Regel mit gleich vielen Zeilen gehört.
        let report = value.latest.flatMap { report in
            report.ruleID == input.rule.id
                && report.test.conditionResults.count == input.rule.conditions.count
                && report.previews.count == input.rule.rewrites.count ? report : nil
        }
        return TestOutcome(report: report, isPending: value.isPending)
    }
}

/// Stand der Auswertung, wie der Editor ihn zeigt.
struct TestOutcome {
    /// Nil, solange es für diese Regel noch kein Ergebnis gibt.
    var report: RuleEditorReport?
    /// `report` gehört zu einer älteren Eingabe, das neue Ergebnis wird berechnet.
    var isPending: Bool

    var result: RuleTestResult? { report?.test }
}

/// Blendet ein Ergebnis ab, das gerade neu berechnet wird – erst nach einem Moment, damit schnelle Läufe
/// nicht flackern.
struct StaleResult: ViewModifier {
    let isStale: Bool

    func body(content: Content) -> some View {
        content
            .opacity(isStale ? 0.45 : 1)
            .animation(isStale ? .easeOut(duration: 0.15).delay(0.15) : nil, value: isStale)
    }
}

/// Kleiner Fortschrittsanzeiger neben einem Ergebnis, das gerade neu berechnet wird.
struct PendingSpinner: View {
    var body: some View {
        ProgressView()
            .controlSize(.mini)
            .accessibilityLabel("Wird geprüft")
    }
}
