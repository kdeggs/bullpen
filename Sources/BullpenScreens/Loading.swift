import SwiftUI

/// Stands for something that is on its way, about as large as it will be, so that nothing moves when it comes.
struct Skeleton: View {
    /// `nil` takes all the room there is.
    var width: CGFloat?
    var height: CGFloat? = 12
    var radius: CGFloat = 4
    /// On a ground that is dark in both looks, such as a picture that isn't there yet.
    var isOnBlack = false
    @State private var isBright = false
    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceMotion) private var keepsStill

    var body: some View {
        RoundedRectangle(cornerRadius: radius)
            .fill(
                isOnBlack
                    ? Color.hex(0xc9cecb).opacity(isBright ? 0.38 : 0.24)
                    : palette.quietOnStage.opacity(isBright ? 0.26 : 0.13)
            )
            .frame(maxWidth: width ?? .infinity, maxHeight: height ?? .infinity)
            .frame(width: width, height: height)
            .onAppear {
                guard !keepsStill else { return }
                // An answer that never comes keeps nothing moving.
                withAnimation(.easeInOut(duration: 0.9).repeatCount(21, autoreverses: true)) {
                    isBright = true
                }
            }
            .accessibilityHidden(true)
    }
}

/// Most answers are there within a moment, and a placeholder that only flashes is worse than none.
struct AfterAMoment<Content: View>: View {
    @ViewBuilder let content: Content
    @State private var isShown = false

    var body: some View {
        content.opacity(isShown ? 1 : 0)
            .task {
                guard (try? await Task.sleep(for: .milliseconds(120))) != nil else { return }
                withAnimation(.easeOut(duration: 0.2)) { isShown = true }
            }
    }
}

/// A ball that warms up along its seam while a picture or a list is read.
struct WarmingUp: View {
    /// What it waits for. It also stands there as words, unless there is no room.
    let words: String
    var width: CGFloat = 200
    var hasWords = true
    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceMotion) private var wantsLessMotion
    /// An answer that never comes keeps nothing moving.
    @State private var isTired = false
    private var keepsStill: Bool { wantsLessMotion || isTired }

    /// Back and forth, slower at both ends.
    static func part(at time: TimeInterval) -> Double { 0.5 - 0.5 * cos(time / 2.6 * 2 * .pi) }

    var body: some View {
        VStack(spacing: 8) {
            ZStack(alignment: .topLeading) {
                Seam(part: 0, hasBall: false).opacity(0.7)
                TimelineView(.animation(minimumInterval: 1 / 60, paused: keepsStill)) { time in
                    let part = keepsStill ? 0.5 : Self.part(at: time.date.timeIntervalSinceReferenceDate)
                    Ball(ground: palette.stage)
                        // As far as it rolls: once around for each of its circumferences.
                        .rotationEffect(.radians(part * width / 6.5))
                        .position(x: part * width, y: Seam.height(part))
                }
            }
            .frame(width: width, height: 26)
            if hasWords { Text(words).foregroundStyle(palette.quietOnStage) }
        }
        .task { if (try? await Task.sleep(for: .seconds(20))) != nil { isTired = true } }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(words)
    }
}

/// Names and values, such as the facts beside a frame.
struct SkeletonRows: View {
    var count = 6
    var body: some View {
        VStack(spacing: 0) {
            ForEach(0..<count, id: \.self) { index in
                HStack {
                    Skeleton(width: [92, 70, 84, 60][index % 4])
                    Spacer(minLength: 12)
                    Skeleton(width: [58, 88, 46, 72][index % 4])
                }
                .padding(.vertical, 6.5)
            }
        }
    }
}

/// The lines of a box in Settings.
struct SkeletonLines: View {
    let count: Int
    @Environment(\.palette) private var palette
    var body: some View {
        ForEach(0..<count, id: \.self) { index in
            palette.line.frame(height: 1)
            HStack {
                VStack(alignment: .leading, spacing: 7) {
                    Skeleton(width: [128, 104, 140][index % 3])
                    Skeleton(width: [190, 160, 176][index % 3], height: 10)
                }
                Spacer(minLength: 12)
                Skeleton(width: 96, height: 32, radius: 6)
            }
            .padding(.vertical, 11)
        }
    }
}

