import AirTrafficCore
import SwiftUI

/// Einstellungen → Allgemein → „Start“: Air Traffic bei der Anmeldung starten.
/// `item == nil` (`--snapshot`): Abschnitt im Zustand „Aus“.
struct LoginItemSettingsSection: View {
    let item: LoginItem?

    static let title = "Bei der Anmeldung starten"

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionHeader(symbol: "power", title: "Start")
            GroupCard {
                GroupRow {
                    Text(Self.title).font(DS.body)
                    Spacer()
                    Toggle(
                        Self.title,
                        isOn: Binding(get: { item?.status.isRegistered ?? false }, set: { item?.setEnabled($0) })
                    )
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                }
                if item?.status == .requiresApproval {
                    GroupRow {
                        StatusPill(.warning, "In den Systemeinstellungen abgeschaltet")
                        Spacer()
                        TextLinkButton("Anmeldeobjekte öffnen …") { item?.openSystemSettings() }
                    }
                }
                if let problem = item?.problem {
                    Text(problem)
                        .font(DS.help)
                        .foregroundStyle(DS.red)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                    Divider().padding(.leading, 12)
                }
                Text("Air Traffic läuft dann schon beim ersten Klick auf einen Link und hält den iCloud-Sync aktuell. Dabei öffnet sich kein Fenster.")
                    .font(DS.help)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
            }
        }
    }
}
