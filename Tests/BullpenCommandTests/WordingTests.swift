import BullpenCore
import BullpenMac
import BullpenProtocol
import BullpenSetup
import Foundation
import Testing

@testable import BullpenCommand

@Suite("What the command says")
struct WordingTests {
    private let plain = Style(isColored: false)
    private let added = Date(timeIntervalSince1970: 1_800_000_000)

    private func job(_ state: JobReport.State, _ change: (inout JobReport) -> Void = { _ in }) -> JobReport {
        var job = JobReport(
            job: JobID(12), name: "Opening shot", state: state, submittedBy: "Claude Code", addedAt: added,
            command: ["blender", "-b", "opening shot.blend", "-a"])
        change(&job)
        return job
    }

    @Test("Nothing that somebody typed is ignored without a word")
    func ignored() {
        var turn = TurnAsk(command: ["r"], directory: "/", sender: Sender(name: "You"))
        #expect(PlaceInside.ignored(turn, in: 12) == nil)
        turn.placement = .byHand(.hold)
        #expect(PlaceInside.ignored(turn, in: 12) == "--priority has no effect here. It belongs to job 12.")
        turn.note = "Warmer"
        #expect(
            PlaceInside.ignored(turn, in: 12)
                == "--note and --priority have no effect here. They belong to job 12.")

