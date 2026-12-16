import SwiftUI

struct WatchBriefingsView: View {
    @ObservedObject var library: WatchLibrary
    let projectID: UUID
    let inspect: (WatchRun?, UUID?) -> Void
    @State private var selected: String?
    @State private var editing = false
    @State private var focus = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        if let project = library.projects.first(where: { $0.id == projectID }) {
            let cycles = project.cycles
            let current = cycles.first { $0.id == selected } ?? cycles.first
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    Image(systemName: "newspaper").font(.title2)
                    Text("Run briefings").font(.title2.bold())
                    Text(project.name).foregroundStyle(.secondary).lineLimit(1)
                    Spacer()
                    Button("Research focus") { focus = project.objective ?? ""; editing = true }
                    Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
                }.padding(16)
                Divider()
                if editing {
                    HStack {
                        TextField("What are you tracking? Include specific names or keywords.", text: $focus)
                        Button("Cancel") { editing = false }
                        Button("Save") {
                            var copy = project
                            copy.objective = String(focus.prefix(240)).trimmingCharacters(in: .whitespacesAndNewlines)
                            // A changed focus can reorder the evidence numbers.
                            if var runs = copy.runs {
                                for i in runs.indices { runs[i].analysis = nil }
                                copy.runs = runs
                            }
                            library.put(copy)
                            library.scheduleAnalysis(for: copy)
                            editing = false
                        }
                    }.padding(14)
                }
                if let current {
                    HStack(spacing: 0) {
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 5) {
                                ForEach(cycles) { cycle in
                                    Button { selected = cycle.id } label: {
                                        VStack(alignment: .leading, spacing: 5) {
                                            Text(cycle.end.formatted(date: .abbreviated, time: .shortened)).fontWeight(.medium)
                                            Text(cycle.title).foregroundStyle(.secondary)
                                            if !cycle.recap {
                                                Text("\(cycle.checks.count) checked · \(cycle.checks.reduce(0) { $0 + $1.added.count }) collected")
                                                    .font(.caption).foregroundStyle(.secondary)
                                            }
                                            if cycle.failures > 0 { Text("\(cycle.failures) failed").foregroundStyle(.orange) }
                                        }.frame(maxWidth: .infinity, alignment: .leading)
                                            .padding(11).contentShape(Rectangle())
                                            .background(current.id == cycle.id ? Color.accentColor.opacity(0.16) : .clear,
                                                        in: RoundedRectangle(cornerRadius: 10))
                                    }.buttonStyle(.plain)
                                }
                            }.padding(9)
                        }.frame(width: 200).background(.bar)
                        Divider()
                        WatchReport(brief: WatchBriefing(project: project, cycle: current),
                                    objective: project.objective, inspect: inspect)
                            .id(current.id)
                    }
                } else {
                    ContentUnavailableView("Waiting for the first check", systemImage: "clock",
                        description: Text("Use Check now in Watch to start collecting."))
                }
            }.frame(width: 850, height: 570)
        }
    }
}

private struct WatchReport: View {
    let brief: WatchBriefing
    let objective: String?
    let inspect: (WatchRun?, UUID?) -> Void
    @State private var recapAnalysis: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                overview
                if let analysis = brief.cycle.checks.last?.analysis ?? recapAnalysis {
                    VStack(alignment: .leading, spacing: 6) {
                        Label("On-device interpretation", systemImage: "sparkles").font(.caption.bold())
                        Text(verbatim: analysis).lineSpacing(3).textSelection(.enabled)
                    }.padding(14).background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                }
                ForEach(Array(brief.findings.enumerated()), id: \.element.id) { index, card in
                    Divider()
                    VStack(alignment: .leading, spacing: 10) {
                        Text("[\(index + 1)]  " + (index == 0 ? "Key evidence" : card.title)).font(.headline)
                        Text(card.reason).foregroundStyle(.secondary).textSelection(.enabled)
                        ForEach(card.evidence) { item in link(item) }
                    }
                }
                if !brief.changes.isEmpty {
                    Divider()
                    Text("Engagement since the previous reading").font(.headline)
                    ForEach(brief.changes.prefix(3), id: \.item.id) { change in
                        link(change.item, summary: change.text)
                    }
                    if brief.changes.count > 3 {
                        DisclosureGroup("More engagement changes (\(brief.changes.count - 3))") {
                            ForEach(brief.changes.dropFirst(3), id: \.item.id) { change in
                                link(change.item, summary: change.text)
                            }
                        }
                    }
                }
                if !brief.unchangedPages.isEmpty {
                    Text("No text change detected on " + brief.unchangedPages.joined(separator: ", "))
                        .foregroundStyle(.secondary)
                }
                if !brief.other.isEmpty {
                    Divider()
                    DisclosureGroup("Other observations (\(brief.other.count))") {
                        ForEach(brief.other) { item in link(item) }
                    }
                }
                if !brief.cycle.recap { checks }
            }.padding(24).frame(maxWidth: .infinity, alignment: .leading)
        }
        .task(id: objective) {
            recapAnalysis = nil
            if brief.cycle.recap {
                let result = await brief.interpret(objective)
                if !Task.isCancelled { recapAnalysis = result }
            }
        }
    }

    private var overview: some View {
        VStack(alignment: .leading, spacing: 8) {
            let cycle = brief.cycle
            Text(cycle.start.formatted(date: .abbreviated, time: .shortened) + " – " +
                 cycle.end.formatted(date: .omitted, time: .shortened)).font(.subheadline).foregroundStyle(.secondary)
            Text(brief.headline).font(.title.bold())
            Text("\(brief.added) collected · \(brief.older) published before this window · \(brief.changes.count) engagement changes")
                .foregroundStyle(.secondary)
            if let objective, !objective.isEmpty { Text("Focus · " + objective).font(.callout) }
            if cycle.recap {
                Text("Reconstructed from capture times before detailed run history was available.")
                    .font(.caption).foregroundStyle(.secondary)
            } else if cycle.failures > 0 {
                Label("Incomplete coverage · \(cycle.failures) checks failed", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
            }
        }
    }

    private func link(_ item: WatchEvent, summary: String? = nil) -> some View {
        Button { inspect(nil, item.id) } label: {
            HStack {
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text(item.title).fontWeight(.semibold).lineLimit(1)
                        Text(item.date.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary)
                    }
                    Text(verbatim: summary ?? String(item.readingText.prefix(380)).split(whereSeparator: \.isWhitespace).joined(separator: " "))
                        .multilineTextAlignment(.leading).lineLimit(4)
                }
                Spacer()
                Image(systemName: "chevron.right").foregroundStyle(.secondary)
            }.padding(12).background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 9))
        }.buttonStyle(.plain).help("View in timeline")
    }

    private var checks: some View {
        DisclosureGroup("Source checks (\(brief.cycle.checks.count))") {
            ForEach(brief.cycle.checks) { run in
                HStack {
                    Image(systemName: run.error == nil ? "checkmark.circle" : "exclamationmark.triangle")
                        .foregroundStyle(run.error == nil ? Color.green : .orange)
                    VStack(alignment: .leading) {
                        Text(WatchSource(url: run.source).label).lineLimit(1).help(run.source)
                        Text(run.outcome).font(.caption)
                        Text("\(run.finished.formatted()) · \(run.sampled) sampled").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if !run.added.isEmpty || !run.updated.isEmpty {
                        Button("View changes") { inspect(run, nil) }
                    }
                }.padding(.vertical, 5)
            }
        }
    }
}
