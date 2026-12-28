/// The start-up art: the name in jersey lettering beside a home plate, with a red lace under it.
///
/// While something renders, the red part of the lace is the finished part of the render.
enum Banner {
    private typealias Color = (red: Int, green: Int, blue: Int)
    static let width = 72
    private static let height = 16
    private static let nameStart = 20

    private static let shadow: Color = (38, 84, 64)
    private static let seam: Color = (209, 47, 47)
    private static let lace: Color = (224, 58, 58)
    private static let laceAhead: Color = (78, 84, 81)

    private static let letters: [Character: [String]] = [
        "B": [
            "######.", "#######", "##...##", "##...##", "######.", "######.", "##...##", "##...##", "#######",
            "######.",
        ],
        "U": Array(repeating: "##...##", count: 8) + ["#######", ".#####."],
        "L": Array(repeating: "##....", count: 8) + ["######", "######"],
        "P": [
            "######.", "#######", "##...##", "##...##", "#######", "######.", "##.....", "##.....", "##.....",
            "##.....",
        ],
        "E": [
            "######", "######", "##....", "##....", "#####.", "#####.", "##....", "##....", "######",
            "######",
        ],
        "N": [
            "##...##", "###..##", "###..##", "####.##", "####.##", "##.####", "##.####", "##..###", "##..###",
            "##...##",
        ],
    ]

    private static func shade(_ row: Int, _ first: Int, _ last: Int) -> Color {
        let part = min(1, max(0, Double(row - first) / Double(last - first)))
        func mix(_ from: Int, _ to: Int) -> Int { Int((Double(from) + Double(to - from) * part).rounded()) }
        return (mix(255, 205), mix(255, 206), mix(252, 199))
    }

    private struct Point: Hashable { var x: Int, y: Int }

    private static func pixels(progress: Double?) -> [[Color?]] {
        var grid = [[Color?]](repeating: [Color?](repeating: nil, count: 80), count: height)
        // The plate, with its seam.
        for y in 0..<height {
            for x in 0..<(10 + min(y, height - 1 - y)) { grid[y][x] = shade(y, 0, height - 1) }
        }
        let line = [6] + Array(repeating: 7, count: 14) + [6]
        for y in 0..<height { grid[y][line[y]] = seam }
        for y in [1, 5, 9, 13] {
            for side in [-1, 1] {
                grid[y][line[y] + 2 * side] = seam
                grid[y + 1][line[y + 1] + side] = seam
            }
        }
        // The name, with its shadow.
        var face: Set<Point> = []
        var start = nameStart
        for letter in "BULLPEN" {
            guard let rows = letters[letter] else { continue }
            for (y, row) in rows.enumerated() {
                for (x, mark) in row.enumerated() where mark == "#" {
                    face.insert(Point(x: start + x, y: y + 1))
                }
            }
            start += rows[0].count + 1
        }
        for point in face {
            for (x, y) in [(1, 1), (1, 0), (0, 1)] {
                let below = Point(x: point.x + x, y: point.y + y)
                if !face.contains(below) { grid[below.y][below.x] = shadow }
            }
        }
        for point in face { grid[point.y][point.x] = shade(point.y, 1, 10) }
        // The lace.
        let count = (start - nameStart) / 4
        let done = progress.map { Int((Double(count) * $0).rounded()) } ?? count
        for index in 0..<count {
            let color = index < done ? lace : laceAhead
            let x = nameStart + index * 4
            for step in 0..<2 {
                grid[13][x + step] = color
                grid[14][x + 1 + step] = color
                grid[15][x + step] = color
            }
        }
        return grid.map { Array($0[..<(start + 1)]) }
    }

    /// Two pixels share one character, so the art is half as high as the grid.
    static func text(progress: Double? = nil, isColored: Bool) -> String {
        let grid = pixels(progress: progress)
        return stride(from: 0, to: height, by: 2).map { y in
            let cells = zip(grid[y], grid[y + 1]).map { isColored ? colored($0, $1) : plain($0, $1) }
            return trimmed(cells.joined())
        }.joined(separator: "\n")
    }

    private static func trimmed(_ line: String) -> String {
        String(line.reversed().drop { $0 == " " }.reversed())
    }

    private static func colored(_ top: Color?, _ bottom: Color?) -> String {
        func code(_ color: Color, _ kind: Int) -> String {
            "\u{1B}[\(kind);2;\(color.red);\(color.green);\(color.blue)m"
        }
        let end = "\u{1B}[0m"
        return switch (top, bottom) {
        case (nil, nil): " "
        case (let top?, nil): code(top, 38) + "▀" + end
        case (nil, let bottom?): code(bottom, 38) + "▄" + end
        case (let top?, let bottom?): code(top, 38) + code(bottom, 48) + "▀" + end
        }
    }

    /// Without color the seam is cut out of the plate, and the letters have no shadow.
    private static func plain(_ top: Color?, _ bottom: Color?) -> String {
        func isInk(_ color: Color?) -> Bool {
            guard let color else { return false }
            return color != shadow && color != seam
        }
        return switch (isInk(top), isInk(bottom)) {
        case (false, false): " "
        case (true, true): "█"
        case (true, false): "▀"
        case (false, true): "▄"
        }
    }
}
