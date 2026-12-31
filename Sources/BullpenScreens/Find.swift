import BullpenCore
import BullpenProtocol
import SwiftUI

/// Finds a job or a frame from anywhere in the app.
struct SearchField: View {
    @Bindable var queue: Queue
    @FocusState private var isFocused: Bool
    @Environment(\.palette) private var palette

    static let finds =
        "Finds jobs by name, agent, folder, command or number, and frames by their number, such as 88 or opening 88"

    var body: some View {
        HStack(spacing: 6) {
            TextField(
                "Find a job or frame", text: $queue.search,
                prompt: Text("Job, agent or frame number").foregroundStyle(palette.quiet)
            )
            .labelsHidden().textFieldStyle(.plain).autocorrectionDisabled()
            .focused($isFocused)
            .onSubmit { Task { await queue.openFirstFound() } }
            .onExitCommand {
                queue.search = ""
                isFocused = false
                queue.leftSearch += 1
            }
            .accessibilityLabel("Find a job or frame").accessibilityHint(Self.finds)
            if !queue.search.isEmpty {
                Button {
                    queue.search = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                }
                .buttonStyle(BareButton()).foregroundStyle(palette.quiet).accessibilityLabel(
                    "Clear the search")
            }
        }
        .help(Self.finds)
        .padding(.horizontal, 10).frame(width: 230, height: 32)
        .background(palette.button, in: .rect(cornerRadius: 6))
        .overlay {
            RoundedRectangle(cornerRadius: 6).strokeBorder(isFocused ? palette.text : palette.line)
        }
        .background {
            Button("Find") { isFocused = true }.keyboardShortcut("f").opacity(0).accessibilityHidden(true)
        }
        // Waits for a pause while somebody types.
        .task(id: queue.search) {
            try? await Task.sleep(for: .milliseconds(200))
            // The queue goes on while somebody reads the results.
            while !Task.isCancelled {
                if queue.screen == .live || !queue.hasSearched { await queue.find() }
                guard queue.isSearching else { return }
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }
}

/// What was found, in the place of the queue.
struct FoundList: View {
    let queue: Queue
    @Environment(\.palette) private var palette

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if queue.found == nil, queue.hasSearched {
                    Text("The service didn't answer the search").foregroundStyle(palette.quiet).padding(16)
                }
                if let found = queue.found {
                    if found.jobs.isEmpty, found.frames.isEmpty {
                        Text("Nothing matches. \(SearchField.finds).").foregroundStyle(palette.quiet).padding(
                            16)
                    }
                    if !found.jobs.isEmpty {
                        title("Jobs")
                        ForEach(found.jobs, id: \.job) { JobRow(job: $0, queue: queue) }
                    }
                    if !found.frames.isEmpty {
                        title("Frames")
                        ForEach(found.frames, id: \.self) { frame in row(frame) }
                    }
                    if found.isCut == true {
                        Text("There are more. Add another word to narrow it down.")
                            .font(.small).foregroundStyle(palette.quiet)
                            .padding(.horizontal, 16).padding(.vertical, 8)
                    }
                }
            }
            .padding(.bottom, 14)
        }
        .background { Stripes() }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Search results")
    }

    private func title(_ text: String) -> some View {
        Text(text).font(.strong).accessibilityAddTraits(.isHeader)
            .padding(.horizontal, 16).padding(.top, 14).padding(.bottom, 6)
    }

    private func row(_ found: FindAsk.Frame) -> some View {
        let isPicked = queue.current == found.job && queue.pickedOlderFrame == found.frame
        return Button {
            queue.open(found)
        } label: {
            HStack {
                Text(found.name).lineLimit(1)
                Spacer()
                Text("Frame \(found.frame.frame)").foregroundStyle(palette.quiet)
            }
            .padding(.horizontal, 16).padding(.vertical, 8)
            .background(isPicked ? palette.button : .clear)
            .contentShape(.rect)
        }
        .buttonStyle(BareButton(radius: 0, outset: 0))
        .accessibilityAddTraits(isPicked ? .isSelected : [])
    }
}

/// What happened to a job, line by line.
struct LogSheet: View {
    let job: JobReport
    let queue: Queue
    @State private var lines: [LogAsk.Line] = []
    @State private var problem: String?
    @State private var position = ScrollPosition(edge: .bottom)
    @State private var isAtEnd = true
    @Environment(\.palette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Log of \(job.name)").font(.title).lineLimit(1).accessibilityAddTraits(.isHeader)
            Group {
                if lines.isEmpty {
                    Text(problem ?? "").foregroundStyle(palette.amber).padding(12)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                } else {
                    // Only once there are lines, so that it opens at the newest one, which is what somebody looks for.
                    // Whoever reads further up stays there.
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 4) {
                            ForEach(lines, id: \.number) { line in row(line) }
                        }
                        .padding(12)
                    }
                    .defaultScrollAnchor(.bottom, for: .initialOffset).defaultScrollAnchor(
                        .top, for: .alignment
                    )
                    .scrollPosition($position)
                    .onScrollGeometryChange(for: Bool.self) {
                        $0.visibleRect.maxY >= $0.contentSize.height - 30
                    } action: { _, new in
                        isAtEnd = new
                    }
                    .onChange(of: lines.count) { if isAtEnd { position.scrollTo(edge: .bottom) } }
                }
            }
            .frame(height: 420)
            .background(palette.box)
            if let problem, !lines.isEmpty { Text(problem).foregroundStyle(palette.amber) }
            HStack(spacing: 8) {
                if let file = job.log, FileManager.default.fileExists(atPath: file) {
                    Button("Open program log") {
                        NSWorkspace.shared.open(URL(filePath: file))
                    }
                    .buttonStyle(PlainButton())
                }
                Spacer()
                Button("Done") { queue.logOf = nil }.buttonStyle(PlainButton(isOn: true))
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 720)
        .background(palette.panel)
        .task {
            while !Task.isCancelled {
                do {
                    lines += try await queue.log(of: job.job, after: lines.last?.number)
                    problem = nil
                } catch { problem = NewRenderScreen.words(error) }
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }
    private func row(_ line: LogAsk.Line) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(Wording.when(line.at)).foregroundStyle(palette.quiet).frame(width: 130, alignment: .leading)
            Text(line.text).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
        }
        .accessibilityElement(children: .combine)
    }
}
