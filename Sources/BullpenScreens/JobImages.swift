import BullpenCore
import BullpenPictures
import BullpenProtocol
import SwiftUI

extension JobReport {
    /// The image to show for a job, in place of its newest frame. In a sequence, a frame that came later is newer.
    var shownImage: JobImage? {
        guard let image else { return nil }
        if let frame = latestFrame, framesTotal ?? 1 > 1, frame.at > image.at { return nil }
        return image
    }
    /// A script or another command, which has no frames. All there can be to see is an image that it names.
    var hasOnlyImages: Bool { framesTotal == nil && latestFrame == nil && awaitsScene != true }
}

/// The file that shows an image: the one that the script named, or the small copy if that one isn't the same any more.
struct ImageFile: Equatable, Sendable {
    let image: JobImage
    var key: Pictures.Key
    /// What became of the file. `unknown` also if it is there and can't be opened.
    var original: JobImage.Original
    var isOriginal: Bool { original == .same }

    static let side = 2400
    static func small(_ image: JobImage, side: Int = Self.side) -> Pictures.Key {
        .init(path: image.copyFile, at: image.at, side: side)
    }

    /// Which one it is, with its own size.
    func words(_ width: Int, _ height: Int) -> String {
        Self.words("\(width) × \(height)", isOriginal: isOriginal)
    }
    /// - Parameter isOriginal: `nil` if there is only one file that it can be.
    static func words(_ size: String, isOriginal: Bool?) -> String {
        isOriginal.map { "\($0 ? "Original" : "Small copy"), \(size)" } ?? size
    }
    /// Whether the file is still as the script saved it.
    var fate: String {
        switch original {
        case .same: "The file is as the script saved it."
        case .replaced: "The file was replaced later, so this is the small copy that Bullpen kept."
        case .gone: "The file is no longer there, so this is the small copy that Bullpen kept."
        case .unknown: "The file can't be opened, so this is the small copy that Bullpen kept."
        }
    }
}

extension Pictures {
    /// Finds out which file shows an image, and reads it if that is the original.
    ///
    /// - Parameter before: The answer from the last time, which saves reading the original again.
    func file(of image: JobImage, look: String?, before: ImageFile? = nil) async -> ImageFile {
        // Messages have times to the second.
        let saved = image.modifiedAt.addingTimeInterval(-1)...image.modifiedAt.addingTimeInterval(1)
        let key = Key(path: image.file, at: image.modifiedAt, side: ImageFile.side, look: look, saved: saved)
        var original = await original(of: image)
        if original == .same {
            if let before, before.isOriginal, before.key == key { return before }
            let isReadable = await picture(key) != nil
            // It may have been saved again while it was read.
            original = await self.original(of: image)
            if original == .same {
                if isReadable { return .init(image: image, key: key, original: .same) }
                original = .unknown
            }
        }
        return .init(image: image, key: ImageFile.small(image), original: original)
    }
}

/// The image of a job, fitted into all the room there is.
struct ImageView: View {
    let job: JobReport
    let image: JobImage
    /// `nil` until it is known.
    let file: ImageFile?
    let zoomer: Zoomer
    /// Whether another job is the one in the list, so that the name alone wouldn't say whose image this is.
    var isOther = false
    @State private var picture: (key: Pictures.Key, picture: Pictures.Picture)?
    /// The one that couldn't be read.
    @State private var unreadable: Pictures.Key?
    @Environment(\.displayScale) private var scale

    private var key: Pictures.Key? { file?.key }
    private var known: Pictures.Picture? {
        guard let key else { return nil }
        if let picture, picture.key == key { return picture.picture }
        return Pictures.shared.known(key)
    }
    private var words: String? { known.flatMap { file?.words($0.width, $0.height) } }

    var body: some View {
        ZStack {
            Color.hex(0x101111)
            // The one from the row of tests can stand in for a moment.
            if let picture = known ?? Pictures.shared.known(TestThumbnail.key(of: image)) {
                GeometryReader { place in
                    let room = Zoom.Room(picture, place.size, scale: scale)
                    ZoomedPicture(key: key, picture: picture, room: room, zoom: zoomer.zoom)
                        .onChange(of: room, initial: true) { zoomer.take([room]) }
                }
            } else if key == nil || key != unreadable {
                AfterAMoment { WarmingUp(words: "The image is loading") }
            } else {
                Text("The image can't be shown").foregroundStyle(Color.hex(0xc9cecb))
            }
        }
        .overlay(alignment: .top) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 0) {
                    Text(isOther ? "\(job.name), job \(job.job)" : job.name).font(.text(12, .semibold))
                    Text((image.file as NSString).lastPathComponent).truncationMode(.middle)
                }
                .onPicture()
                Spacer(minLength: 12)
                if let words { Text(words).fixedSize().onPicture() }
            }
            .padding(12)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isImage)
        .accessibilityLabel(
            known == nil && key != nil && key == unreadable
                ? "The image of \(job.name) can't be shown"
                : ["Image of \(job.name), job \(job.job)", words].compactMap(\.self).joined(separator: ". ")
        )
        .accessibilityValue(zoomer.spoken ?? "")
        .modifier(Zooms(zoomer: zoomer))
        .task(id: key) {
            guard let key else { return }
            let new = await Pictures.shared.picture(key)
            guard !Task.isCancelled else { return }
            if let new { picture = (key, new) }
            unreadable = new == nil ? key : nil
        }
    }
}

/// In place of the image, for a script or a command that hasn't named one.
struct NoImage: View {
    let job: JobReport
    static let command = "bullpen image look.png"

    var body: some View {
        // The ground is dark in both looks.
        let palette = Palette.dark
        ZStack {
            Color.hex(0x101111)
            if job.hasEnded {
                VStack(spacing: 10) {
                    Text("The script didn't name an image").foregroundStyle(palette.text)
                    Text("To show one here, it can name the file:").foregroundStyle(palette.quietOnStage)
                    Text(Self.command).font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                        .foregroundStyle(palette.text)
                        .padding(.horizontal, 12).padding(.vertical, 8)
                        .background(palette.box, in: .rect(cornerRadius: 6))
                }
                .padding(16)
            } else {
                Text("No image yet").foregroundStyle(palette.quietOnStage)
            }
        }
    }
}

/// Where the image of a job is, and what became of its file. A part of the right column.
struct ImageFacts: View {
    let image: JobImage
    /// `nil` until it is known.
    let file: ImageFile?
    @Environment(\.palette) private var palette

    var body: some View {
        let path = image.file as NSString
        VStack(alignment: .leading, spacing: 0) {
            Text("Image").font(.strong).padding(.top, 16).padding(.bottom, 6).accessibilityAddTraits(
                .isHeader)
            Row("File", path.lastPathComponent)
            Row("Folder", Wording.path(path.deletingLastPathComponent))
            if let file {
                Text(file.fate).foregroundStyle(palette.quiet)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 11).padding(.vertical, 9)
                    .background(palette.box, in: .rect(cornerRadius: 6)).padding(.top, 8)
            }
        }
    }
}