        let (old, new) = (ProtocolVersion(major: 1, minor: 1), ProtocolVersion.current)
        #expect(Service.ignored(["--note"], by: old)?.contains("ignores --note. To update it:") == true)
        #expect(Service.ignored([], by: old) == nil && Service.ignored(["--note"], by: new) == nil)
    }

    @Test("Jobs with the same name are told apart by their notes, and others keep their lines short")
    func sameNames() {
        func job(_ id: Int, _ name: String, _ note: String?) -> JobReport {
            var job = JobReport(
                job: JobID(id), name: name, state: .finished, submittedBy: "You", addedAt: Date(),
                command: ["r"])
            (job.note, job.took) = (note, 16)
            return job
        }
        let long = String(repeating: "Closer. ", count: 20)
        let text = StatusCommand.text(
            .init(
                rendering: [], line: [],
                ended: [
                    job(4, "Poster", "Camera closer\nSecond line"), job(3, "poster", long),
                    job(2, "Bake", "Night"),
                    job(1, "Poster", nil),
                ]), plain)
        let lines = text.split(separator: "\n").dropFirst().map(String.init)
        #expect(lines[0].hasSuffix("Completed in 16 s   Camera closer"))
        #expect(lines[1].hasSuffix("…") && lines[1].count < 110)
        #expect(lines[2].hasSuffix("Completed in 16 s") && lines[3].hasSuffix("Completed in 16 s"))
        #expect(ShowCommand.text(job(1, "Poster", nil), plain).contains("  Took          16 s"))
    }

    @Test("The help of a wait names the fields that its JSON really has")
    func waitHelp() throws {
        let job = JobReport(
            job: JobID(1), name: "Title", state: .finished, submittedBy: "You", addedAt: Date(),
            command: ["r"])
        let data = try JSONEncoder().encode(WaitCommand.several([job, job]))
        let fields = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any]).keys
        let help = WaitCommand.configuration.discussion
        let named = Set(help.matches(of: /"([a-z]+)"/).map { String($0.output.1) })
        #expect(named == Set(fields) && named.count == 2)
    }

    @Test("What to type next stands at the end, where nothing runs into it")
    func held() {
        var job = JobReport(
            job: JobID(15), name: "Title", state: .held, submittedBy: "You", addedAt: Date(), command: ["r"])
        job.timeLeft = TimeLeft(leastSeconds: 0.1, mostSeconds: 0.2, basedOn: .pastRender)
        #expect(
            Describe.newJob(job)
                == "It's on hold. Estimated under 1 s, based on its last render. To start it:  bullpen resume 15"
        )
    }

    @Test("A file that was saved in the minute its job was added doesn't get the same time twice")
    func savedRightAway() {
        let added = Date(timeIntervalSince1970: 1_800_000_000)
        func words(_ seconds: Double) -> String? {
            var job = JobReport(
                job: JobID(1), name: "Title", state: .finished, submittedBy: "You", addedAt: added,
                command: ["r"])
            var details = JobReport.Details()
            details.filesChanged = [.init(file: "/a.py", savedAt: added.addingTimeInterval(seconds))]
            job.details = details
            return Reading.changes(of: job, start: "It started with", now: added).first
        }
        #expect(words(5)?.hasPrefix("a.py was saved again after the job was added at ") == true)
        #expect(words(600)?.contains(", after the job was added at ") == true)
    }

    @Test("The history stands under its days, and says how to see more")
    func history() throws {
        let now = Date()
        func job(_ number: Int, _ name: String, _ daysAgo: Double) -> JobReport {
            var job = JobReport(
                job: JobID(number), name: name, state: .finished, submittedBy: "Codex", addedAt: now,
                command: ["x"])
            job.endedAt = now.addingTimeInterval(-daysAgo * 86400)
            return job
        }
        let answer = HistoryAsk.Answer(
            version: "1", jobs: [job(3, "Closing", 0), job(2, "Title", 1), job(1, "Opening", 1)], count: 8,
            submitters: ["Codex"])
        let lines = HistoryCommand.text(answer, plain, isFiltered: false, now: now).split(separator: "\n")
        #expect(lines[0] == "Today" && lines[1].contains("Closing") && lines[1].hasSuffix("Codex"))
        #expect(lines[2] == "Yesterday" && lines.count == 6 && lines[5].contains("5 older jobs"))
        let none = HistoryAsk.Answer(version: "1", jobs: [], count: 0, submitters: [])
        #expect(HistoryCommand.text(none, plain, isFiltered: true) == "No job matches.")
        #expect(HistoryCommand.text(none, plain, isFiltered: false) == "No jobs have ended yet.")
        #expect(
            HistoryCommand.text(.init(jobs: 1))
                == "1 job removed from the history. Their frames weren't deleted.")
        #expect(HistoryCommand.day("2026-02-30") == nil && HistoryCommand.day("2026-2-3") == nil)
        #expect(HistoryCommand.day("2026-02-28") != nil)
        for wrong in [
            ["--remove", "1", "--remove-before", "2026-01-01"], ["x", "--remove", "1"],
            ["--remove-before", "x"],
        ] {
            #expect(throws: (any Error).self) { try HistoryCommand.parse(wrong) }
        }
    }

    @Test("The queue, with every kind of job")
    func queue() {
        let status = StatusAsk.Answer(
            rendering: [
                job(.rendering) {
                    $0.framesDone = 96
                    $0.framesTotal = 240
                    $0.timeLeft = TimeLeft(leastSeconds: 9900, mostSeconds: 10800, basedOn: .recentFrames)
                }
            ],
            line: [
                job(.waiting) {
                    $0.framesDone = 0
                    $0.framesTotal = 1
                    $0.reason = "Runs after the current frame of Opening shot"
                    $0.timeLeft = TimeLeft(leastSeconds: 40, mostSeconds: 40, basedOn: .submitter)
                },
                job(.needsApproval) { $0.reason = "The test frames are ready" },
            ],
            ended: [
                job(.failed) { $0.reason = "Frame 4 failed on every retry" }, job(.cancelled),
                job(.finished) {
                    $0.startedAt = added
                    ($0.endedAt, $0.took) = (added.addingTimeInterval(4860), 4860)
                    $0.framesDone = 8
                    $0.framesTotal = 8
                },
            ])
        let lines = StatusCommand.text(status, plain).split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
        #expect(
            lines == [
                "Running",
                "  12   Opening shot       ████████░░░░░░░░░░░░  96 of 240    2 h 45 min to 3 h left",
                "",
                "Waiting",
                "  12   Opening shot       1 frame      Runs after the current frame of Opening shot. Estimated 40 s",
                "  12   Opening shot                    The test frames are ready",
                "",
                "Recent",
                "  12   Opening shot                    Failed. Frame 4 failed on every retry",
                "  12   Opening shot                    Cancelled",
                "  12   Opening shot       8 of 8       Completed in 1 h 21 min",
            ])
        #expect(
            StatusCommand.text(.init(rendering: [], line: [], ended: []), plain).hasPrefix("No renders yet"))
    }

    @Test(
        "A wait for a job that only starts after the script itself ends after ten seconds, and no other does")
    func circle() {
        let start = ContinuousClock.now
        /// Asks a few times, some seconds after the start. Which of them say that waiting would never end?
        func closed(own: JobID?, _ looks: [(seconds: Int, behind: [JobID]?)]) -> [Int] {
            var circle = Circle(own: own)
            return looks.compactMap { look in
                let report = job(.waiting) { $0.behind = look.behind }
                return circle.isClosed(report, now: start + .seconds(look.seconds)) ? look.seconds : nil
            }
        }
        let seven = [JobID(7)]
        #expect(closed(own: JobID(7), [(0, seven), (9, seven), (11, [JobID(3), JobID(7)])]) == [11])
        // For a moment it waits for something else, so the time starts again.
        #expect(closed(own: JobID(7), [(0, seven), (9, nil), (11, seven), (20, seven), (22, seven)]) == [22])
        #expect(closed(own: nil, [(0, seven), (60, seven)]).isEmpty, "this script isn't part of a job")
    }

    @Test("Requests say who asks for what, why, and what became of it")
    func requests() {
        let now = Date()
        var open = ChangeRequest(
            id: 3, state: .open, kind: .move, job: JobID(14), name: "Title card", placement: .first,
            ahead: JobID(12), aheadName: "Opening shot", requestedBy: "Codex",
            why: "The noon review needs this card", at: now)
        let time = Reading.day(now)
        let waiting = [
            "Waiting for approval", "  3    Start Title card first, ahead of Opening shot?",
            "       Codex, \(time)",
            "       The noon review needs this card",
        ].joined(separator: "\n")
        #expect(RequestsCommand.text(.init(open: [open], answered: []), plain) == waiting)
        func finish(_ hours: Double) -> ChangeRequest.Effect.Finish {
            .init(earliest: now, latest: now + hours * 3600)
        }
        open.effect = .init(
            pauses: JobID(12),
            changes: [
                .init(job: JobID(14), name: "Title card", finishNow: finish(30), finishThen: finish(1)),
                .init(job: JobID(12), name: "Opening shot", finishNow: nil, finishThen: finish(29)),
            ])
        #expect(
            RequestsCommand.text(.init(open: [open], answered: []), plain) == waiting
                + "\n       Opening shot would pause after its frame"
                + "\n       Title card would be done by about \(Reading.day(now + 3600)), instead of "
                + "\(Reading.day(now + 30 * 3600))"
                + "\n       Opening shot would be done by about \(Reading.day(now + 29 * 3600))")
        open.effect = nil
        (open.state, open.kind, open.why, open.answeredAt) = (.declined, .init(.pause), nil, now)
        #expect(
            RequestsCommand.text(.init(open: [], answered: [open]), plain)
                == "Answered\n  3    Declined. Pause Title card?\n       Codex, \(time)")
        #expect(
            RequestsCommand.text(.init(open: [], answered: []), plain) == "No requests.")
    }

    @Test("A new version is shown with what changed, and with how to get it on this Mac")
    func updates() {
        var report = UpdateReport(
            version: "1.0.0", isBuiltFromSource: false, looksDaily: false, lookedAt: Date())
        #expect(UpdateCommand.text(report, plain) == "Version 1.0.0 is the newest.")
        report.newest = .init(
            version: "1.1.0", changes: ["Compare two versions of a frame with a wipe"],
            page: "https://github.com/kdeggs/bullpen/releases/tag/v1.1.0")
        #expect(
            UpdateCommand.text(report, plain) == """
                Version 1.1.0 is available. You have 1.0.0.

                  Compare two versions of a frame with a wipe

                  Install it    bullpen update --install
                  Read more     https://github.com/kdeggs/bullpen/releases/tag/v1.1.0
                """)
        report.isBuiltFromSource = true
        #expect(
            UpdateCommand.text(report, plain) == """
                Version 1.1.0 is available. This copy was built from source. To update it, run this in its source folder:

                  git pull && make install
                  bullpen service install
                """)
        report.newest = nil
        #expect(UpdateCommand.text(report, plain) == "There is no newer version than 1.0.0.")
        report.problem = "GitHub can't be reached: offline"
        #expect(UpdateCommand.text(report, plain) == "GitHub can't be reached: offline.")

        func progress(_ state: UpdateReport.Progress.State, _ reason: String? = nil, _ jobs: String...)
            -> UpdateReport.Progress
        {
            .init(state, "1.1.0", from: "1.0.0", at: Date(), waitsFor: jobs, reason: reason, paused: jobs)
        }
        #expect(
            UpdateCommand.words(progress(.waiting, nil, "Opening shot to finish its frame", "Export to end"))
                == "Waiting for Opening shot to finish its frame and Export to end.")
        #expect(UpdateCommand.words(progress(.installing)) == "Installing version 1.1.0.")
        #expect(
            UpdateCommand.end(progress(.updated, nil, "Opening shot"), plain)
                == "Updated to version 1.1.0. Opening shot resumes by itself.")
        #expect(
            UpdateCommand.end(progress(.updated, nil, "One", "Two"), plain)
                == "Updated to version 1.1.0. One and Two resume by themselves.")
        #expect(
            UpdateCommand.end(progress(.undone), plain)
                == "Version 1.1.0 didn't start, so Bullpen went back to version 1.0.0 with the same queue.\n  Log           bullpen service log"
        )
        #expect(
            UpdateCommand.end(
                progress(.failed, "Apple hasn't checked the download, so nothing was installed"), plain)
                == "Version 1.1.0 wasn't installed. Apple hasn't checked the download, so nothing was installed."
        )
        #expect(
            UpdateCommand.end(progress(.calledOff), plain)
                == "The update is cancelled, and nothing was changed.")
        let asked = ChangeRequest(
            id: 4, state: .expired, kind: .update, job: .noJob, name: "Bullpen 1.1.0", version: "1.1.0",
            requestedBy: "Codex", at: Date(), answeredAt: Date())
        #expect(
            RequestsCommand.text(.init(open: [], answered: [asked]), plain).contains(
                "Closed, because that version is already installed or no longer available. Install Bullpen 1.1.0?"
            ))
    }

    @Test("Every setting stands apart from its value, however long its name is")
    func settings() {
        let long = "Keep previous versions of frames"
        let text = SettingsCommand.text(
            .init(settings: [
                .init(name: "a", title: long, value: "14d", text: "14 days"),
                .init(name: "b", title: "Retries", value: "3", text: "3"),
            ]), plain)
        #expect(text.contains("\(long)   14 days"))
        let lines = text.split(separator: "\n").map(String.init)
        #expect(lines[1].hasPrefix("Retries") && lines[1].firstIndex(of: "3") == lines[0].firstIndex(of: "1"))
    }

    @Test("Space by job, and what went to the Trash")
    func space() {
        let answer = SpaceAsk.Answer(
            jobs: [
                .init(job: JobID(12), name: "Opening shot", folder: "/x", frames: 96, bytes: 3_000_000_000),
                .init(
                    job: JobID(3), name: "Test", folder: "/x", frames: 1, bytes: 2_000_000,
                    replacedBytes: 1_000_000,
                    endedAt: added),
            ], freeBytes: 200_000_000_000, totalBytes: 900_000_000_000, framesThatFit: 6951)
        let text = SpaceCommand.text(answer, plain, now: added)
        #expect(text.contains("12   3 GB      Opening shot  96 frames, not ended yet"), "\(text)")
        #expect(text.contains("1 frame, today at") && text.contains("plus 1 MB of previous versions"))
        #expect(text.contains("about 6,900 more frames"))
        #expect(SpaceCommand.text(.init(jobs: []), plain) == "No frames yet.")
        #expect(
            TrashCommand.text(.init(frames: 3, bytes: 21_000_000, framesKept: 1), onlyReplaced: false)
                == "3 frames moved to the Trash, 21 MB.\n1 frame stayed, because the files have changed or couldn't be moved."
        )
        #expect(
            TrashCommand.text(.init(frames: 0, bytes: 0, framesKept: 0), onlyReplaced: true)
                == "There was nothing to move.")
        #expect(Reading.about(1_484_291) == "about 1,400,000" && Reading.about(99) == "about 99")
        #expect(Reading.about(0) == "about 0")
        #expect(
            Reading.energy(430.4) == "430 Wh" && Reading.energy(1240) == "1.2 kWh"
                && Reading.energy(0.2) == "1 Wh")
    }

    @Test("The question names the whole place that the owner would allow")
    func places() {
        func question(_ placement: Placement, ahead: String?) -> String {
            Reading.question(
                ChangeRequest(
                    id: 1, state: .open, kind: .move, job: JobID(14), name: "Shot", placement: placement,
                    behindName: "Title", aheadName: ahead, requestedBy: "Codex", at: Date()))
        }
        #expect(question(.first, ahead: nil) == "Start Shot first?")
        #expect(
            question(.byHand(.next), ahead: "Logo") == "Move Shot to the top of the queue, ahead of Logo?")
        #expect(
            question(.byHand(.after(JobID(2))), ahead: "Logo")
                == "Move Shot right behind Title, ahead of Logo?")
        #expect(question(.background, ahead: nil) == "Run Shot only when nothing else can?")
        #expect(question(.byHand(.hold), ahead: nil) == "Hold Shot until someone starts it?")
        #expect(question(.automatic, ahead: nil) == "Let Bullpen find the place of Shot?")
    }

    @Test("Everything a new session needs to pick up a job")
    func show() {
        let text = ShowCommand.text(
            job(.rendering) {
                $0.note = "Check frame 88"
                $0.folder = NSHomeDirectory() + "/Renders/opening"
                $0.framesDone = 96
                $0.framesTotal = 240
                $0.timeLeft = TimeLeft(leastSeconds: 9900, mostSeconds: 10800, basedOn: .recentFrames)
                var details = JobReport.Details()
                details.framesFailed = FrameSet([7])
                details.pausesFor = JobID(15)
                var scene = JobReport.Details.Scene()
                scene.program = "Blender 5.2.3"
                scene.width = 3840
                scene.height = 2160
                scene.olderFrames = try? FrameSet(parsing: "1-61")
                scene.uncheckedFiles = 1
                details.scene = scene
                details.warnings = ["The output folder is temporary, so macOS may delete the frames"]
                $0.details = details
            }, plain, now: added)
        for line in [
            "Opening shot   job 12, rendering", "  Note          Check frame 88",
            "  Command       blender -b 'opening shot.blend' -a", "  Output folder ~/Renders/opening",
            "  Frames        96 of 240 rendered, failed: 7", "  Scene         Blender 5.2.3, 3840 × 2160",
            "  Older scene   Frames 1-61 were rendered from an earlier version",
            "  Linked files  1 file couldn't be read, so changes in it go unnoticed",
            "  Time left     Estimated 2 h 45 min to 3 h, based on recent frames",
            "  Next          Pauses after this frame for job 15", "Follow the log:   bullpen log 12 --follow",
            "  Warning       The output folder is temporary, so macOS may delete the frames",
        ] { #expect(text.split(separator: "\n").contains(Substring(line)), "\(line)") }
    }

    @Test("The exit code of a wait for several jobs is the one that needs someone most")
    func severalCodes() {
        func code(_ states: JobReport.State..., next: Bool = false) -> ExitCode? {
            WaitCommand.code(for: states.map { job($0) { $0.needsAnswer = $0.state == .paused } }, next: next)
        }
        #expect(code(.finished, .finished) == .done)
        #expect(code(.finished, .cancelled) == .cancelled)
        #expect(code(.cancelled, .failed) == .failed)
        #expect(code(.failed, .needsApproval) == .needsApproval)
        #expect(code(.needsApproval, .paused) == .needsSomeone)
        #expect(code(.failed, .rendering) == nil)
        #expect(code(.rendering, .cancelled, .failed, next: true) == .cancelled)
        #expect(code(.rendering, .waiting, next: true) == nil)
    }

    @Test("With --next, every job that isn't shown is still to wait for, even if it has ended")
    func severalLeft() {
        let jobs = [(12, .finished), (13, .failed), (14, .rendering)].map { number, state in
            job(state) { $0.job = JobID(number) }
        }
        #expect(WaitCommand.several(jobs).rest == [JobID(14)])
        let next = WaitCommand.several(jobs, only: jobs[0])
        #expect(next.jobs.map(\.job) == [JobID(12)] && next.rest == [JobID(13), JobID(14)])
    }

    @Test("When the time is up, a job that needs someone counts more than the ones that go on")
    func severalTimeout() {
        #expect(WaitCommand.codeAfterTimeout(for: [job(.needsApproval), job(.rendering)]) == .needsApproval)
        #expect(WaitCommand.codeAfterTimeout(for: [job(.failed), job(.rendering)]) == .stillRunning)
    }

    @Test("A wait for several jobs says what each one is doing, and how to go on")
    func several() {
        let title = job(.finished) { ($0.job, $0.name) = (JobID(13), "Title card") }
        let opening = job(.rendering) { ($0.framesDone, $0.framesTotal) = (96, 240) }
        let late = WaitCommand.stillRunning([title, opening], after: "9m", 540, next: false, plain)
        #expect(
            late == """
                Timed out after 9 min. 1 of 2 jobs has ended or needs attention.
                Job 13.  Completed. Title card.
                Job 12 is rendering. Opening shot.
                  Progress      96 of 240 frames
                  Keep waiting  bullpen wait 13 12 --timeout 9m
                """)
        let all = [13, 12, 14].map { JobID($0) }
        #expect(
            WaitCommand.text([title], of: all, after: nil, plain)
                == "Job 13.  Completed. Title card.\nWait for the rest:  bullpen wait 12 14 --next")
    }

    @Test("The image of a job is its file, or the small copy once that isn't the same any more")
    func image() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "bullpen-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data("first".utf8).write(to: file)
        let facts = try #require(JobImage.look(at: file.path))
        // The way it arrives in a message, to the second.
        let saved = Date(timeIntervalSince1970: facts.modifiedAt.timeIntervalSince1970.rounded(.down))
        let image = JobImage(
            file: file.path, copyFile: "/copies/job-12-1.jpg", width: 1, height: 1, at: added,
            bytes: facts.bytes,
            modifiedAt: saved)
        let done = job(.finished) { $0.image = image }
        func line(_ text: String) -> Substring? {
            text.split(separator: "\n").first { $0.hasPrefix("  Image") }
        }
        let path = file.path.tilde
        #expect(line(ShowCommand.text(done, plain)) == "  Image         \(path)")
        #expect(line(WaitCommand.text(done, plain)) == "  Image         \(path)")
        #expect(line(WaitCommand.text(job(.paused) { $0.image = image }, plain)) == nil)
        let small = "Small copy: /copies/job-12-1.jpg"
        try Data("second".utf8).write(to: file)
        #expect(
            line(ShowCommand.text(done, plain)) == "  Image         \(path), replaced since then. \(small)")
        try FileManager.default.removeItem(at: file)
        #expect(line(ShowCommand.text(done, plain)) == "  Image         \(path), no longer there. \(small)")
    }

    @Test("What usually comes next is there to copy, for every state")
    func next() {
        func next(_ state: JobReport.State) -> [String] { ShowCommand.next(for: job(state)).map(\.1) }
        #expect(next(.needsApproval) == ["bullpen approve 12"])
        #expect(next(.paused).first == "bullpen resume 12")
        #expect(
            next(.failed) == ["bullpen log 12"], "a script in a terminal of its own can only be started there"
        )
        #expect(next(.finished).isEmpty)
        let inTheWay = job(.paused) {
            $0.reason = "The file exists. Or replace it:  bullpen resume 12 --replace"
        }
        #expect(
            ShowCommand.next(for: inTheWay).map(\.1) == ["bullpen log 12"], "resume alone would fail again")
        #expect(!WaitCommand.text(inTheWay, plain).contains("  Resume"))
        let cancelled = job(.cancelled) {
            ($0.reason, $0.log) = ("Use bullpen resume 12 later", "/x.log")
        }
        #expect(ShowCommand.next(for: cancelled).first?.1 == "bullpen resume 12", "somebody only wrote that")
        let tooBig = job(.waiting) { ($0.needsAnswer, $0.reason) = (true, "Can't start. Needs 9 GB") }
        #expect(Describe.end(tooBig, plain) == "Can't start. Opening shot: Needs 9 GB")
        var half = job(.needsApproval)
        var details = JobReport.Details()
        (details.testFrames, details.framesFailed) = (FrameSet([1, 5]), FrameSet([5]))
        half.details = details
        #expect(
            Describe.end(half, plain)
                == "Needs approval. The test frames of Opening shot are ready: 1. Failed: 5.")
    }

    @Test(
        "A command can be typed again as it is shown",
        arguments: [
            (["a", "-b", "c/d.blend"], "a -b c/d.blend"), (["my file", ""], "'my file' ''"),
            (["it's"], #"'it'\''s'"#),
            (["{frame:4}", "$HOME"], "{frame:4} '$HOME'"),
        ])
    func quoting(_ command: [String], _ text: String) { #expect(ShowCommand.quoted(command) == text) }

    @Test("Without color there are no codes, and with it every line ends clean")
    func colors() {
        #expect(!Banner.text(isColored: false).contains("\u{1B}"))
        for line in Banner.text(progress: 0.5, isColored: true).split(separator: "\n") {
            #expect(!line.contains("\u{1B}") || line.hasSuffix("\u{1B}[0m"))
        }
        #expect(Banner.text(isColored: false).split(separator: "\n").allSatisfy { $0.count <= Banner.width })
        #expect(Style(isColored: true).bold("a") == "\u{1B}[1ma\u{1B}[0m" && plain.bold("a") == "a")
    }

    @Test("Finish times are plain, and name the day only if it isn't today")
    func finishWords() throws {
        let noon = try #require(Calendar.current.date(bySettingHour: 12, minute: 0, second: 0, of: added))
        func finish(_ first: Double, _ last: Double) -> String? {
            Describe.finish(noon + first * 60, noon + last * 60, now: noon)
        }
        #expect(finish(60, 60) == "done around \(Reading.time(noon + 3600))")
        #expect(
            finish(60, 90) == "done between \(Reading.time(noon + 3600)) and \(Reading.time(noon + 5400))")
        #expect(finish(60, 1440)?.hasSuffix(Reading.day(noon + 86_400, now: noon)) == true)
        #expect(Describe.finish(nil, nil) == nil)

        var job = JobReport(
            job: JobID(7), name: "Later", state: .waiting, submittedBy: "Script", addedAt: added,
            command: ["a"])
        #expect(StatusCommand.row(job, plain, now: noon).hasSuffix("Waiting. Time unknown"))
        // A name of a file or of a job keeps its spelling.
        job.reason = "shot.blend can't be read"
        #expect(StatusCommand.row(job, plain, now: noon).contains("shot.blend can't be read"))
        job.timeLeft = TimeLeft(leastSeconds: 60, mostSeconds: 60, basedOn: .submitter)
        var status = StatusAsk.Answer(rendering: [], line: [job, job], ended: [])
        status.finish = StatusAsk.Answer.Finish(earliest: noon + 3600, latest: noon + 3600, unknownJobs: 1)
        #expect(
            StatusCommand.text(status, plain, now: noon).hasSuffix(
                "Partial estimate\n  Around \(Reading.time(noon + 3600)). 1 job has no estimated finish time"
            ))
        status.finish = .init(earliest: noon + 3600, latest: noon + 5400, unknownJobs: 0)
        #expect(StatusCommand.text(status, plain, now: noon).contains("Estimated finish\n  Between "))
        status.finish = .init(earliest: nil, latest: nil, unknownJobs: 2)
        #expect(
            StatusCommand.text(status, plain, now: noon).hasSuffix(
                "No estimate for the queue\n  2 jobs have no estimated finish time"))
    }

    @Test("After uninstalling, it says what is left and where")
    func uninstalled() {
        let home = BullpenHome(environment: ["BULLPEN_HOME": "/tmp/none"])
        var report = RemovalReport()
        #expect(
            UninstallCommand.words(for: report, home: home)
                == ["Bullpen is uninstalled. Your rendered frames weren't touched."])
        report.foldersWithFrames = (1...12).map { "/shots/\($0)" }
        report.scripts = [
            .init(job: JobID(3), name: "export.sh", isRunning: true),
            .init(job: JobID(4), name: "waiting.sh", isRunning: false),
        ]
        report.hasOtherFiles = true
        let words = UninstallCommand.words(for: report, home: home).joined(separator: "\n")
        for part in ["export.sh", "/shots/12", "still in:\n  /tmp/none"] {
            #expect(words.contains(part), "\(part)")
        }
        #expect(!words.contains("waiting.sh"))
    }

    @Test("Another Bullpen that uses the same programs is found")
    func sharedPrograms() {
        let programs = Set([InstalledPrograms(service: "/opt/libexec/bullpen/bullpend")!])
        let elsewhere = (home: "/tmp/one", program: "/other/libexec/bullpen/bullpend")
        let same = (home: "/tmp/two", program: "/opt/libexec/bullpen/bullpend")
        #expect(
            UninstallCommand.other(
                [elsewhere, (home: "/tmp/dev", program: "/src/bullpend")], using: programs) == nil)
        #expect(UninstallCommand.other([elsewhere, same], using: programs)?.home == "/tmp/two")
        // A copy that was downloaded has them in the app.
        let inApp = "/Applications/Bullpen.app/Contents/Helpers/bullpend"
        let releases = Set([inApp].compactMap(InstalledRelease.init))
        #expect(
            UninstallCommand.other([(home: "/tmp/three", program: inApp)], using: [], releases)?.home
                == "/tmp/three")
    }

    @Test("A question to a service that hangs has an end")
    func timeLimit() async {
        #expect(await Room.within(.seconds(60)) { 5 } == 5)
        #expect(
            await Room.within(.milliseconds(10)) { try await Task.sleep(for: .seconds(60)) }
                == nil)
    }

    @Test("Why the service can't be reached, and what to change")
    func unreachable() {
        let home = BullpenHome(environment: ["BULLPEN_HOME": "/tmp/none"])
        func explain(_ why: Client.Unreachable, _ environment: [String: String] = [:]) -> String {
            Service.explain(why, home: home, environment: environment)
        }
        #expect(explain(.notRunning).hasSuffix("bullpen service install"))
        let claude = explain(.notAllowed, ["CLAUDECODE": "1"])
        #expect(
            claude.contains("sandbox.network.allowUnixSockets") && claude.contains("/tmp/none/bullpend.sock"))
        #expect(explain(.notAllowed, ["CODEX_SANDBOX": "seatbelt"]).contains("outside the sandbox"))
    }
}

