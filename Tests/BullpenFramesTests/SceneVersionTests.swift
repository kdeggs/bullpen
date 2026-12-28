import Foundation
import Testing

@testable import BullpenFrames

@Suite("Scene versions")
struct SceneVersionTests {
    let folder: TestFolder

    init() throws { folder = try TestFolder() }

    private func write(_ text: String, _ path: String, age: TimeInterval = 0) throws -> URL {
        let url = try folder.write(Data(text.utf8), path)
        if age > 0 {
            try FileManager.default.setAttributes(
                [.modificationDate: Date(timeIntervalSinceNow: -age)], ofItemAtPath: url.path)
        }
        return url
    }

    @Test("A change in the scene or in a linked file gives another version, and undoing it gives the old one")
    func changes() throws {
        let scene = try write("scene", "a/scene.blend")
        let texture = try write("wood", "a/textures/wood.png")
        let first = SceneVersion.of(files: [scene, texture])
        #expect(SceneVersion.of(files: [scene, texture, scene]) == first)

        _ = try write("oak!", "a/textures/wood.png")
        let second = SceneVersion.of(files: [scene, texture], reusing: first)
        #expect(second.id != first.id)

        _ = try write("wood", "a/textures/wood.png")
        #expect(SceneVersion.of(files: [scene, texture], reusing: second).id == first.id)
    }

    @Test("Linked files that trade places count as a change, their order in the list doesn't")
    func places() throws {
        let scene = try write("scene", "scene.blend")
        let one = try write("1", "one.png")
        let two = try write("2", "two.png")
        let first = SceneVersion.of(files: [scene, one, two])
        #expect(SceneVersion.of(files: [scene, two, one]).id == first.id)
        _ = try write("2", "one.png")
        _ = try write("1", "two.png")
        #expect(SceneVersion.of(files: [scene, one, two]).id != first.id)
    }

    @Test("Moving the whole project keeps the version")
    func movedProject() throws {
        let versions = try ["here", "over/there"].map { base in
            SceneVersion.of(files: [
                try write("scene", "\(base)/scene.blend"), try write("1", "\(base)/maps/one.png"),
            ])
        }
        #expect(versions[0].id == versions[1].id)
    }

    @Test("Files that can't be read are named, with the reason")
    func unreadable() throws {
        let scene = try write("scene", "scene.blend")
        let locked = try write("x", "locked.png")
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: locked.path)
        let missing = folder.url.appending(path: "missing.png")
        let version = SceneVersion.of(files: [scene, locked, missing, folder.url])
        #expect(version.files.map(\.path) == [scene.path])
        #expect(
            version.unreadable == [
                .init(path: locked.path, reason: "Bullpen doesn't have permission"),
                .init(path: missing.path, reason: "it is missing"),
                .init(path: folder.url.plainPath, reason: "it isn't a file"),
            ])
        #expect(version.id != SceneVersion.of(files: [scene]).id)
    }

    @Test("An unchanged file isn't read again, and a file touched moments ago is")
    func shortcut() throws {
        let scene = try write("scene", "scene.blend", age: 100)
        var known = SceneVersion.of(files: [scene])
        // The change that set the date is recent, so nothing can be reused yet.
        #expect(!known.files[0].isSettled)
        known.files[0].digest = "from before"
        #expect(SceneVersion.of(files: [scene], reusing: known).files[0].digest != "from before")
        known.files[0].isSettled = true
        #expect(SceneVersion.of(files: [scene], reusing: known).files[0].digest == "from before")

        // Same size and date, but another file.
        _ = try write("sc3ne", "scene.blend", age: 100)
        #expect(SceneVersion.of(files: [scene], reusing: known).files[0].digest != "from before")
    }

    @Test("A version can be stored and compared later")
    func stored() throws {
        let version = SceneVersion.of(files: [try write("scene", "scene.blend")])
        let stored = try JSONDecoder().decode(SceneVersion.self, from: JSONEncoder().encode(version))
        #expect(stored == version)
        // As printed by `shasum -a 256`.
        #expect(version.files[0].digest == "4f48f7207cebf92638debb5694e4a8677350cf88a9e98e73c6c466b6b1d43890")
    }
}
