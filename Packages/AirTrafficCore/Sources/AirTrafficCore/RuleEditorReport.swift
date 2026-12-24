import Foundation

// MARK: - Auswertungen des Regel-Editors

/// Alles, was der Regel-Editor für die Test-URL anzeigt, in einem Durchlauf: Testergebnis, Treffer-Vorschau
/// je Umschreibung und – bei einer wartenden Änderung – das Ergebnis vorher und nachher.
///
/// So steht kein Regex-Abgleich im SwiftUI-`body`, und die Auswertung kann abseits des Main Threads laufen
/// (`LiveEvaluation`).
public struct RuleEditorReport: Sendable, Equatable {
    /// Eingaben, von denen der Bericht abhängt.
    public struct Input: Sendable, Equatable {
        public var rule: Rule
        public var url: URL
        public var context: LinkContext
        /// Alle Regeln, für den Hinweis auf eine frühere Regel, die zuerst greift.
        public var rules: [Rule]

        public init(rule: Rule, url: URL, context: LinkContext, rules: [Rule]) {
            self.rule = rule
            self.url = url
            self.context = context
            self.rules = rules
        }
    }

    public var ruleID: UUID
    public var test: RuleTestResult
    /// Erster Treffer je Umschreibung auf ihrer Eingabe, gleiche Reihenfolge wie `rule.rewrites`.
    public var previews: [Rewriter.PreviewMatch]
    /// Umschreibungen des freigegebenen Stands; nil ohne wartende Änderung und bei neu angelegten Regeln.
    public var approvedOutput: Rewriter.Output?
    /// Umschreibungen des wartenden Stands; nil ohne wartende Änderung.
    public var pendingOutput: Rewriter.Output?

    /// `budget` gesetzt = alle Teile teilen sich dieses Budget (sofortiger Versuch der Oberfläche);
    /// `nil` = je Teil die üblichen Grenzen aus `MatchLimits`.
    public static func make(_ input: Input, budget: MatchBudget? = nil) -> RuleEditorReport {
        let rule = input.rule
        let test = RuleEngine.test(
            rule: rule, url: input.url, context: input.context, rules: input.rules, budget: budget ?? MatchBudget()
        )
        var text = input.url.absoluteString
        let previews = zip(rule.rewrites, test.rewriteSteps).map { rewrite, step in
            defer { text = step }
            return Rewriter.previewMatch(for: rewrite, in: text, budget: budget ?? MatchBudget(MatchLimits.previewBudget))
        }
        let approved = rule.pendingChange?.previous.map {
            Rewriter.apply($0.rewrites, to: input.url, budget: budget ?? MatchBudget())
        }
        let pending = rule.pendingChange.map { _ in
            Rewriter.apply(rule.rewrites, to: input.url, budget: budget ?? MatchBudget())
        }
        return RuleEditorReport(
            ruleID: rule.id, test: test, previews: previews, approvedOutput: approved, pendingOutput: pending
        )
    }
}

/// Eingaben der URL-Prüfung im Tab „Regeln“ (für `LiveEvaluation`).
public struct RuleCheckInput: Sendable, Equatable {
    public var url: URL
    public var context: LinkContext
    public var rules: [Rule]
    public var defaultAction: Action

    public init(url: URL, context: LinkContext, config: Config) {
        self.url = url
        self.context = context
        rules = config.rules
        defaultAction = config.defaultAction
    }

    public func result(budget: MatchBudget? = nil) -> RuleCheckResult {
        RuleEngine.check(
            url: url, context: context, config: Config(rules: rules, defaultAction: defaultAction),
            budget: budget ?? MatchBudget()
        )
    }
}
