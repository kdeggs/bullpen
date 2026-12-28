import Foundation

/// A render that Bullpen didn't start. Bullpen makes room for it and leaves it alone.
public struct OutsideRender: Hashable, Sendable {
    public var identity: ProcessIdentity
    /// The program, such as "Blender".
    public var name: String
    /// The name of the scene, script or video it works on, if the arguments say.
    public var file: String?
    public var isGPUJob: Bool
    /// Nil when the scene or script decides where files go.
    public var outputFolder: String?

    public init(
        identity: ProcessIdentity, name: String, file: String? = nil, isGPUJob: Bool,
        outputFolder: String? = nil
    ) {
        self.identity = identity
        self.name = name
        self.file = file
        self.isGPUJob = isGPUJob
        self.outputFolder = outputFolder
    }
}

/// Finds renders by how their programs were started.
///
/// Found:
/// - Blender in the background with `-a`, `-f` or a Python script. What a script does can't be seen, so every script
///   counts as a render. It counts as a GPU job unless `--cycles-device CPU` is given, because a scene set to the CPU
///   looks the same from outside.
/// - ffmpeg encoding video into a file. Video encoders have their own part of the chip, so it is a GPU job only if it
///   is measured to be one.
/// - Any other command-line program in `heavyOnGPU`.
///
/// Not found:
/// - Renders and exports inside an app with a window, including Blender's.
/// - ffmpeg copying video without encoding it, reading for another program, recording a screen or camera, or streaming.
/// - Renderers that use only the CPU, other than the two above.
/// - Programs of other users.
public enum OutsideRenders {
    /// - Parameters:
    ///   - ours: programs Bullpen started. They, their groups and everything they started are left out.
    ///   - heavyOnGPU: processes that have kept the GPU busy for a while, from `GPUUse.heavy`.
    public static func find(
        in table: ProcessTable, ours: [Int32], heavyOnGPU: Set<Int32> = []
    ) -> [OutsideRender] {
        let own = Set(ours.flatMap { table.members(of: $0) }.map(\.pid))
        return table.processes.compactMap { process in
            guard !own.contains(process.pid) else { return nil }
            let isHeavy = heavyOnGPU.contains(process.pid)
            return blender(process, isHeavy: isHeavy) ?? ffmpeg(process, isHeavy: isHeavy)
                ?? (isHeavy ? other(process) : nil)
        }
    }

    // MARK: Blender

    private static func blender(_ process: RunningProcess, isHeavy: Bool) -> OutsideRender? {
        guard let name = programName(process)?.lowercased(), name == "blender" || name.hasPrefix("blender-"),
            let arguments = process.arguments
        else { return nil }

        var isBackground = false
        var renders = false
        var usesCPU = false
        var scene: String?
        var script: String?
        var nextOutput: String?
        var output: String?
        var rest = arguments.dropFirst()
        while let option = rest.popFirst() {
            switch option {
            case "-b", "--background": isBackground = true
            case "-a", "--render-anim":
                renders = true
                output = nextOutput
            case "-f", "--render-frame":
                renders = true
                output = nextOutput
                _ = rest.popFirst()
            case "-P", "--python":
                script = rest.popFirst().map(lastComponent)
                renders = true
            case "--python-expr", "--python-text":
                renders = true
                _ = rest.popFirst()
            case "-o", "--render-output":
                // Blender reads options in order, so this applies to the renders after it. A script may choose its own.
                nextOutput = rest.popFirst()
            case "-c", "--command":
                // Runs one of Blender's own tools, such as its extension manager.
                return nil
            case "--":
                // The rest is for scripts and Cycles.
                if let device = rest.firstIndex(of: "--cycles-device"), device + 1 < rest.endIndex {
                    usesCPU = rest[device + 1].uppercased().hasPrefix("CPU")
                }
                rest = []
            case _ where blenderOptionsWithValue.contains(option): _ = rest.popFirst()
            default:
                if !option.hasPrefix("-"), scene == nil { scene = option }
            }
        }
        guard isBackground, renders else { return nil }

        var folder: String?
        if let output, output.hasPrefix("//") {
            // Two slashes mean the folder of the scene.
            folder = scene.flatMap { absolute($0, in: process.workingDirectory) }.map {
                self.folder(of: self.folder(of: $0) + "/" + output.dropFirst(2))
            }
        } else if let output {
            folder = absolute(output, in: process.workingDirectory).map(self.folder(of:))
        }
        return OutsideRender(
            identity: process.identity, name: "Blender", file: scene.map(lastComponent) ?? script,
            isGPUJob: isHeavy || !usesCPU, outputFolder: folder)
    }

