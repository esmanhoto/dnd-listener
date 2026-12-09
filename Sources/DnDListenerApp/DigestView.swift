import ListenerCore
import SwiftUI

struct DigestView: View {
    let digest: SessionDigest

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text(digest.summary)
                    .textSelection(.enabled)

                if !digest.events.isEmpty {
                    section("Events") {
                        ForEach(Array(digest.events.enumerated()), id: \.offset) { _, event in
                            bullet {
                                Text("\(event.who ?? DigestGenerator.sceneLabel): ").bold() + Text(event.what)
                            }
                        }
                    }
                }

                if !digest.loot.isEmpty {
                    section("Loot") {
                        ForEach(Array(digest.loot.enumerated()), id: \.offset) { _, loot in
                            bullet {
                                Text(loot.item).bold()
                                    + (loot.recipient.map { Text("  →  \($0)") } ?? Text(""))
                                    + (loot.notes.map { Text("  \($0)").foregroundStyle(.secondary) } ?? Text(""))
                            }
                        }
                    }
                }

                if !digest.npcs.isEmpty {
                    section("NPCs") {
                        ForEach(Array(digest.npcs.enumerated()), id: \.offset) { _, npc in
                            bullet {
                                Text(npc.name).bold()
                                    + (npc.description.map { Text(" — \($0)") } ?? Text(""))
                                    + Text(DigestGenerator.heardAs(npc.heardAs)).foregroundStyle(.secondary)
                            }
                        }
                    }
                }

                if !digest.locations.isEmpty {
                    section("Locations") {
                        ForEach(Array(digest.locations.enumerated()), id: \.offset) { _, location in
                            bullet {
                                Text(location.name).bold()
                                    + (location.description.map { Text(" — \($0)") } ?? Text(""))
                                    + Text(DigestGenerator.heardAs(location.heardAs)).foregroundStyle(.secondary)
                            }
                        }
                    }
                }

                if !digest.plotThreads.isEmpty {
                    section("Plot threads") {
                        ForEach(Array(digest.plotThreads.enumerated()), id: \.offset) { _, thread in
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                statusBadge(thread.status)
                                (Text(thread.title).bold()
                                    + (thread.notes.map { Text(" — \($0)") } ?? Text("")))
                                    .textSelection(.enabled)
                            }
                        }
                    }
                }

                if !digest.quotes.isEmpty {
                    section("Quotes") {
                        ForEach(Array(digest.quotes.enumerated()), id: \.offset) { _, quote in
                            bullet {
                                Text("“\(quote.quote)”").italic()
                                    + Text("  — \(quote.speaker)").foregroundStyle(.secondary)
                            }
                        }
                    }
                }

                if let recap = digest.recap {
                    section("Previously on…") {
                        Text(recap)
                            .italic()
                            .textSelection(.enabled)
                    }
                }

                if let discarded = digest.discarded, !discarded.isEmpty {
                    section("Discarded by grounding check") {
                        ForEach(Array(discarded.enumerated()), id: \.offset) { _, item in
                            bullet { Text(item).foregroundStyle(.orange) }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func section(_ title: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline)
            content()
        }
    }

    private func bullet(_ content: () -> Text) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text("•").foregroundStyle(.secondary)
            content().textSelection(.enabled)
        }
    }

    private func statusBadge(_ status: String) -> some View {
        let color: Color =
            switch status {
            case "new": .blue
            case "advanced": .purple
            case "resolved": .green
            default: .secondary
            }
        return Text(status)
            .font(.caption2)
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(color.opacity(0.15))
            .foregroundStyle(color)
            .clipShape(Capsule())
    }
}