/// The jobs in the left column.
struct SkeletonJobs: View {
    let count: Int
    var body: some View {
        ForEach(0..<count, id: \.self) { index in
            HStack(spacing: 10) {
                Skeleton(width: 64, height: 36, radius: 2)
                VStack(alignment: .leading, spacing: 8) {
                    Skeleton(width: [112, 90, 126][index % 3])
                    Skeleton(width: [150, 130, 116][index % 3], height: 10)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16).padding(.vertical, 8)
        }
    }
}

/// The Live screen before the service has answered.
struct LiveLoading: View {
    /// Without the queue, if that is there already.
    var hasQueue = true
    @Environment(\.palette) private var palette

    var body: some View {
        HStack(spacing: 0) {
            if hasQueue {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach([1, 1, 2, 3], id: \.self) { count in
                        Skeleton(width: 84).padding(.horizontal, 16).padding(.top, 18).padding(.bottom, 8)
                        SkeletonJobs(count: count)
                    }
                    Spacer(minLength: 0)
                }
                .frame(width: 290).background { Stripes() }
                palette.line.frame(width: 1)
            }
            VStack(alignment: .leading, spacing: 10) {
                VStack(alignment: .leading, spacing: 9) {
                    Skeleton(width: 170, height: 18)
                    Skeleton(width: 260)
                }
                .padding(.vertical, 3)
                Color.hex(0x101111).aspectRatio(16 / 9, contentMode: .fit)
                    .overlay { WarmingUp(words: "Looking at the queue") }
                Skeleton(width: 300, height: 32, radius: 6)
                Skeleton(height: 78)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16).padding(.vertical, 12)
            .frame(maxWidth: .infinity, maxHeight: .infinity).background(palette.stage)
            palette.line.frame(width: 1)
            VStack(alignment: .leading, spacing: 14) {
                Skeleton(width: 150, height: 64)
                SkeletonRows(count: 7)
                Skeleton(width: 100).padding(.top, 8)
                SkeletonRows(count: 5)
                Spacer(minLength: 0)
            }
            .padding(16).frame(width: 270).background(palette.panel)
        }
    }
}

/// The Frames screen before the list of frames is there. Its name and the choice of another job stand there already.
struct FramesLoading<Name: View>: View {
    let isSheet: Bool
    @ViewBuilder let name: Name
    @Environment(\.palette) private var palette

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    name
                    Spacer()
                    AfterAMoment {
                        HStack(spacing: 8) {
                            ForEach([62, 190, 148], id: \.self) {
                                Skeleton(width: $0, height: 32, radius: 6)
                            }
                        }
                    }
                }
                AfterAMoment { if isSheet { sheet } else { single } }
            }
            .padding(.horizontal, 16).padding(.vertical, 12)
            .frame(maxWidth: .infinity, maxHeight: .infinity).background(palette.stage)
            if !isSheet {
                palette.line.frame(width: 1)
                AfterAMoment {
                    VStack(alignment: .leading, spacing: 14) {
                        HStack(spacing: 14) {
                            Skeleton(width: 100, height: 54)
                            Skeleton(height: 54)
                        }
                        SkeletonRows(count: 5)
                        Skeleton(height: 78, radius: 0)
                        SkeletonRows(count: 7)
                        Spacer(minLength: 0)
                    }
                    .padding(16)
                }
                .frame(width: 290).frame(maxHeight: .infinity).background(palette.panel)
            }
        }
    }

    private var single: some View {
        VStack(alignment: .leading, spacing: 10) {
            ZStack {
                Color.hex(0x101111).aspectRatio(16 / 9, contentMode: .fit)
                WarmingUp(words: "Reading the frames")
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            HStack(spacing: 8) {
                ForEach([137, 128, 80, 58, 51, 104], id: \.self) {
                    Skeleton(width: $0, height: 32, radius: 6)
                }
            }
            HStack(spacing: 6) {
                ForEach(0..<20, id: \.self) { _ in Skeleton(width: 92, height: 52, radius: 0) }
            }
            .frame(maxWidth: .infinity, alignment: .leading).frame(height: 76, alignment: .top).clipped()
            Seam(part: 0, hasBall: false).frame(height: 44, alignment: .top)
        }
    }
    private var sheet: some View {
        GeometryReader { place in
            let columns = ContactSheet.columns(in: place.size.width - 8, size: 96)
            LazyVGrid(
                columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: columns), spacing: 30
            ) {
                ForEach(0..<(columns * 5), id: \.self) { _ in
                    Skeleton(height: nil, radius: 0).aspectRatio(16 / 9, contentMode: .fit)
                }
            }
            .padding(4)
        }
        .overlay {
            WarmingUp(words: "Reading the frames").padding(20).background(
                palette.stage, in: .rect(cornerRadius: 10))
        }
    }
}