@Suite("Help texts")
struct HelpTests {
    @Test("Each place in the queue has a line of its own in the help, and none is longer than the window")
    func places() {
        let lines = PriorityCommand.helpMessage(columns: 80).split(separator: "\n")
        for place in ["first", "next", "after:12", "background", "hold", "automatic"] {
            #expect(lines.count { $0.hasPrefix(place + "  ") } == 1, "\(place)")
        }
        #expect(lines.allSatisfy { $0.count <= 80 || $0.hasPrefix("USAGE") })
    }
}

@Suite("Uninstalling while the app is open")
struct QuittingTests {
    @Test("Waits for an app that is slow to quit, says so once, and gives up in the end")
    func slowApp() async throws {
        var (looks, said) = (0, 0)
        let hasQuit = try await UninstallCommand.waitForQuit(
            .seconds(30), wondering: .milliseconds(150),
            until: {
                looks += 1
                return looks > 5
            }, saying: { said += 1 })
        #expect(hasQuit && said == 1)
        #expect(try await UninstallCommand.waitForQuit(until: { true }, saying: { said += 1 }) && said == 1)
        let stays = try await UninstallCommand.waitForQuit(
            .milliseconds(300), wondering: .zero, until: { false }, saying: { said += 1 })
        #expect(!stays && said == 2)
    }
}

