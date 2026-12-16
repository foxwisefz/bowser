import AppKit
import SwiftUI
import BowserSurfaceKit

extension BrowserWindowController {
    func showAsk(draft: String = "", start: Bool = false) {
        guard let tab = activeTab else { return }
        if pageFindBar?.isHidden == false { pageFindBar?.dismiss() }
        let session = tab.ask ?? AskSession(tab: tab)
        tab.ask = session
        session.receive(session.model.snapshot)
        session.visible = true
        if !draft.isEmpty { session.draft = draft }
        restoreAsk()
        session.captureSelection(start: start)
    }

    func dismissAsk() {
        activeTab?.ask?.visible = false
        restoreAsk()
        if let tab = activeTab { window?.makeFirstResponder(tab.webView) }
    }

    func restoreAsk() {
        askHost?.removeFromSuperview()
        askHost = nil
        container.askInset = 0
        guard let session = activeTab?.ask, session.visible, let root = window?.contentView else { return }
        dismissLearning()
        let panel = AskPanel(session: session, dismiss: { [weak self] in self?.dismissAsk() },
                             layout: { [weak self] in self?.layoutAsk() })
        let view = NSHostingView(rootView: panel)
        view.sizingOptions = []
        view.wantsLayer = true
        view.layer?.shadowOpacity = 0.16
        view.layer?.shadowRadius = 12
        view.layer?.shadowOffset = CGSize(width: 0, height: -4)
        askHost = view
        root.addSubview(view, positioned: .above, relativeTo: nil)
        layoutAsk()
    }

    func layoutAsk() {
        guard let view = askHost, let root = window?.contentView, let session = activeTab?.ask else { return }
        let bounds = root.bounds
        let pinned = session.pinned && bounds.width >= 680
        let width = min(session.width, max(0, bounds.width - (pinned ? 350 : 24)))
        container.askInset = pinned ? width + 18 : 0
        let top = bounds.height - 56
        let available = max(0, top - 14)
        let height = pinned ? available : min(available, view.rootView.preferredHeight)
        view.frame = NSRect(x: bounds.width - width - 12, y: top - height, width: width, height: height)
    }
}

struct AskPanel: View {
    @ObservedObject var session: AskSession
    let dismiss: () -> Void
    let layout: () -> Void
    @FocusState private var focused: Bool
    @State private var initialWidth: CGFloat?
    @State private var confirmDelete = false

