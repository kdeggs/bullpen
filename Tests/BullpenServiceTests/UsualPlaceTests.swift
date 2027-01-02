import BullpenCore
import BullpenProtocol
import Foundation
import Testing

@testable import BullpenService

@Suite("Where frames go")
struct UsualPlaceTests {
    @Test("The folder is named after the job, with the day or the next version if the owner wants that")
    func names() {
        var settings = Settings()
        #expect(settings.home(project: "/shots") == nil)
        settings.place = .project
        #expect(settings.home(project: "/shots") == "/shots/Renders")
        settings.place = .folder("/Volumes/Renders")
        #expect(settings.home(project: "/shots") == "/Volumes/Renders")
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        func folder(_ name: String, _ taken: Set<String> = []) -> String {
            settings.folder(
                for: name, in: "/r", taken: taken, now: Date(timeIntervalSince1970: 1_800_000_000), calendar)
        }
        #expect(folder("opening") == "/r/opening")
        #expect(
            folder("../up: \n") == "/r/-up- -" && folder(" ") == "/r/render" && folder("..") == "/r/render")
        settings.folderName = .date
        #expect(folder("opening") == "/r/opening_2027-01-15")
        settings.folderName = .version
        #expect(folder("opening") == "/r/opening_v001")
        #expect(
            folder("opening", ["opening_v001", "Opening_v012", "opening_vfx", "other_v040"])
                == "/r/opening_v013")
        for (home, other) in [
            ("/Shots/Renders", "/shots/renders/a_v001"), ("/tmp/r/", "/private/tmp/r/a_v001"),
        ] {
            let place = UsualPlace(settings: settings, home: home, name: "a", found: [])
            let request = JobRecord.Request(
                name: "a", command: ["x"], directory: "/", environment: [:], sender: Sender(name: "You"),
                folder: other, workload: .gpu, waitsFor: [], allowPauses: true)
            let job = JobRecord(
                id: JobID(1), request: request, state: .waiting, placement: .automatic, placedAt: Date(),
                addedAt: Date(), isApproved: false)
            #expect(place.folder(beside: [job], now: Date()).hasSuffix("/a_v002"), "\(home)")
        }
        #expect(folder("opening", ["opening_v002", "opening_v\(Int.max)"]) == "/r/opening_v003")
    }

    @Test(
        "Only a number of up to five digits is a version, and a new folder is never one that is there",
        arguments: [
            (["opening_v20300115"], "opening_v001"),
            (["opening_v300115", "opening_v002"], "opening_v003"),
            (["opening_v00012"], "opening_v013"),
            (["opening_v-5", "opening_v+7"], "opening_v001"),
            (["opening_v99998"], "opening_v99999"),
            (["opening_v99999", "Opening_V100000", "opening_v100001"], "opening_v100002"),
        ] as [(Set<String>, String)])
    func versions(taken: Set<String>, next: String) {
        var settings = Settings()
        settings.folderName = .version
        #expect(settings.folder(for: "opening", in: "/r", taken: taken, now: Date()) == "/r/\(next)")
    }

    @Test(
        "The version is no part of the name that the next one gets",
        arguments: [
            ("tests_v007", "tests"), ("Tests_V12", "Tests"), ("a_v1_v002", "a_v1"), ("frames", "frames"),
            ("shot_v20300115", "shot_v20300115"), ("shot_v300115", "shot_v300115"), ("shot_vfx", "shot_vfx"),
            ("shot_v", "shot_v"), ("_v007", "_v007"),
        ])
    func base(folder: String, name: String) {
        #expect(FolderVersion.base(of: folder) == name)
    }
}
