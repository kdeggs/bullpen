import BullpenCore
import BullpenProtocol
import SwiftUI

/// The note of a job while somebody may be writing it. An agent can change it at the same time.
struct NoteDraft: Equatable {
    /// What is in the field.
    private(set) var text: String
    /// What the service has, as far as whoever writes here has seen it.
    private(set) var known: String
    /// What somebody else has written since then. Nothing is saved until it is clear which one stays.
    private(set) var newer: String?
    private(set) var isSaving = false
    /// Whether the last change came from here, and is kept.
    private(set) var isSaved = false
    private(set) var problem: String?
    /// Whether it can be saved as soon as the service is back.
    private(set) var waitsForService = false
    /// Goes up with every save. An answer that was on its way meanwhile may have the note from before.
    private(set) var saves = 0

    init(_ note: String?) { (text, known) = (note ?? "", note ?? "") }

    /// Without anything to read, it is no note.
    var words: String { text.allSatisfy(\.isWhitespace) ? "" : text }
    var isChanged: Bool { words != known }
    var canSave: Bool { isChanged && !isSaving && newer == nil }

    mutating func type(_ text: String) {
        guard text != self.text else { return }
        self.text = text
        (isSaved, problem, waitsForService) = (false, nil, false)
    }
    mutating func heard(_ note: String?) {
        let note = note ?? ""
        guard !isSaving else { return }
        if note == known {
            newer = nil
        } else if !isChanged {
            (text, known, newer, isSaved) = (note, note, nil, false)
        } else if note == words {
            (known, newer) = (note, nil)
        } else {
            newer = note
        }
    }
    mutating func startSaving() {
        (isSaving, problem, waitsForService) = (true, nil, false)
        saves += 1
    }
    mutating func saved(_ words: String) {
        (isSaving, known, isSaved) = (false, words, words == self.words)
        saves += 1
    }
    mutating func failed(_ why: String?, waitsForService: Bool = false) {
        (isSaving, problem, self.waitsForService) = (false, why, waitsForService)
        saves += 1
    }
    mutating func useNewer() {
        guard let newer else { return }
        (text, known, self.newer, problem) = (newer, newer, nil, nil)
    }
    mutating func keepMine() {
        guard let newer else { return }
        (known, self.newer) = (newer, nil)
    }
}

/// The note of the job, to read and to change.
struct NoteBox: View {
    let job: JobReport
    let queue: Queue
    @FocusState private var isFocused: Bool
    @Environment(\.palette) private var palette

    private var note: NoteDraft? { queue.notes[job.job] }
    private var text: Binding<String> {
        Binding {
            note?.text ?? job.note ?? ""
        } set: {
            queue.type(note: $0, on: job.job)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Note on job \(job.job)").font(.strong).accessibilityAddTraits(.isHeader)
                Spacer()
                if note?.isSaved == true { Text("Saved").font(.small).foregroundStyle(palette.quiet) }
            }
            TextField(
                "Note on \(job.name)", text: text,
                prompt: Text("Write a note").foregroundStyle(palette.quiet), axis: .vertical
            )
            .labelsHidden()
            .textFieldStyle(.plain).lineLimit(4...10)
            .focused($isFocused)
            .padding(.horizontal, 10).padding(.vertical, 8)
            .background(palette.button, in: .rect(cornerRadius: 6))
            .overlay {
                RoundedRectangle(cornerRadius: 6).strokeBorder(isFocused ? palette.text : palette.line)
            }
            .accessibilityLabel("Note on \(job.name)")
            // Until the whole note is here, somebody would change a part of it.
            .disabled(note == nil)
            .onSubmit { save() }
            .onChange(of: isFocused) { if !isFocused { save() } }
            if let newer = note?.newer { changed(newer) }
            if let problem = note?.problem {
                Text("Not saved. \(problem)").font(.small).foregroundStyle(palette.amber)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text("Anyone who opens this job can read it. Agents get it with the job.")
                .font(.small).foregroundStyle(palette.quiet).fixedSize(horizontal: false, vertical: true)
        }
        .padding(.top, 18)
        // Another job was picked, or another screen.
        .onDisappear { save() }
    }

    private func changed(_ newer: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(
                newer.isEmpty
                    ? "Someone removed the note while you were typing. Yours isn't saved yet."
                    : "Someone changed the note while you were typing. Yours isn't saved yet. The new one says:"
            )
            .foregroundStyle(palette.amber).fixedSize(horizontal: false, vertical: true)
            if !newer.isEmpty {
                ScrollView {
                    Text(newer).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 140).fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                Button("Save mine") { Task { await queue.keepMyNote(on: job.job) } }
                Button(newer.isEmpty ? "Discard mine" : "Use the new one") { queue.useNewerNote(on: job.job) }
            }
            .buttonStyle(PlainButton())
        }
        .font(.small)
        .padding(10)
        .background(palette.box, in: .rect(cornerRadius: 6))
        .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(palette.line) }
        .accessibilityElement(children: .contain)
    }

    private func save() { Task { await queue.saveNote(of: job.job) } }
}