    var preferredHeight: CGFloat {
        let transcript = session.empty ? 0 : min(400, max(96, session.transcriptHeight))
        return 96 + transcript + (session.selection.isEmpty ? 0 : 32) + (session.error == nil ? 0 : 54)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            if !session.empty {
                Divider()
                conversation
                Divider()
            } else if session.pinned { Spacer(minLength: 0) }
            if let error = session.error {
                HStack {
                    Text(error).font(.callout).foregroundStyle(.secondary).lineLimit(3)
                    Spacer()
                    Button { session.error = nil } label: { Image(systemName: "xmark.circle") }.help("Clear message")
                }.padding(.horizontal, 14).padding(.top, 6)
            }
            if !session.selection.isEmpty {
                HStack {
                    Image(systemName: "quote.opening")
                    Text(session.selection).lineLimit(1)
                    Spacer()
                    Button { session.selection = "" } label: { Image(systemName: "xmark.circle.fill") }.help("Remove selection")
                }.font(.caption).foregroundStyle(.secondary).padding(.horizontal, 10).frame(height: 26)
                    .background(.quaternary, in: .capsule).padding(.horizontal, 12).padding(.top, 4)
            }
            composer
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .buttonStyle(.plain)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(.primary.opacity(0.15)))
        .overlay(alignment: .leading) {
            if session.pinned {
                Capsule().fill(.secondary.opacity(0.35)).frame(width: 3, height: 30)
                    .padding(.horizontal, 4).contentShape(Rectangle())
                    .gesture(DragGesture(coordinateSpace: .global).onChanged { value in
                        if initialWidth == nil { initialWidth = session.width }
                        session.width = min(700, max(320, (initialWidth ?? 394) - value.translation.width))
                        layout()
                    }.onEnded { _ in initialWidth = nil })
            }
        }
        .onAppear { focused = true }
        .onChange(of: preferredHeight) { _, _ in layout() }
        .alert("Delete this conversation?", isPresented: $confirmDelete) {
            Button("Delete", role: .destructive) { session.deleteConversation() }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Exported files and website changes will stay in place.") }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "sparkles").foregroundStyle(Color.accentColor)
            Text(session.host.isEmpty ? "Ask Bowser" : session.host).font(.callout.weight(.medium)).lineLimit(1)
            Spacer(minLength: 0)
            Menu {
                if session.empty && !session.working {
                    Button("Bowser · Configured provider") { session.local = false }
                    if AskSession.localAvailable {
                        Button("On My Mac · Read only") { session.local = true }
                    }
                }
                Button("New conversation") { session.open(); focused = true }.disabled(session.working)
                if !session.previous.isEmpty {
                    Section("On this page") {
                        ForEach(session.previous) { item in
                            Button(item.name) { session.open(item); focused = true }.disabled(session.working)
                        }
                    }
                }
                if let project = session.project, project.status == "active", session.undoID == nil {
                    Button("Always do this…") { session.makeReusable() }.disabled(session.busy)
                }
                if session.project != nil {
                    Button("Delete conversation…", role: .destructive) { confirmDelete = true }.disabled(session.busy)
                }
            } label: {
                HStack(spacing: 3) {
                    Text(session.local ? "On My Mac" : "Bowser").font(.caption.weight(.medium))
                    Image(systemName: "chevron.down").font(.system(size: 9, weight: .bold))
                }
            }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("Assistant and conversations")
            Button { session.pinned.toggle(); layout() } label: {
                Image(systemName: session.pinned ? "pin.fill" : "pin")
            }.help(session.pinned ? "Float over page" : "Pin beside page")
            Button(action: dismiss) { Image(systemName: "xmark") }.help("Dismiss (Esc)")
        }.foregroundStyle(.secondary).padding(.horizontal, 16).frame(height: 40)
    }

    private var composer: some View {
        HStack(alignment: .center, spacing: 10) {
            TextField(session.empty ? (session.selection.isEmpty ? "Ask about this page…" : "Ask about this selection…") : "Ask a follow-up…", text: $session.draft)
                .focused($focused).textFieldStyle(.plain).font(.system(size: 15))
                .onSubmit { session.submit() }.accessibilityLabel("Ask Bowser")
            if session.working {
                if session.pending != nil { ProgressView().controlSize(.small) }
                else {
                    Button { session.stop() } label: { Image(systemName: "stop.circle.fill").font(.title) }.help("Stop")
                }
            } else {
                Button { session.submit() } label: {
                    Image(systemName: "arrow.up.circle.fill").font(.title)
                        .foregroundStyle(session.canSend ? Color.accentColor : Color.secondary.opacity(0.45))
                }.disabled(!session.canSend).help("Send (Return)")
            }
        }.padding(.horizontal, 14).frame(height: 50)
    }

    private var conversation: some View {
        ScrollViewReader { reader in
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(session.answers) { turn in
                        question(turn.question)
                        if !turn.answer.isEmpty { answer(turn.answer) }
                    }
                    if let project = session.project { transcript(project) }
                    ForEach(session.sources) { source in
                        Button { session.showSource(source) } label: {
                            Label(source.label, systemImage: "arrow.up.right.square").lineLimit(1)
                        }.help(source.id.absoluteString).foregroundStyle(Color.accentColor).font(.callout)
                    }
                    if session.working {
                        HStack {
                            ProgressView().controlSize(.small)
                            Text(session.generating ? "On My Mac" : (session.operation.isEmpty ? "Reading this page…" : session.operation))
                                .lineLimit(2).foregroundStyle(.secondary)
                        }
                    }
                    Color.clear.frame(height: 1).id("end")
                }.padding(.horizontal, 16).padding(.vertical, 12).frame(maxWidth: .infinity, alignment: .leading)
                    .onGeometryChange(for: CGFloat.self) { ceil($0.size.height) } action: { height in
                        session.transcriptHeight = height
                    }
            }
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .onChange(of: session.sources.count) { _, _ in reader.scrollTo("end", anchor: .bottom) }
            .onChange(of: session.project?.turns.last?.id ?? session.answers.last?.id.uuidString) { _, _ in
                reader.scrollTo("end", anchor: .bottom)
            }
        }
    }

    private func question(_ text: String) -> some View {
        Text(text).textSelection(.enabled).padding(.horizontal, 12).padding(.vertical, 8)
            .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 14))
            .frame(maxWidth: .infinity, alignment: .trailing)
    }

    @ViewBuilder private func answer(_ text: String) -> some View {
        Text(text).font(.system(size: 14)).lineSpacing(3).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        HStack(spacing: 14) {
            if let quote = AskSession.quote(text) {
                Button("Show me where", systemImage: "text.magnifyingglass") { session.locate(quote) }
            }
            Button("Copy", systemImage: "doc.on.doc") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            }
        }.foregroundStyle(.secondary).font(.caption)
    }

    @ViewBuilder private func transcript(_ project: ModSmithProject) -> some View {
        ForEach(project.turns) { turn in
            if turn.role == "user" { question(turn.displayText) }
            if turn.role == "assistant" {
                if let label = turn.outcomeLabel, turn.status != "active" { Text(label).font(.caption.bold()).foregroundStyle(.orange) }
                answer(turn.displayText)
                if let reason = turn.pauseExplanation { Text(reason).foregroundStyle(.secondary) }
            }
        }
        ForEach(project.artifacts ?? []) { file in
            Button(file.name, systemImage: "doc") {
                if FileManager.default.fileExists(atPath: file.path) {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: file.path)])
                } else { session.error = "This file was moved or deleted." }
            }.foregroundStyle(Color.accentColor)
        }
        if let step = project.nextStep {
            Text(step.title).bold()
            Text(step.detail)
            ForEach(step.options ?? []) { option in
                Button(option.label) { session.submit("answer", option: option.id) }.buttonStyle(.bordered).help(option.description)
            }
        }
        if project.canContinue && project.nextStep?.action != "reply" {
            Button(project.canRetry ? "Try again" : "Resume") { session.submit(project.recoveryAction) }.buttonStyle(.bordered)
        }
        if project.status == "active" && session.undoID != nil {
            HStack {
                Button("Undo", systemImage: "arrow.uturn.backward") { session.undo() }
                Button("Always do this", systemImage: "sparkles") { session.makeReusable() }
                    .help("Review a reusable mod for this site").disabled(session.busy)
            }.buttonStyle(.bordered).controlSize(.small)
        }
    }
}
