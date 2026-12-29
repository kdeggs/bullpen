import AppKit
import BullpenCore
import BullpenProtocol
import SwiftUI

/// What the frame on screen is compared with. It goes along from frame to frame.
enum Comparison: Hashable {
    /// The version that was replaced last.
    case replaced
    case job(JobID, String)
    case file(String)

    /// The version of a frame that this means. `nil` if that frame has none.
    func version(in versions: [VersionsAsk.Version]) -> VersionsAsk.Version? {
        switch self {
        case .replaced: versions.first { $0.job == nil }
        case .job(let id, _): versions.first { $0.job == id }
        case .file(let path):
            VersionsAsk.Version(
                file: path, at: Pictures.saved(path), name: (path as NSString).lastPathComponent)
        }
    }

    /// What there is to compare with, each once.
    static func choices(_ versions: [VersionsAsk.Version]) -> [(comparison: Comparison, title: String)] {
        var choices: [(Comparison, String)] = []
        if let last = versions.first(where: { $0.job == nil }) {
            choices.append((.replaced, "The version before, replaced \(Reading.day(last.at))"))
        }
        for version in versions {
            guard let job = version.job, let name = version.name else { continue }
            choices.append((.job(job, name), "\(name), job \(job), \(Reading.day(version.at))"))
        }
        return choices
    }
}

/// Two pictures in the same place. The line between them shows more of one or of the other.
struct CompareView: View {
    let one: (key: Pictures.Key, title: String)
    let other: (key: Pictures.Key, title: String)
    /// From 0 to 1.
    @Binding var wipe: Double
    @State private var pictures: [Pictures.Key: Pictures.Picture] = [:]
    @State private var gone: Set<Pictures.Key> = []

    private var shape: Double {
        guard let known = pictures[other.key] ?? pictures[one.key] else { return 16.0 / 9 }
        return Double(known.width) / Double(max(1, known.height))
    }

    var body: some View {
        GeometryReader { place in
            let edge = place.size.width * wipe
            ZStack(alignment: .leading) {
                Color.hex(0x101111)
                picture(other.key, place.size)
                picture(one.key, place.size).background(Color.hex(0x101111)).mask(alignment: .leading) {
                    Rectangle().frame(width: edge)
                }
                Rectangle().fill(.white).frame(width: 2).offset(x: edge - 1)
            }
            .contentShape(.rect)
            .gesture(
                DragGesture(minimumDistance: 0).onChanged {
                    wipe = min(1, max(0, $0.location.x / max(1, place.size.width)))
                }
            )
            .overlay(alignment: .topLeading) { label("A", one) }
            .overlay(alignment: .topTrailing) { label("B", other) }
        }
        .aspectRatio(shape, contentMode: .fit)
        .task(id: [one.key, other.key]) {
            for key in [other.key, one.key] {
                let new = await Pictures.shared.picture(key)
                guard !Task.isCancelled else { return }
                pictures[key] = new
                if new == nil { gone.insert(key) }
            }
            // The ones from before take much memory.
            pictures = pictures.filter { [one.key, other.key].contains($0.key) }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("A, \(one.title), beside B, \(other.title)")
        .accessibilityValue("\(Wording.percent(wipe * 100)) A")
        .accessibilityAdjustableAction { direction in
            wipe = min(1, max(0, wipe + (direction == .increment ? 0.1 : -0.1)))
        }
    }

    @ViewBuilder private func picture(_ key: Pictures.Key, _ size: CGSize) -> some View {
        if let picture = pictures[key] {
            // A smaller version of the same shape fills the same place, so the same things lie on top of each other.
            Image(decorative: picture.image, scale: 1).resizable().scaledToFit().frame(
                width: size.width, height: size.height)
        } else {
            Text(gone.contains(key) ? "This picture can't be opened" : "Loading")
                .foregroundStyle(Color.hex(0xc9cecb)).frame(width: size.width, height: size.height)
        }
    }

    private func label(_ letter: String, _ which: (key: Pictures.Key, title: String)) -> some View {
        let size = pictures[which.key].flatMap { Wording.size($0.width, $0.height) }
        return
            (Text(letter).bold() + Text(" " + [which.title, size].compactMap(\.self).joined(separator: ", ")))
            .font(.text(12)).foregroundStyle(.white).lineLimit(1)
            .padding(.horizontal, 9).padding(.vertical, 5)
            .background(Color.hex(0x0c0c0c).opacity(0.74), in: .rect(cornerRadius: 6)).padding(12)
    }
}