@Suite("Who runs the command")
struct CallerTests {
    private func sender(_ environment: [String: String], as name: String? = nil, isTerminal: Bool = false)
        -> Sender
    {
        Caller.sender(as: name, environment: environment, folder: "/tmp/somewhere", isTerminal: isTerminal)
    }

    @Test("Agents are recognized, also in a terminal window, and nobody else counts as a person by accident")
    func who() {
        let claude = sender(["CLAUDECODE": "1", "CLAUDE_CODE_SESSION_ID": "s"], isTerminal: true)
        #expect(claude == Sender(name: "Claude Code", project: "/tmp/somewhere", session: "s"))
        #expect(sender(["CODEX_THREAD_ID": "t"]).name == "Codex")
        #expect(sender([:], isTerminal: true).isPerson == true)
        #expect(sender([:]) == Sender(name: "Script", project: "/tmp/somewhere"))
        #expect(sender([:], as: "Other agent", isTerminal: true).isPerson == nil)
        #expect(sender(["BULLPEN_AS": "Other agent"]).name == "Other agent")
    }

    @Test("If one agent started another, the nearer one is the sender")
    func agentInsideAgent() {
        let both = ["CLAUDECODE": "1", "CLAUDE_CODE_SESSION_ID": "s", "CODEX_THREAD_ID": "t"]
        #expect(Caller.agent(in: both, startedBy: { "Codex" })! == ("Codex", "t"))
        #expect(Caller.agent(in: both, startedBy: { "Claude Code" })! == ("Claude Code", "s"))
        // The sandbox of Codex hides the programs above it.
        #expect(Caller.agent(in: both, startedBy: { nil })! == ("Codex", "t"))

        func name(_ executable: String?, _ arguments: [String] = []) -> String? {
            Caller.agent(
                running: RunningProcess(
                    identity: ProcessIdentity(pid: 2, startedAt: 0), parent: 1, group: 2,
                    executable: executable, arguments: arguments))
        }
        #expect(name("/opt/bin/codex") == "Codex")
        #expect(name("/opt/claude/versions/2.1.0") == "Claude Code")
        #expect(name("/opt/bin/node", ["node", "/opt/bin/claude"]) == "Claude Code")
        #expect(name("claude") == "Claude Code" && name("2.1.0") == "Claude Code")
        #expect(name("/opt/bin/codex-aarch64-apple-darwin") == "Codex" && name("codex-aarch64-ap") == "Codex")
        #expect(name("/bin/zsh", ["zsh", "-c", "codex"]) == nil)
        #expect(name(nil) == nil)
    }

