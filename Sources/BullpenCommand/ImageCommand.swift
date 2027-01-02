import ArgumentParser
import BullpenCore
import BullpenPictures
import BullpenProtocol
import Foundation
import UniformTypeIdentifiers

struct ImageCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "image", abstract: "Show an image with its job.",
        discussion: """
            Call this in your script once it has saved an image. The app shows the file with the job. If the file changes \
            later or goes away, it shows the small copy that Bullpen keeps. If you call this several times, the job shows \
            the newest image and keeps the last 20.

              bullpen image render.png

            The app lets you compare the images of jobs with the same name in the same project. So give every version the \
            same --name, and say with --note what is different.

            If the image can't be shown, this says why and still returns 0, so that a good render doesn't count as \
            failed. The same goes for a script that runs without Bullpen.

            Outside the job, or after it has ended, add its number. Then a problem returns the usual exit code:

              bullpen image render.png --job 12
            """)

    @Argument(help: "An image file, such as JPEG, PNG, TIFF or OpenEXR.") var file: String
    @Option(name: .long, help: "The job, if it's not the one this script belongs to.") var job: Int?
    @OptionGroup var who: AsOption
    @OptionGroup var common: Common

    func run() async throws {
        let own = ProcessInfo.processInfo.environment["BULLPEN_JOB"]
        // Someone who names a job from outside wants to know. A script only has its render to report.
        if own == nil, let job { return try await show(in: JobID(job), isPatient: true) }
        do {
            guard let number = job ?? own.flatMap({ Int($0) }) else {
                throw Problem(
                    .notPossibleNow,
                    "This isn't running in a job. To name the job, add its number, such as --job 12")
            }
            try await show(in: JobID(number), isPatient: false)
        } catch {
            Out.aside("Bullpen can't show \((file as NSString).lastPathComponent). \(Self.reason(error))")
        }
    }

    /// In one line, because it ends up between the lines of the script.
    private static func reason(_ error: any Error) -> Substring {
        let text =
            switch error {
            case let problem as Problem: problem.message
            case let gone as Client.Unreachable: Service.explain(gone)
            default: "Something unexpected happened: \(error)"
            }
        return text.prefix { !$0.isNewline }
    }

    /// - Parameter isPatient: Whether to wait for a service that doesn't answer for as long as other commands do. A
    ///   script may call this after every frame, so there it waits only for a quick restart.
    private func show(in job: JobID, isPatient: Bool) async throws {
        let path = JobOptions.whole(file, in: FileManager.default.currentDirectoryPath)
        let ask = try Self.ask(path, job: job, sender: who.sender)
        let report: JobReport
        do {
            // Named twice, it is still the newest one.
            report = try await Service.askPatiently(ask, tries: isPatient ? .max : 2)
        } catch let problem as Problem where problem.code == .unknownAsk {
            throw Problem(
                .notPossibleNow,
                "The Bullpen service is too old to show images. To update it:  bullpen service install")
        }
        if common.json { return try printJSON(report) }
        Out.line("\(path.tilde) is now the image of \(report.name), job \(job).")
        if await isAlone(job) {
            Out.line(
                "To compare another version with it in the app, give that job the same name too, and say with --note what is different."
            )
        }
    }

    /// Whether nothing can be compared with this job. It is said with its first image only, and a script may name many.
    private func isAlone(_ job: JobID) async -> Bool {
        guard let images = try? await Service.ask(ShowAsk(job: job)).details?.images, images.count == 1,
            let tests = try? await Service.ask(SeriesAsk(job: job)).jobs
        else { return false }
        return tests.count == 1
    }

    /// Reads the file here, because the service may not be allowed to open its folder.
    static func ask(_ path: String, job: JobID, sender: Sender) throws -> ImageAsk {
        // Before it is read. If it is saved again meanwhile, it counts as replaced.
        guard let facts = JobImage.look(at: path) else {
            throw Problem(.notPossibleNow, "There is no file \(path.tilde), or it can't be opened")
        }
        let type = UTType(filenameExtension: (path as NSString).pathExtension)
        guard type?.conforms(to: .movie) != true else {
            throw Problem(.notPossibleNow, "\(path.tilde) is a video, and this only takes images")
        }
        guard let copy = SmallCopy(of: path, side: ImageAsk.longestSide, bytes: ImageAsk.mostBytes) else {
            throw Problem(.notPossibleNow, "\(path.tilde) can't be read as an image")
        }
        return ImageAsk(
            job: job, file: path, width: copy.width, height: copy.height, bytes: facts.bytes,
            modifiedAt: facts.modifiedAt, at: Date(), copyData: copy.data, sender: sender)
    }
}
