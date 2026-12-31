import AppKit
import BullpenCore
import BullpenProtocol
import SwiftUI

/// The room that frames take, by job.
struct DiskBox: View {
    let answer: SpaceAsk.Answer
    let queue: Queue
    @State private var isReviewing = false
    @Environment(\.palette) private var palette

    var body: some View {
        Box(title: "Disk") {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(answer.jobs.prefix(4), id: \.job) { one in
                    Row(one.name, Words.disk(one.bytes + (one.replacedBytes ?? 0)))
                }
                if answer.jobs.isEmpty { Text("No frames yet").foregroundStyle(palette.quiet) }
                if let free = answer.freeBytes {
                    Row(
                        "Free", Words.disk(free) + (answer.totalBytes.map { " of \(Words.disk($0))" } ?? ""),
                        isStrong: true)
                }
                Row(
                    "Room for",
                    answer.framesThatFit.map { "\(Reading.about($0)) more frames like the last ones" })
                if answer.jobs.contains(where: { $0.endedAt != nil }) {
                    Button("Review old frames") { isReviewing = true }.buttonStyle(PlainButton()).padding(
                        .top, 10)
                }
            }
            .padding(.top, 6)
        }
        .sheet(isPresented: $isReviewing) {
            OldFrames(queue: queue) { isReviewing = false }.modifier(Looks())
        }
    }
}

/// Jobs that have ended, to look at their frames once more and let them go.
struct OldFrames: View {
    let queue: Queue
    let close: () -> Void
    @State private var asksAbout: SpaceAsk.Entry?
    @State private var isMoving = false
    @Environment(\.palette) private var palette

    private var jobs: [SpaceAsk.Entry] { (queue.space?.jobs ?? []).filter { $0.endedAt != nil } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Old frames").font(.title).accessibilityAddTraits(.isHeader)
            Text(
                "Frames and previous versions go to the Trash, where you can still get them back. The jobs stay in the history."
            )
            .foregroundStyle(palette.quiet)
            if let problem = queue.problem { Notice(text: problem) { queue.problem = nil } }
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(jobs, id: \.job) { one in row(one) }
                    if jobs.isEmpty {
                        Text("No frames from past jobs.").foregroundStyle(palette.quiet)
                            .padding(16)
                    }
                }
            }
            .frame(height: 380)
            .background(palette.box)
            HStack {
                if isMoving { Text("Moving to the Trash").foregroundStyle(palette.quiet) }
                Spacer()
                Button("Done", action: close).buttonStyle(PlainButton(isOn: true)).keyboardShortcut(
                    .cancelAction)
            }
        }
        .padding(20)
        .frame(width: 720)
        .background(palette.panel)
        .alert(
            "Move the frames of \(asksAbout?.name ?? "") to the Trash?",
            isPresented: Binding(get: { asksAbout != nil }, set: { if !$0 { asksAbout = nil } }),
            presenting: asksAbout
        ) { one in
            Button("Move to Trash", role: .destructive) {
                isMoving = true
                Task {
                    AccessibilityNotification.Announcement("Moving to the Trash").post()
                    let words = await queue.trash(one.job)
                    isMoving = false
                    AccessibilityNotification.Announcement(queue.problem ?? words ?? "").post()
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { one in
            Text(
                "\(Words.count(one.frames, "frame")), \(Words.disk(one.bytes))"
                    + (one.replacedBytes.map { ", plus \(Words.disk($0)) of previous versions" } ?? "")
                    + ". Any files that were changed after rendering are left where they are.")
        }
    }

    private func row(_ one: SpaceAsk.Entry) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(one.name).font(.strong).lineLimit(1)
                    Text(
                        [
                            Words.count(one.frames, "frame"), Words.disk(one.bytes),
                            one.replacedBytes.map { "plus \(Words.disk($0)) of previous versions" },
                            one.endedAt.map { "ended \(Reading.day($0))" },
                        ].compactMap(\.self).joined(separator: ", ")
                    )
                    .font(.small).foregroundStyle(palette.quiet)
                }
                .accessibilityElement(children: .combine)
                Spacer()
                Button("View frames") {
                    queue.pick(one.job)
                    queue.screen = .frames
                    close()
                }
                .buttonStyle(PlainButton()).accessibilityLabel("Look at the frames of \(one.name)")
                Button("Move to Trash") { asksAbout = one }.buttonStyle(PlainButton()).disabled(isMoving)
                    .accessibilityLabel("Move the frames of \(one.name) to the Trash")
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
            palette.line.frame(height: 1)
        }
    }
}
