import Foundation

// MARK: - Regex-Auswertung für die Oberfläche

/// Wertet Eingaben der Oberfläche aus, ohne den Main Thread anzuhalten.
///
/// Zuerst ein Versuch sofort mit kleinem Zeitbudget (`MatchLimits.liveBudget`): Fast jedes Muster ist damit
/// in Mikrosekunden fertig, und die Anzeige bleibt ohne Zwischenzustand aktuell. Reicht das Budget nicht,
/// rechnet ein Hintergrund-Lauf mit den vollen Grenzen weiter, und bis dahin gilt `pending`. Es läuft
/// höchstens einer; kommen inzwischen neue Eingaben, zählt danach nur die neueste. Nach einem langsamen Lauf
/// entfällt der sofortige Versuch, bis ein Lauf wieder in das kleine Budget passt.
@MainActor
public final class LiveEvaluation<Input: Equatable & Sendable, Output: Sendable> {
    public enum Value {
        /// Ergebnis für genau diese Eingabe.
        case current(Output)
        /// Wird berechnet; `previous` gehört zu einer älteren Eingabe.
        case pending(previous: Output?)

        public var isPending: Bool { if case .pending = self { true } else { false } }

        /// Aktuelles, sonst letztes Ergebnis.
        public var latest: Output? {
            switch self {
            case .current(let output): output
            case .pending(let previous): previous
            }
        }
    }

    /// Nach jedem fertigen Hintergrund-Lauf: neu abfragen. Nie während `value(for:)`.
    public var onChange: (() -> Void)?

    private let quickBudget: Duration
    /// Budget gesetzt = sofortiger Versuch mit genau diesem Budget; `nil` = volle Grenzen.
    private let evaluate: @Sendable (Input, MatchBudget?) -> Output
    private var last: (input: Input, output: Output)?
    private var wanted: Input?
    private var isRunning = false
    /// Der letzte Lauf passte nicht in das kleine Budget.
    private var isSlow = false
    /// Zählt `reset()`: Ein Lauf von davor liefert nichts mehr.
    private var generation = 0

    public init(
        quickBudget: Duration = MatchLimits.liveBudget,
        evaluate: @escaping @Sendable (Input, MatchBudget?) -> Output
    ) {
        self.quickBudget = quickBudget
        self.evaluate = evaluate
    }

    public func value(for input: Input) -> Value {
        if let last, last.input == input {
            wanted = nil
            return .current(last.output)
        }
        if !isSlow {
            let budget = MatchBudget(quickBudget)
            let output = evaluate(input, budget)
            if !budget.exhausted {
                last = (input, output)
                wanted = nil
                return .current(output)
            }
            isSlow = true
        }
        wanted = input
        startIfNeeded()
        return .pending(previous: last?.output)
    }

    /// Vergisst das letzte Ergebnis und die wartende Eingabe.
    public func reset() {
        last = nil
        wanted = nil
        isSlow = false
        generation += 1
    }

    private func startIfNeeded() {
        guard !isRunning, let input = wanted else { return }
        isRunning = true
        let evaluate = evaluate
        let startedIn = generation
        Task { [weak self] in
            let (output, duration) = await Task.detached(priority: .userInitiated) {
                let clock = ContinuousClock()
                let start = clock.now
                let output = evaluate(input, nil)
                return (output, clock.now - start)
            }.value
            self?.finish(input, output, duration: duration, startedIn: startedIn)
        }
    }

    private func finish(_ input: Input, _ output: Output, duration: Duration, startedIn: Int) {
        isRunning = false
        // Überholt durch `reset()`, oder für eine neuere Eingabe gibt es schon ein Ergebnis.
        let isObsolete = startedIn != generation || wanted == nil
        if !isObsolete {
            last = (input, output)
            isSlow = duration > quickBudget
            if wanted == input { wanted = nil }
        }
        startIfNeeded()
        if !isObsolete { onChange?() }
    }
}
