import AppKit
import BullpenCore
import BullpenProtocol
import SwiftUI
import UniformTypeIdentifiers

/// Adds a job, and shows first where it would stand and which command does the same.
struct NewRenderScreen: View {
    @Bindable var queue: Queue
    @State private var preview: PreviewAsk.Answer?
    @State private var refusal: String?
    @State private var isAdding = false
    @Environment(\.palette) private var palette

    private var draft: NewRender { queue.draft }

    var body: some View {
        HStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text("New render").font(.title).accessibilityAddTraits(.isHeader)
                        Spacer()
                        PresetMenu(queue: queue)
                    }
                    if let origin = draft.origin { OriginBox(origin: origin, queue: queue) }
                    if hasExtras { further }
                    source
                    if draft.hasFrames { output }
                    priority
                    ending
                }
                .padding(.horizontal, 18).padding(.vertical, 14)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            palette.line.frame(width: 1)
            result.frame(width: 320).frame(maxHeight: .infinity, alignment: .top)
        }
        .background { Stripes() }
        // Again now and then, because the queue goes on.
        .task(id: draft) {
            try? await Task.sleep(for: .milliseconds(250))
            while !Task.isCancelled {
                await look()
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    private func look() async {
        do {
            let answer = try await queue.preview()
            if !Task.isCancelled { (preview, refusal) = (answer, nil) }
        } catch {
            if !Task.isCancelled { (preview, refusal) = (nil, Self.words(error)) }
        }
    }

    static func words(_ error: any Error) -> String {
        switch error {
        case let error as NewRender.Incomplete: error.sentence
        case let problem as Problem: problem.message
        case is Client.Unreachable: "The Bullpen service doesn't answer"
        default: error.localizedDescription
        }
    }

    private var hasExtras: Bool { !draft.extras.isEmpty || !draft.alsoWaitsFor.isEmpty }
    /// What the form has no fields for must not work in secret.
    private var further: some View {
        HStack {
            Text(
                "Other options: \(CommandLineText.quoted(draft.extras.typed + draft.alsoWaitsFor.flatMap { ["--after", "\($0)"] }))"
            )
            .foregroundStyle(palette.quiet).textSelection(.enabled)
            Spacer()
            Button("Remove options") { queue.draft.leaveOutExtras() }.buttonStyle(PlainButton())
        }
    }

    // MARK: What to render

    /// Until somebody types one, the field shows the name that the job gets on its own.
    private var name: some View {
        Field(title: "Name", text: $queue.draft.name, hint: preview?.name ?? "").frame(width: 170)
    }

    private var source: some View {
        FormSection(title: "Source") {
            Pick(
                options: NewRender.Source.allCases.map { ($0, $0.title) }, chosen: $queue.draft.source,
                name: "Source")
            switch draft.source {
            case .blender:
                HStack(alignment: .top, spacing: 16) {
                    FileField(
                        title: "Scene file", text: $queue.draft.scene, kind: .file("Choose a Blender scene"))
                    Field(title: "Frames", text: $queue.draft.frames, hint: "All in the scene").frame(
                        width: 150)
                    Field(title: "Test frames first", text: $queue.draft.testFrames, hint: "None").frame(
                        width: 130)
                    name
                }
            case .ffmpeg:
                HStack(alignment: .top, spacing: 16) {
                    FileField(
                        title: "First frame of the sequence", text: $queue.draft.firstPicture,
                        kind: .file("Choose the first frame"))
                    Field(title: "Frame rate", text: $queue.draft.frameRate, hint: "24").frame(
                        width: 130)
                    name
                }
                HStack(alignment: .top, spacing: 16) {
                    FileField(
                        title: "Audio", text: $queue.draft.audio, hint: "None", kind: .file("Choose audio"))
                    FileField(title: "Save the video as", text: $queue.draft.video, kind: .new("Video.mov"))
                }
            case .command:
                Field(
                    title: "Command", text: $queue.draft.command,
                    hint: "./render.sh --frame {frame} --out {into}")
                Text(
                    draft.plugin.map {
                        "The plug-in \($0.name) renders this frame by frame, so the job can resume, retry failed frames and let quick jobs run in between."
                    }
                        ?? "If you use {frame} and {into}, the command runs once for each frame. That way the job can resume, retry failed frames and let quick jobs run in between."
                )
                .font(.small).foregroundStyle(palette.quiet).fixedSize(horizontal: false, vertical: true)
                HStack(alignment: .top, spacing: 16) {
                    FileField(
                        title: "Working folder", text: $queue.draft.directory,
                        kind: .folder("Choose a folder"))
                    if draft.hasFrames {
                        Field(
                            title: "Frames", text: $queue.draft.frames,
                            hint: draft.plugin == nil ? "1-240" : "All in the scene"
                        ).frame(width: 150)
                        Field(title: "Test frames first", text: $queue.draft.testFrames, hint: "None")
                            .frame(width: 130)
                    }
                    name
                }
            }
            if let missing = draft.missingProgram(path: NewRender.searchPath()) {
                Text(missing).font(.small).foregroundStyle(palette.amber)
            }
        }
    }

    private var output: some View {
        FormSection(title: "Output") {
            FileField(
                title: "Output folder", text: $queue.draft.folder,
                hint: draft.hasUsualPlace
                    ? "Default output folder"
                    : draft.source == .blender || draft.plugin != nil ? "Scene output folder" : "",
                kind: .folder("Choose an output folder"))
            if let note = draft.folderNote {
                Text(note).foregroundStyle(palette.quiet).fixedSize(horizontal: false, vertical: true)
            }
            if let problem = preview?.folderProblem { notice(problem) }
            FileField(
                title: "Copy finished frames to", text: $queue.draft.copyTo, hint: "Off",
                kind: .folder("Choose a folder, for example on another drive"))
            if draft.folder.allSatisfy(\.isWhitespace), let folder = preview?.folder {
                fact("Frames go to", (folder as NSString).abbreviatingWithTildeInPath)
            }
            if let free = preview?.freeDiskBytes { fact("Free disk space", Words.disk(free)) }
            if let size = preview?.sizeBytes, let each = preview?.bytesPerFrame {
                fact(
                    "Estimated size", "\(Words.disk(size)), based on \(Words.disk(each)) per frame last time",
                    isWarning: preview?.freeDiskBytes.map { $0 < size } ?? false)
            }
            if let there = preview?.framesThere { notice(there) }
        }
    }

    private var ending: some View {
        FormSection(title: "When the job ends") {
            Field(
                title: "Run this command", text: $queue.draft.then,
                hint: "For example ./done.sh {state} {folder}")
            if let problem = preview?.afterwardsProblem { notice(problem) }
            Text(
                "Runs once when the job ends, as long as it had started. Bullpen fills in {state} with finished, failed or cancelled, and you can also use {folder}, {name}, {job} and {reason}."
            )
            .font(.small).foregroundStyle(palette.quiet).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func notice(_ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Light(kind: .look)
            Text(text).font(.small).fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }

    private func fact(_ name: String, _ value: String, isWarning: Bool = false) -> some View {
        HStack {
            Text(name).foregroundStyle(palette.quiet)
            Spacer()
            Text(value).foregroundStyle(isWarning ? palette.amber : palette.text)
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: When

    private var priority: some View {
        FormSection(title: "Priority") {
            Pick(
                options: NewRender.Priority.allCases.map { ($0, $0.title) }, chosen: $queue.draft.priority,
                name: "Priority")
            Text(draft.priority.detail).foregroundStyle(palette.quiet)
                .fixedSize(horizontal: false, vertical: true)
            HStack(alignment: .top, spacing: 16) {
                if draft.priority == .manual {
                    menu("Place", Self.shown(draft.place, queue.inLine)) {
                        Button("Next in the queue") { queue.draft.place = .byHand(.next) }
                        ForEach(queue.inLine, id: \.job) { job in
                            Button("Behind \(job.name)") { queue.draft.place = .byHand(.after(job.job)) }
                        }
                        Button("Hold until I start it") { queue.draft.place = .byHand(.hold) }
                    }
                }
                if draft.hasFrames {
                    Field(title: "Render these frames first", text: $queue.draft.firstFrames, hint: "None")
                        .frame(width: 220)
                }
                if draft.hasFrames {
                    if draft.hasEarlyFrames {
                        menu(
                            "Remaining frames", draft.restInBackground ? "In the background" : "Same priority"
                        ) {
                            Button("Same priority") { queue.draft.restInBackground = false }
                            Button("In the background") { queue.draft.restInBackground = true }
                        }
                    }
                    menu(
                        "Frame order", draft.everyNth == 1 ? "In sequence" : "Every \(draft.everyNth)th first"
                    ) {
                        Button("In sequence") { queue.draft.everyNth = 1 }
                        Button("Every 10th first") { queue.draft.everyNth = 10 }
                    }
                }
                menu(
                    "Wait for job to end", queue.unfinished.first { $0.job == draft.waitsFor }?.name ?? "None"
                ) {
                    Button("None") { queue.draft.waitsFor = nil }
                    ForEach(queue.unfinished, id: \.job) { job in
                        Button(job.name) { queue.draft.waitsFor = job.job }
                    }
                }
                Spacer(minLength: 0)
            }
            if draft.hasFrames {
                palette.line.frame(height: 1)
                HStack {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Allow quick jobs between frames").font(.strong)
                        Text("The render pauses for them and then continues with the next frame")
                            .font(.small).foregroundStyle(palette.quiet)
                    }
                    .accessibilityHidden(true)
                    Spacer()
                    Switch(title: "Allow quick jobs between frames", isOn: draft.allowsPauses) {
                        queue.draft.allowsPauses = $0
                    }
                }
            }
        }
    }

    static func shown(_ place: Placement, _ jobs: [JobReport]) -> String {
        switch place {
        case .byHand(.after(let id)):
            jobs.first { $0.job == id }.map { "Behind \($0.name)" } ?? "Next in the queue"
        case .byHand(.hold): "Hold until I start it"
        default: "Next in the queue"
        }
    }

    private func menu(_ title: String, _ shown: String, @ViewBuilder _ content: () -> some View) -> some View
    {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).foregroundStyle(palette.quiet).accessibilityHidden(true)
            Menu(content: content) {
                HStack(spacing: 7) {
                    Text(shown).lineLimit(1)
                    Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
                }
            }
            .menuStyle(.button).menuIndicator(.hidden).buttonStyle(PlainLook()).fixedSize()
            .modifier(FocusRing(radius: 8, outset: 3))
            .accessibilityLabel(title).accessibilityValue(shown)
        }
    }

    // MARK: What it comes to

    private var result: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Queue preview").font(.text(15, .semibold)).padding(.bottom, 10)
                .accessibilityAddTraits(.isHeader)
            if let preview {
                ForEach(Self.nearby(places(preview))) { entry in
                    palette.line.frame(height: 1)
                    HStack(spacing: 12) {
                        Flap(text: "\(entry.place)", size: 22, height: 34, width: 28)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(entry.name).font(.strong).lineLimit(1)
                                .foregroundStyle(entry.isNew ? palette.amber : palette.text)
                            Text(entry.detail).font(.small).foregroundStyle(palette.quiet)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(.vertical, 8)
                    .accessibilityElement(children: .combine)
                }
            } else if let refusal {
                Text(refusal).foregroundStyle(palette.quiet).fixedSize(horizontal: false, vertical: true)
            }
            if let command = try? draft.typed() {
                HStack {
                    Text("Same job in Terminal").font(.strong).accessibilityAddTraits(.isHeader)
                    Spacer()
                    Button("Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(command, forType: .string)
                    }
                    .buttonStyle(PlainButton()).accessibilityLabel("Copy command to add this job")
                }
                .padding(.top, 14).padding(.bottom, 8)
                Text(command)
                    .font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                    .foregroundStyle(Color.hex(0xededea))
                    .frame(maxWidth: .infinity, alignment: .leading).padding(12)
                    .background(Color.hex(0x111111), in: .rect(cornerRadius: 6))
            }
            if let problem = queue.problem {
                Text(problem).foregroundStyle(palette.amber).padding(.top, 12)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button("Add to queue") {
                isAdding = true
                Task {
                    await queue.add()
                    isAdding = false
                }
            }
            .buttonStyle(PlainButton(isOn: true))
            .disabled(preview == nil || isAdding)
            .padding(.top, 16)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
    }

    struct Place: Identifiable {
        var place = 0
        var id: Int { place }
        var name: String
        var detail: String
        var isNew = false
    }

    /// The first ones and the new job with its neighbors. A long queue would push the button off the screen.
    static func nearby(_ places: [Place]) -> [Place] {
        guard places.count > 7, let mine = places.firstIndex(where: \.isNew) else { return places }
        return places.enumerated().filter { $0.offset < 3 || abs($0.offset - mine) <= 1 }.map(\.element)
    }

    /// The new job and all others, as the scheduler would place them.
    private func places(_ preview: PreviewAsk.Answer) -> [Place] {
        let mine = Place(
            name: preview.name, detail: Self.words(preview, draft, queue.unfinished), isNew: true)
        var places = (preview.line ?? [nil]).compactMap { id -> Place? in
            guard let id else { return mine }
            guard let job = queue.unfinished.first(where: { $0.job == id }) else { return nil }
            return Place(
                name: job.name,
                detail: preview.pauses == id ? "Pauses after the current frame" : Wording.activity(job))
        }
        for index in places.indices { places[index].place = index + 1 }
        return places
    }

    static func words(_ preview: PreviewAsk.Answer, _ draft: NewRender, _ jobs: [JobReport]) -> String {
        var words: [String] = []
        if let paused = preview.pauses.flatMap({ id in jobs.first { $0.job == id } }) {
            words.append("Starts once \(paused.name) has finished the current frame")
        } else if preview.startsNow == true {
            words.append("Can start now")
        } else if let reason = preview.reason {
            words.append(reason)
        }
        // Whoever sends an export behind a render has to know that it doesn't check how that went.
        if draft.waitsFor != nil { words.append("This job starts even if that one fails or is cancelled") }
        if draft.hasFrames, !draft.testFrames.isEmpty {
            words.append("The test frames render first, and the rest waits for your approval")
        }
        if draft.restInBackground, draft.hasFrames, draft.hasEarlyFrames {
            words.append("The rest runs in the background")
        }
        if let finish = preview.finish {
            var left = TimeLeft(leastSeconds: 0, mostSeconds: 0, basedOn: .recentFrames)
            (left.earliestFinish, left.latestFinish) = (finish.earliest, finish.latest)
            if let text = Wording.finish(left) { words.append("Estimated finish \(text)") }
        }
        return words.isEmpty ? "Queued" : words.joined(separator: ". ")
    }
}

/// Which job the form was filled in from.
private struct OriginBox: View {
    let origin: NewRender.Origin
    let queue: Queue
    @Environment(\.palette) private var palette

    var body: some View {
        HStack(spacing: 14) {
            if origin.job.latestFrame?.file != nil {
                Thumbnail(job: origin.job, width: 96, height: 54).accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text("Filled in from \(origin.job.name), job \(origin.job.job)").font(.strong).lineLimit(2)
                    .truncationMode(.middle)
                if let note = origin.job.note {
                    Text("Its note: “\(note)”").foregroundStyle(palette.quiet).lineLimit(3).help(note)
                }
                if let variables = origin.again.variables {
                    Text(
                        "Also passes on \(variables.formatted(.list(type: .and).locale(Locale(identifier: "en_US")))), as set for that job"
                    )
                    .foregroundStyle(palette.quiet).lineLimit(3)
                }
            }
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            Button("Clear the form") { Task { await queue.clearDraft() } }.buttonStyle(PlainButton())
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(palette.button, in: .rect(cornerRadius: 6))
        .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(palette.line) }
        .accessibilityElement(children: .contain)
    }
}

/// Presets of this Mac, and job files of a project.
private struct PresetMenu: View {
    let queue: Queue
    @State private var isNaming = false
    @State private var name = ""

    var body: some View {
        Menu {
            ForEach(queue.presets, id: \.name) { preset in
                Button(preset.name) { queue.draft.apply(preset.options) }
            }
            if !queue.presets.isEmpty { Divider() }
            Button("Save as preset…") {
                name = ""
                isNaming = true
            }
            .disabled((try? queue.draft.preset())?.isEmpty ?? true)
            if !queue.presets.isEmpty {
                Menu("Delete preset") {
                    ForEach(queue.presets, id: \.name) { preset in
                        Button(preset.name) { Task { await queue.save(preset: preset.name, nil) } }
                    }
                }
            }
            Divider()
            Button("Open job file…") { open() }
            Button("Save as job file…") { save() }.disabled((try? queue.draft.typed()) == nil)
        } label: {
            HStack(spacing: 7) {
                Text("Presets")
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
            }
        }
        .menuStyle(.button).menuIndicator(.hidden).buttonStyle(PlainLook()).fixedSize()
        .modifier(FocusRing(radius: 8, outset: 3))
        .accessibilityLabel("Presets and job files")
        .alert("Save as preset", isPresented: $isNaming) {
            TextField("Name", text: $name)
            Button("Save") {
                guard let options = try? queue.draft.preset() else { return }
                Task { await queue.save(preset: name, options) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(
                "A preset saves which frames to render, their order and the priority. It doesn't include the scene or the folders."
            )
        }
    }

    private func open() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.message = "Choose a job file"
        guard panel.runModal() == .OK, let file = panel.url else { return }
        do {
            var draft = NewRender()
            draft.plugins = queue.plugins
            try draft.open(
                JobOptions(file: Data(contentsOf: file)),
                in: file.deletingLastPathComponent().path(percentEncoded: false))
            (queue.draft, queue.problem) = (draft, nil)
        } catch { queue.problem = NewRenderScreen.words(error) }
    }

    private func save() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "render.json"
        panel.message =
            "Keep this file with your project. To use it later, run: bullpen add --file render.json"
        guard panel.runModal() == .OK, let file = panel.url else { return }
        do {
            let folder = NewRender.whole(file.deletingLastPathComponent().path(percentEncoded: false))
            try queue.draft.jobFile(in: folder).file.write(to: file, options: .atomic)
            queue.problem = nil
        } catch { queue.problem = NewRenderScreen.words(error) }
    }
}

// MARK: - Parts of a form

struct FormSection<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content
    @Environment(\.palette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.text(15, .semibold)).accessibilityAddTraits(.isHeader)
            content
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.box)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(title)
    }
}

