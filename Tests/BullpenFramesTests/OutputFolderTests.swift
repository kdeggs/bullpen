import Foundation
import Testing

@testable import BullpenFrames

@Suite("Output folders")
struct OutputFolderTests {
    let folder: TestFolder

    init() throws { folder = try TestFolder() }

    private func check(
        _ path: String, needing bytes: Int64? = nil, on volume: OutputFolder.Volume? = nil,
        home: String = "home",
        volumes: String = "volumes"
    ) throws(FolderProblem) -> OutputFolder {
        try OutputFolder.check(
            folder.url.appending(path: path), needing: bytes, on: volume,
            home: folder.url.appending(path: home),
            volumes: folder.url.appending(path: volumes))
    }

    private func makeFolder(_ path: String) throws {
        try FileManager.default.createDirectory(
            at: folder.url.appending(path: path), withIntermediateDirectories: true)
    }

    @Test("A folder is checked by writing to it, and nothing stays behind")
    func existing() throws {
        try makeFolder("frames")
        let result = try check("frames")
        #expect(result.exists)
        #expect(result.freeBytes > 0)
        #expect(result.hasRoom == nil)
        #expect(!result.volume.id.isEmpty && !result.volume.isNetwork)
        #expect(try FileManager.default.subpathsOfDirectory(atPath: folder.url.path) == ["frames"])
    }

    @Test("A folder that can be created counts, and isn't created yet")
    func creatable() throws {
        let result = try check("a/b/c")
        #expect(!result.exists)
        #expect(result.url.path == folder.url.appending(path: "a/b/c").path)
        #expect(try FileManager.default.subpathsOfDirectory(atPath: folder.url.path).isEmpty)
    }

    @Test("Free space is compared with what the job needs")
    func space() throws {
        #expect(try check("", needing: 1).hasRoom == true)
        #expect(try check("", needing: .max).hasRoom == false)
    }

    @Test("A folder without permission and a file are refused")
    func refused() throws {
        try makeFolder("locked")
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o500], ofItemAtPath: folder.url.appending(path: "locked").path)
        #expect(throws: FolderProblem(folder: "locked", kind: .noPermission)) { try check("locked") }
        #expect(throws: FolderProblem(folder: "new", kind: .noPermission)) { try check("locked/new") }
        try folder.write(Data("x".utf8), "file")
        #expect(throws: FolderProblem(folder: "file", kind: .notAFolder)) { try check("file") }
        #expect(throws: FolderProblem.self) { try check("file/below") }
    }

    @Test("A missing drive is noticed, even if a folder with its name is left on the startup disk")
    func missingDrive() throws {
        try makeFolder("volumes/Leftover/frames")
        let missing = FolderProblem(folder: "frames", kind: .driveMissing("Gone"))
        #expect(throws: missing) { try check("volumes/Gone/frames") }
        let leftover = FolderProblem(folder: "frames", kind: .driveMissing("Leftover"))
        #expect(throws: leftover) { try check("volumes/Leftover/frames") }
        #expect(!FileManager.default.fileExists(atPath: folder.url.appending(path: "volumes/Gone").path))
        // The startup disk appears among the drives as a link.
        try FileManager.default.createSymbolicLink(
            at: folder.url.appending(path: "volumes/Startup"), withDestinationURL: folder.url)
        #expect(try check("volumes/Startup").exists)
    }

    @Test("Another drive in the same place is noticed")
    func otherDrive() throws {
        var volume = try check("").volume
        #expect(try check("", on: volume).volume == volume)
        volume.id = "another"
        volume.name = "Scratch"
        #expect(throws: FolderProblem.self) { try check("", on: volume) }
        #expect(
            FolderProblem(folder: "frames", kind: .otherDrive(expected: "Scratch")).description
                == "frames is on another drive than before. Connect Scratch")
    }

    @Test("Temporary folders are pointed out, also through a link")
    func temporary() throws {
        #expect(try check("").isTemporary)
        #expect(try OutputFolder.check(URL(filePath: "/tmp")).isTemporary)
    }

    @Test("Folders that sync to the cloud are pointed out, without the name of the account")
    func cloud() throws {
        try makeFolder("home/Library/Mobile Documents/com~apple~CloudDocs/frames")
        try makeFolder("home/Library/CloudStorage/Service-name@example.com/frames")
        try makeFolder("home/frames")
        #expect(
            try check("home/Library/Mobile Documents/com~apple~CloudDocs/frames").syncedBy == "iCloud Drive")
        #expect(try check("home/Library/CloudStorage/Service-name@example.com/frames").syncedBy == "Service")
        #expect(try check("home/frames").syncedBy == nil)
        try FileManager.default.createSymbolicLink(
            at: folder.url.appending(path: "link"),
            withDestinationURL: folder.url.appending(
                path: "home/Library/CloudStorage/Service-name@example.com"))
        #expect(try check("link/new").syncedBy == "Service")
    }
}