    @Test("Plug-ins are listed with what they render, and a new version names the one before")
    func plugins() {
        let style = Style(isColored: false)
        let one = PluginReport(name: "Sample", version: "1.0", programs: ["a", "b"], gpu: true, folder: "/p")
        var two = one
        two.version = "2.0"
        #expect(PluginsCommand.text([], style).hasPrefix("No plug-ins yet."))
        #expect(PluginsCommand.text([one], style) == "Sample 1.0\n  It renders a and b frame by frame")
        #expect(
            PluginsCommand.added(one, replaced: nil, style)
                == "Added Sample 1.0. It renders a and b frame by frame.")
        #expect(PluginsCommand.added(two, replaced: one, style).hasPrefix("Sample 2.0 has replaced 1.0."))
    }

    @Test("Every folder of a repository is the same project")
    func project() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "bullpen-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let inside = root.appending(path: "shots/one")
        try FileManager.default.createDirectory(at: inside, withIntermediateDirectories: true)
        #expect(Caller.project(of: inside.path) == inside.path)
        try FileManager.default.createDirectory(
            at: root.appending(path: ".git"), withIntermediateDirectories: true)
        #expect(Caller.project(of: inside.path) == root.path)
    }
}

@Suite("Adding a job")
struct NewJobTests {
    private func ask(_ arguments: String...) throws -> AddAsk {
        try NewJob.parse(arguments).ask(
            preset: nil, environment: ["PATH": "/bin", "SCENE": "night", "TOKEN": "secret"],
            directory: "/work")
    }