/// One of a few, side by side.
private struct Pick<Value: Hashable>: View {
    let options: [(value: Value, title: String)]
    @Binding var chosen: Value
    let name: String

    var body: some View {
        HStack(spacing: 8) {
            ForEach(options, id: \.value) { option in
                Button {
                    chosen = option.value
                } label: {
                    HStack(spacing: 8) {
                        AppIcon(path: AppIcon.path(of: option.title), size: 18)
                        Text(option.title)
                    }
                    .frame(maxWidth: .infinity, minHeight: 36)
                }
                .buttonStyle(WideButton(isOn: chosen == option.value))
                .accessibilityAddTraits(chosen == option.value ? .isSelected : [])
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(name)
    }
}

/// Like the plain button, and as wide as there is room.
private struct WideButton: PrimitiveButtonStyle {
    let isOn: Bool

    func makeBody(configuration: Configuration) -> some View {
        Button(configuration).buttonStyle(WideLook(isOn: isOn)).modifier(FocusRing(radius: 8, outset: 3))
    }
}

private struct WideLook: ButtonStyle {
    let isOn: Bool
    @Environment(\.palette) private var palette
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.text(13, .medium))
            .foregroundStyle(isOn ? palette.panel : palette.text)
            .background(isOn ? palette.text : palette.button, in: .rect(cornerRadius: 6))
            .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(isOn ? palette.text : palette.line) }
            .opacity(configuration.isPressed ? 0.75 : 1)
            .contentShape(.rect)
    }
}

