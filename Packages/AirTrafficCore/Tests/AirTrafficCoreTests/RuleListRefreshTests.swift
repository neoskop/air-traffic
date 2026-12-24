import Foundation
import Testing
@testable import AirTrafficCore

private func host(_ value: String) -> Condition { .host(TextMatch(op: .equals, value: value)) }

@Suite("Regel-Liste: wann neu aufbauen")
struct RuleListRefreshTests {
    private let config = Config(
        browsers: [AppRef(path: "/Applications/Safari.app")],
        rules: [Rule(name: "Eins", conditions: [host("eins.example")]), Rule(name: "Zwei")]
    )

    private func refresh(_ change: (inout Config) -> Void) -> RuleListRefresh {
        var next = config
        change(&next)
        return RuleListRefresh.needed(from: config, to: next)
    }

    @Test func nothingShownChanged() {
        #expect(refresh { _ in } == .none)
        #expect(refresh { $0.browsers = [] } == .none)
        #expect(refresh { $0.appearance = .dark } == .none)
        #expect(refresh { $0.assistant = AssistantSettings(model: "x") } == .none)
    }

    @Test func typingMayWait() {
        #expect(refresh { $0.rules[0].name = "Eins!" } == .deferred)
        #expect(refresh { $0.rules[0].conditions = [host("eins.example.co")] } == .deferred)
        #expect(refresh { $0.rules[1].rewrites = [Rewrite(pattern: "a", template: "b")] } == .deferred)
        #expect(refresh { $0.rules[1].testURL = "https://example.com" } == .deferred)
    }

    @Test func structureIsImmediate() {
        #expect(refresh { $0.rules.swapAt(0, 1) } == .immediate)
        #expect(refresh { $0.rules.removeLast() } == .immediate)
        #expect(refresh { $0.rules.append(Rule(name: "Drei")) } == .immediate)
        #expect(refresh { $0.rules[0].enabled = false } == .immediate)
        #expect(refresh { $0.rules[0].action = .openFirstRunning(fallback: nil) } == .immediate)
        #expect(refresh { $0.defaultAction = .prompt(.running) } == .immediate)
        #expect(refresh { $0.extensionSettings = ExtensionSettings(applyRules: false) } == .immediate)
        #expect(refresh {
            $0.rules[0].pendingChange = PendingChange(since: Date(timeIntervalSince1970: 0), reason: "neu", previous: nil)
        } == .immediate)
        // Gleiche Anzahl, aber andere Regel an derselben Stelle.
        #expect(refresh { $0.rules[1] = Rule(name: "Zwei") } == .immediate)
    }

    /// Text und Struktur zugleich (z. B. Neuladen von außen): sofort.
    @Test func mixedChangeIsImmediate() {
        #expect(refresh { $0.rules[0].name = "x"; $0.rules[1].enabled = false } == .immediate)
    }
}

@Suite("Start bei der Anmeldung")
struct LoginStartTests {
    @Test func offeredOnlyAfterBecomingDefaultBrowserAndWhenOff() {
        #expect(LoginStart.shouldOffer(becameDefaultBrowser: true, status: .disabled))
        #expect(!LoginStart.shouldOffer(becameDefaultBrowser: false, status: .disabled))
        #expect(!LoginStart.shouldOffer(becameDefaultBrowser: true, status: .enabled))
        #expect(!LoginStart.shouldOffer(becameDefaultBrowser: true, status: .requiresApproval))
    }

    @Test func settingsOpenOnlyWhenStartedByHand() {
        #expect(LoginStart.showsSettings(receivedLink: false, launchedAtLogin: false))
        #expect(!LoginStart.showsSettings(receivedLink: true, launchedAtLogin: false))
        #expect(!LoginStart.showsSettings(receivedLink: false, launchedAtLogin: true))
        #expect(!LoginStart.showsSettings(receivedLink: true, launchedAtLogin: true))
    }

    @Test func toggleShowsRegistration() {
        #expect(LoginItemStatus.enabled.isRegistered)
        #expect(LoginItemStatus.requiresApproval.isRegistered)
        #expect(!LoginItemStatus.disabled.isRegistered)
    }
}

@Suite("Auswahlfenster vorbereiten")
struct CanPromptTests {
    private let safari = Action.open(AppRef(path: "/Applications/Safari.app"))

    @Test func defaultActionAndExtension() {
        #expect(Config().canPrompt)
        #expect(!Config(defaultAction: safari).canPrompt)
        #expect(!Config(defaultAction: .openFirstRunning(fallback: nil)).canPrompt)
        #expect(Config(defaultAction: safari, extensionSettings: ExtensionSettings(fallbackAction: .prompt(.running))).canPrompt)
        #expect(!Config(defaultAction: safari, extensionSettings: ExtensionSettings(applyRules: false)).canPrompt)
    }

    @Test func onlyRulesInEffectCount() {
        var rule = Rule(name: "Auswahl", action: .prompt(.all))
        #expect(Config(rules: [rule], defaultAction: safari).canPrompt)
        rule.enabled = false
        #expect(!Config(rules: [rule], defaultAction: safari).canPrompt)
        rule.enabled = true
        rule.pendingChange = PendingChange(since: Date(timeIntervalSince1970: 0), reason: "neu", previous: nil)
        #expect(!Config(rules: [rule], defaultAction: safari).canPrompt, "wartet auf Freigabe")
        rule.pendingChange?.previous = Rule(id: rule.id, name: "Auswahl", action: .prompt(.all))
        rule.action = safari
        #expect(Config(rules: [rule], defaultAction: safari).canPrompt, "es gilt der freigegebene Stand")
    }
}