    @Test("Options and the command stay apart, and only what was named is passed on")
    func options() throws {
        let ask = try ask(
            "--to", "frames/../out", "--frames", "1-10", "--estimate", "1m30s", "--memory", "18GB", "--after",
            "3",
            "--priority", "after:4", "--env", "SCENE", "--no-pauses", "--", "renderer", "--name", "x", "-a")
        #expect(ask.command == ["renderer", "--name", "x", "-a"] && ask.name == nil)
        #expect(ask.folder == "/work/out" && ask.directory == "/work")
        #expect(ask.expectedSeconds == 90 && ask.memoryBytes == 18 << 30 && ask.waitsFor == [JobID(3)])
        #expect(ask.placement == .byHand(.after(JobID(4))) && ask.allowPauses == false)
        #expect(ask.environment == ["PATH": "/bin", "SCENE": "night"])
        #expect(ask.frameCommand == nil && ask.workload == nil && ask.replaces == nil)
    }

    @Test("Blender is found in Applications, unless the PATH has one or the command names another program")
    func blender() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "bullpen-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        func make(_ path: String) throws {
            let file = folder.appending(path: path)
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            #expect(
                FileManager.default.createFile(
                    atPath: file.path, contents: Data(), attributes: [.posixPermissions: 0o755]))
        }
        let (apps, bin) = (folder.appending(path: "Applications").path, folder.appending(path: "bin").path)
        #expect(
            CommandLineText.found(["blender", "-a"], path: bin, applications: [apps]) == ["blender", "-a"])
        try make("Applications/Blender.app/Contents/MacOS/Blender")
        let app = apps + "/Blender.app/Contents/MacOS/Blender"
        #expect(CommandLineText.found(["blender", "-a"], path: bin, applications: [apps]) == [app, "-a"])
        #expect(CommandLineText.found(["ffmpeg"], path: bin, applications: [apps]) == ["ffmpeg"])
        try make("bin/blender")
        #expect(
            CommandLineText.found(["blender", "-a"], path: "/x:" + bin, applications: [apps]) == [
                "blender", "-a",
            ])
    }

    @Test("A command with a place for the frame runs once for each frame")
    func frameCommand() throws {
        let ask = try ask("--frames", "1", "--", "r", "{frame:4}", "{into}")
        #expect(ask.frameCommand == ["r", "{frame:4}", "{into}"])
    }

    @Test(
        "Mistakes are named",
        arguments: [
            ["blender", "-a"], [], ["--cpu", "--gpu", "--", "a"], ["--frames", "x", "--", "a"],
            ["--estimate", "soon", "--", "a"],
            ["--memory", "lots", "--", "a"], ["--priority", "now", "--", "a"], ["--env", "NOPE", "--", "a"],
        ])
    func mistakes(_ arguments: [String]) {
        #expect(throws: (any Error).self) {
            try NewJob.parse(arguments).ask(preset: nil, environment: [:], directory: "/")
        }
    }
}