struct Field: View {
    let title: String
    @Binding var text: String
    var hint = ""
    @Environment(\.palette) private var palette
    @FocusState private var isFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).foregroundStyle(palette.quiet).accessibilityHidden(true)
            TextField(title, text: $text, prompt: Text(hint).foregroundStyle(palette.quiet))
                .labelsHidden()
                .textFieldStyle(.plain)
                .autocorrectionDisabled()
                .focused($isFocused)
                .padding(.horizontal, 10).frame(height: 32)
                .background(palette.button, in: .rect(cornerRadius: 6))
                .overlay {
                    RoundedRectangle(cornerRadius: 6).strokeBorder(isFocused ? palette.text : palette.line)
                }
                .accessibilityLabel(title)
        }
    }
}

/// A path to type, choose or drop.
struct FileField: View {
    enum Kind {
        case file(String)
        case folder(String)
        /// A file that isn't there yet, with a name to begin with.
        case new(String)
    }
    let title: String
    @Binding var text: String
    var hint = ""
    let kind: Kind

    var body: some View {
        HStack(alignment: .bottom, spacing: 8) {
            Field(title: title, text: $text, hint: hint)
            Button("Choose") { choose() }.buttonStyle(PlainButton()).accessibilityLabel("Choose: \(title)")
        }
        .dropDestination(for: URL.self) { files, _ in
            guard let file = files.first, file.isFileURL else { return false }
            text = Self.shown(file)
            return true
        }
    }

    private func choose() {
        let panel: NSSavePanel
        switch kind {
        case .new(let name):
            panel = NSSavePanel()
            panel.nameFieldStringValue = name
        case .file(let words), .folder(let words):
            let open = NSOpenPanel()
            if case .folder = kind { (open.canChooseDirectories, open.canChooseFiles) = (true, false) }
            open.canCreateDirectories = true
            open.message = words
            panel = open
        }
        if panel.runModal() == .OK, let file = panel.url { text = Self.shown(file) }
    }

    private static func shown(_ file: URL) -> String {
        (NewRender.whole(file.path(percentEncoded: false)) as NSString).abbreviatingWithTildeInPath
    }
}