    private static let blenderOptionsWithValue: Set<String> = [
        "-s", "--frame-start", "-e", "--frame-end", "-j", "--frame-jump", "-E", "--engine", "-t", "--threads",
        "-F", "--render-format", "-x", "--use-extension", "-S", "--scene", "--python-exit-code", "--addons",
        "--log", "--log-level", "--log-file", "--gpu-backend", "--gpu-vsync", "--debug-value",
        "--app-template", "--verbose",
    ]

    // MARK: ffmpeg

    private static func ffmpeg(_ process: RunningProcess, isHeavy: Bool) -> OutsideRender? {
        guard let name = programName(process)?.lowercased(), name == "ffmpeg" || name.hasPrefix("ffmpeg-"),
            var arguments = process.arguments?.dropFirst()
        else { return nil }
        // These may follow the output.
        while let last = arguments.last, ["-y", "-n", "-nostdin", "-hide_banner"].contains(last) {
            arguments.removeLast()
        }
        guard let output = arguments.popLast(), isFile(output), !arguments.contains("-vn") else { return nil }

        // With the output gone, an input that was the last argument isn't found. That command only describes a file.
        var hasInput = false
        for (option, value) in zip(arguments, arguments.dropFirst()) {
            switch option {
            case "-i":
                hasInput = true
                if liveSchemes.contains(where: value.lowercased().hasPrefix) { return nil }
            case "-f" where value == "avfoundation" || value == "null": return nil
            case "-c", "-codec", "-c:v", "-codec:v", "-vcodec":
                if value == "copy" { return nil }
            default: break
            }
        }
        guard hasInput else { return nil }
        return OutsideRender(
            identity: process.identity, name: "ffmpeg", file: lastComponent(output), isGPUJob: isHeavy,
            outputFolder: absolute(output, in: process.workingDirectory).map(folder(of:)))
    }

    private static let liveSchemes = ["rtsp:", "rtsps:", "rtmp:", "rtmps:", "rtp:", "srt:", "udp:"]

    private static func isFile(_ output: String) -> Bool {
        !output.hasPrefix("-") && !output.hasPrefix("pipe:") && !output.hasPrefix("/dev/")
            && !output.contains("://")
    }

    // MARK: Anything else

    private static func other(_ process: RunningProcess) -> OutsideRender? {
        guard let executable = process.executable else { return nil }
        let isSystem = ["/System/", "/usr/libexec/", "/usr/sbin/", "/Library/Apple/"]
            .contains(where: executable.hasPrefix)
        // Python on a Mac is an app without a window.
        let isPython = executable.hasSuffix("/Python.app/Contents/MacOS/Python")
        guard !isSystem, isPython || !executable.contains(".app/") else { return nil }
        let name = lastComponent(executable)
        let script =
            name.lowercased().hasPrefix("python")
            ? process.arguments?.dropFirst().first { !$0.hasPrefix("-") && $0.hasSuffix(".py") } : nil
        return OutsideRender(
            identity: process.identity, name: name, file: script.map(lastComponent), isGPUJob: true)
    }

    // MARK: Paths

    private static func programName(_ process: RunningProcess) -> String? {
        (process.executable ?? process.arguments?.first).map(lastComponent)
    }

    private static func lastComponent(_ path: String) -> String {
        path.split(separator: "/").last.map(String.init) ?? path
    }

    /// Nil if the path depends on a folder that isn't known.
    private static func absolute(_ path: String, in folder: String?) -> String? {
        path.hasPrefix("/") ? path : folder.map { $0 + "/" + path }
    }

    /// Everything before the last slash, because what follows it is a file name or the start of one.
    private static func folder(of path: String) -> String {
        let folder = path.lastIndex(of: "/").map { String(path[..<$0]) } ?? path
        return URL(filePath: folder.isEmpty ? "/" : folder).standardized.path(percentEncoded: false)
            .trimmingTrailingSlash
    }
}

extension String {
    fileprivate var trimmingTrailingSlash: String { count > 1 && hasSuffix("/") ? String(dropLast()) : self }
}