@Suite("Watching a folder")
struct WatchTests {
    private func file(_ frame: Int, _ seconds: Double) -> WatchReport.File {
        .init(name: "\(frame).png", frame: frame, saved: Date(timeIntervalSince1970: seconds), state: "")
    }

    @Test("Progress, pace and time left come from when files were saved")
    func report() throws {
        // Frame 3 has two files, and there was a long break before frame 6.
        let files = [
            file(1, 0), file(2, 60), file(3, 115), file(3, 120), file(4, 180), file(5, 240), file(6, 9000),
        ]
        let report = WatchReport(files, wanted: try FrameSet(parsing: "1-10"))
        #expect(
            report.framesDone == 6 && report.framesTotal == 10 && report.missing == FrameSet([7, 8, 9, 10]))
        #expect(report.secondsPerFrame == 60)
        let left = try #require(report.timeLeft)
        #expect(left.basedOn == .recentFrames, "and the break isn't part of it")
        #expect(180..<240 ~= left.leastSeconds && 240..<320 ~= left.mostSeconds, "\(left)")
        #expect(report.newest == .init(frame: 6, saved: Date(timeIntervalSince1970: 9000)))
        let little = WatchReport([file(1, 0), file(2, 60)], wanted: nil)
        #expect(little.secondsPerFrame == nil && little.timeLeft == nil && little.framesTotal == nil)
    }

    @Test("A file that isn't whole doesn't count, until it is saved again")
    func damaged() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "bullpen-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let pixel = Data(
            base64Encoded:
                "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAAAAAA6fptVAAAACklEQVR4nGNoAAAAggCBd81ytgAAAABJRU5ErkJggg=="
        )!
        try pixel.write(to: folder.appending(path: "1.png"))
        try pixel.dropLast(9).write(to: folder.appending(path: "2.png"))
        var checks = WatchCommand.Checks(
            of: folder.path, memory: WholeFiles(file: folder.appending(path: "none/whole")))
        var files = try #require(WatchCommand.files(in: folder.path))
        #expect(checks.takeOut(&files) == FrameSet([2]))
        #expect(files.map(\.frame) == [1])
        try pixel.write(to: folder.appending(path: "2.png"))
        files = try #require(WatchCommand.files(in: folder.path))
        #expect(checks.takeOut(&files) == nil && files.count == 2)
    }

    @Test("Only finished images with a number count")
    func files() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "bullpen-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for name in ["shot_0007.png", "0008.EXR", "notes.txt", "logo.png", ".0009.png", "take2_0010.jpeg"] {
            try Data("x".utf8).write(to: folder.appending(path: name))
        }
        try Data().write(to: folder.appending(path: "0011.png"))
        #expect(WatchCommand.files(in: folder.path)?.map(\.frame).sorted() == [7, 8, 10])
        #expect(WatchCommand.files(in: "/no/such/folder") == nil)
    }
}

@Suite("Reading frames only once", .serialized)
final class WholeFilesTests {
    private let root = FileManager.default.temporaryDirectory.appending(path: "bullpen-\(UUID().uuidString)")
    private var shots: URL { root.appending(path: "shots") }
    private var memory: WholeFiles { WholeFiles(file: root.appending(path: "home/whole-files.json")) }
    private var damaged: Set<String> = []

    init() throws {
        for name in ["shots", "home"] {
            try FileManager.default.createDirectory(
                at: root.appending(path: name), withIntermediateDirectories: true)
        }
    }
    deinit { try? FileManager.default.removeItem(at: root) }

    private func save(_ name: String, _ text: String = "frame") throws {
        try Data(text.utf8).write(to: shots.appending(path: name))
    }

    /// Which files one call of `bullpen watch --once` reads.
    private func look(
        since start: Date? = nil, now: Date = Date(), memory: WholeFiles? = nil
    ) throws -> [String] {
        var read: [String] = []
        var checks = WatchCommand.Checks(of: shots.path, memory: memory ?? self.memory) { [damaged] in
            read.append($0.lastPathComponent)
            return !damaged.contains($0.lastPathComponent)
        }
        var files = try #require(WatchCommand.files(in: shots.path))
        _ = checks.takeOut(&files, since: start, now: now)
        return read.sorted()
    }

    @Test("A frame that hasn't changed is read by the first call only, whatever that call was asked for")
    func once() throws {
        try save("1.png")
        try save("2.png")
        #expect(try look() == ["1.png", "2.png"])
        #expect(try look().isEmpty)
        #expect(try look(since: .distantFuture).isEmpty && look().isEmpty)
        try save("3.png")
        #expect(try look() == ["3.png"])
        try FileManager.default.removeItem(at: shots.appending(path: "3.png"))
        #expect(try look().isEmpty)
        #expect(memory.folders()[shots.path]?.files.count == 2, "what is gone is forgotten")
    }

    @Test("A call that left old frames out doesn't make others read them again")
    func severalCalls() throws {
        try save("1.png")
        var later = WatchCommand.Checks(of: shots.path, memory: memory) { _ in true }
        #expect(try look() == ["1.png"])
        try save("2.png")
        var files = try #require(WatchCommand.files(in: shots.path))
        let second = try #require(files.first { $0.name == "2.png" }).saved
        _ = later.takeOut(&files, since: second)
        #expect(files.map(\.name) == ["2.png"])
        #expect(try look().isEmpty)
    }

    @Test("What another way of checking has found isn't trusted")
    func otherCheck() throws {
        try save("1.png")
        #expect(try look() == ["1.png"])
        let text = try String(contentsOf: memory.file, encoding: .utf8)
        let other = text.replacing("\"check\":\(WholeFiles.check)", with: "\"check\":\(WholeFiles.check + 1)")
        #expect(other != text)
        try Data(other.utf8).write(to: memory.file)
        #expect(try look() == ["1.png"])
    }

    @Test("A damaged frame is read by every call until it is whole")
    func damagedFrames() throws {
        try save("1.png")
        try save("2.png")
        damaged = ["2.png"]
        #expect(try look() == ["1.png", "2.png"])
        #expect(try look() == ["2.png"])
        damaged = []
        #expect(try look() == ["2.png"])
        #expect(try look().isEmpty)
    }

    @Test("Another size, time or inode makes it another file")
    func changes() throws {
        let path = shots.appending(path: "1.png").path
        func setTime(_ nanoseconds: Int) {
            let time = timespec(tv_sec: 1_800_000_000, tv_nsec: nanoseconds)
            #expect(utimensat(AT_FDCWD, path, [time, time], 0) == 0)
        }
        try save("1.png")
        setTime(1)
        #expect(try look() == ["1.png"])
        setTime(2)
        #expect(try look() == ["1.png"], "a nanosecond later")
        let longer = try FileHandle(forWritingTo: shots.appending(path: "1.png"))
        try longer.seekToEnd()
        try longer.write(contentsOf: Data("s".utf8))
        try longer.close()
        setTime(2)
        #expect(try look() == ["1.png"], "one byte longer")
        try FileManager.default.copyItem(atPath: path, toPath: path + ".new")
        #expect(rename(path + ".new", path) == 0)
        setTime(2)
        #expect(try look() == ["1.png"], "another file with the same size and time")
        #expect(try look().isEmpty)
    }

    @Test("Without a place to remember them, frames are read each time, and no folder is made")
    func noMemory() throws {
        try save("1.png")
        let nowhere = WholeFiles(file: root.appending(path: "none/whole-files.json"))
        #expect(try look(memory: nowhere) == ["1.png"] && look(memory: nowhere) == ["1.png"])
        #expect(!FileManager.default.fileExists(atPath: root.appending(path: "none").path))
        try Data("{".utf8).write(to: memory.file)
        #expect(try look() == ["1.png"], "a file that can't be understood is replaced")
        #expect(try look().isEmpty)
    }

    @Test("A call that is ended early keeps most of what it has read")
    func endedEarly() throws {
        for frame in 1...60 { try save("\(frame).png") }
        var most = 0
        var checks = WatchCommand.Checks(of: shots.path, memory: memory) { [memory, shots] _ in
            most = max(most, memory.folders()[shots.path]?.files.count ?? 0)
            return true
        }
        var files = try #require(WatchCommand.files(in: shots.path))
        _ = checks.takeOut(&files)
        #expect(most == 50)
    }

    @Test("Folders that nobody watches are dropped after 30 days, and the oldest when there are too many")
    func growth() throws {
        let day: Double = 24 * 3600
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        try save("1.png")
        _ = try look(now: start)
        #expect(try look(now: start + 20 * day).isEmpty)
        memory.keep(["1.png": ""], of: "/other", with: ["1.png"], now: start + 40 * day)
        #expect(Set(memory.folders().keys) == [shots.path, "/other"], "it was watched in between")
        memory.keep(["1.png": ""], of: "/other", with: ["1.png"], now: start + 51 * day)
        #expect(Set(memory.folders().keys) == ["/other"])

        let many = Dictionary(uniqueKeysWithValues: (1..<WholeFiles.most).map { ("\($0).png", "") })
        memory.keep(many, of: "/long", with: Set(many.keys), now: start + 52 * day)
        #expect(memory.folders().count == 2)
        memory.keep(["1.png": "", "2.png": ""], of: "/new", with: ["1.png", "2.png"], now: start + 53 * day)
        let folders = memory.folders()
        #expect(folders["/new"]?.files.count == 2 && folders["/other"] == nil)
        #expect(folders.values.map(\.files.count).reduce(0, +) == WholeFiles.most)
    }

    @Test("Calls at the same time leave a file that can be read")
    func together() {
        DispatchQueue.concurrentPerform(iterations: 40) { [memory] index in
            memory.keep(["1.png": "\(index)"], of: "/shot\(index)", with: ["1.png"], now: Date())
            #expect(!memory.folders().isEmpty)
        }
    }
}

@Suite("When the service doesn't answer")
struct PatienceTests {
    @Test("A script that may stand still waits for an installed service, however long that takes")
    func patience() {
        let standing = Patience(isEndless: true)
        #expect(standing.most(isInstalled: true, wasThere: true) == .max)
        #expect(standing.most(isInstalled: false, wasThere: true) == 60)
        #expect(Patience().most(isInstalled: true, wasThere: true) == 60)
        #expect(Patience(least: 10).most(isInstalled: false, wasThere: false) == 10)
        #expect(Patience(limit: 2).most(isInstalled: true, wasThere: true) == 2)
    }
}
