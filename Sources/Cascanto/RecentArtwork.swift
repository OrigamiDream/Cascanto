import SwiftUI

/// Keep a bounded set of stills ready while projects move between the grid,
/// a folder's cover, and the drag preview. The renderer works serially off-main.
@MainActor final class RecentPreviews {
    let renderer = ProjectPreviewRenderer()
    private let images = NSCache<NSString, CGImage>()

    init() { images.totalCostLimit = 64 * 1024 * 1024 }

    subscript(project: RecentProject) -> CGImage? {
        get { images.object(forKey: key(project)) }
        set {
            if let image = newValue {
                images.setObject(image, forKey: key(project), cost: image.height * image.bytesPerRow)
            }
        }
    }

    private func key(_ project: RecentProject) -> NSString {
        "\(project.modified?.timeIntervalSince1970 ?? 0):\(project.url.absoluteString)" as NSString
    }
}

struct ProjectThumbnail: View {
    let project: RecentProject
    let previews: RecentPreviews
    let radius: CGFloat
    @State private var image: CGImage?

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: radius)
        shape.fill(.quaternary)
            .aspectRatio(16 / 9, contentMode: .fit)
            .overlay {
                if let image = image ?? previews[project] {
                    Image(decorative: image, scale: 2).resizable().interpolation(.high)
                } else {
                    Image(systemName: "pianokeys").font(.title2).foregroundStyle(.secondary)
                }
            }
            .clipShape(shape)
            .overlay { shape.strokeBorder(.primary.opacity(0.12)) }
            .task(id: project.modified, priority: .utility) {
                image = previews[project]
                guard image == nil else { return }
                let preview = try? await previews.renderer.image(for: project.url)
                guard !Task.isCancelled else { return }
                previews[project] = preview
                withAnimation(.easeOut(duration: 0.15)) { image = preview }
            }
            .onDisappear { image = nil }
    }
}

struct DragPreview: View {
    let drag: ProjectDrag
    let previews: RecentPreviews

    var body: some View {
        if let project = drag.project {
            let count = drag.ids.count
            ProjectThumbnail(project: project, previews: previews, radius: 7)
                .frame(width: 142)
                .rotationEffect(.degrees(-5))
                .shadow(color: .black.opacity(0.32), radius: 6, y: 3)
                .overlay(alignment: .topTrailing) {
                    if count > 1 {
                        Text("\(count)").font(.headline).foregroundStyle(.white)
                            .padding(.horizontal, 7).frame(minHeight: 22).background(.tint, in: .capsule)
                            .offset(x: 7, y: -9)
                    }
                }
                .padding(14)
                .position(drag.location)
                .transition(.scale(scale: 0.8).combined(with: .opacity))
        }
    }
}

struct FolderCover {
    let projects: [RecentProject]
    var usesCoverFlow: Bool { projects.count > 4 }

    // One center card and up to three neighbors on either side.
    private var sides: (left: Int, right: Int) {
        let count = min(projects.count, 7)
        return ((count - 1) / 2, count / 2)
    }

    func index(at x: CGFloat, width: CGFloat) -> Int {
        guard usesCoverFlow, width > 0 else { return 0 }
        return min(projects.count - 1, max(0, Int(x / width * CGFloat(projects.count))))
    }

    func cards(focus: Int, incoming: Set<URL>) -> [(offset: Int, element: RecentProject)] {
        guard usesCoverFlow else { return Array(projects.enumerated()) }

        // Briefly put new arrivals up front, even if they were last played long ago.
        let ordered: [RecentProject]
        if incoming.isEmpty {
            ordered = projects
        } else {
            ordered = projects.filter { incoming.contains($0.id) } + projects.filter { !incoming.contains($0.id) }
        }
        // Wrap at the ends so the newest project can start in the middle.
        let center = incoming.isEmpty && ordered.indices.contains(focus) ? focus : 0
        return (-sides.left...sides.right).map { offset in
            (offset, ordered[(center + offset + ordered.count) % ordered.count])
        }
    }

    // Coordinates are fractions of the cover, relative to its center.
    func pose(at index: Int) -> (x: CGFloat, y: CGFloat, width: CGFloat, angle: Double, turn: Double) {
        let side: CGFloat = index.isMultiple(of: 2) ? -1 : 1
        switch projects.count {
        case 1: return (0, 0, 0.67, -4, 0)
        case 2: return (side * 0.16, side * 0.055, 0.55, side * 7, 0)
        case 3 where index == 2: return (0, 0.14, 0.5, -2, 0)
        case 3: return (side * 0.185, -0.105, 0.465, side * 9, 0)
        case 4: return (side * 0.195, index < 2 ? -0.175 : 0.175, 0.415, side * (index < 2 ? 5 : 3), 0)
        default:
            if index == 0 { return (0, 0, 0.54, 0, 0) }
            let direction: CGFloat = index < 0 ? -1 : 1
            let depth = CGFloat(abs(index))
            let slots = CGFloat(index < 0 ? sides.left : sides.right)
            let width = 0.48 - depth * 0.045
            // Distribute the exposed edges evenly from the center card to the margin.
            let x = 0.27 + 0.19 * depth / slots - width * 0.15
            // Tilt the outer edge toward the viewer on both sides.
            return (direction * x, 0, width, 0, -direction * 75)
        }
    }
}

struct FolderPreview: View {
    let group: RecentFolder
    let projects: [RecentProject]
    let incoming: Set<URL>
    let targeted: Bool
    let previews: RecentPreviews
    let artwork: Namespace.ID
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hoveredIndex: Int?

    var body: some View {
        let cover = FolderCover(projects: projects)
        let focus = cover.usesCoverFlow && !targeted && incoming.isEmpty ? hoveredIndex : nil
        let cards = cover.cards(focus: focus ?? 0, incoming: incoming)
        let spread = !reduceMotion && !cover.usesCoverFlow && (targeted || hoveredIndex != nil)
        Color.clear.aspectRatio(16 / 9, contentMode: .fit)
            .overlay {
                GeometryReader { proxy in
                    let size = proxy.size
                    let radius = size.height * 0.06
                    let shape = RoundedRectangle(cornerRadius: radius)
                    ZStack {
                        CoverBackground(id: group.id)
                            .clipShape(shape)
                            .overlay { shape.strokeBorder(.primary.opacity(0.14)) }
                        if cards.isEmpty {
                            Image(systemName: "square.stack.3d.up")
                                .font(.system(size: size.height * 0.32, weight: .light))
                                .foregroundStyle(.white.opacity(0.85))
                        }
                        ForEach(cards, id: \.element.id) { index, project in
                            let pose = cover.pose(at: index)
                            let fan: CGFloat = spread ? 1.13 : 1
                            ProjectThumbnail(project: project, previews: previews, radius: radius * 0.66)
                                .overlay {
                                    RoundedRectangle(cornerRadius: radius * 0.66).strokeBorder(.white.opacity(0.45))
                                }
                                .shadow(color: .black.opacity(0.36), radius: radius * 0.8, y: radius * 0.5)
                                .matchedGeometryEffect(id: project.id, in: artwork)
                                .frame(width: size.width * pose.width)
                                .rotationEffect(.degrees(pose.angle * fan))
                                .rotation3DEffect(.degrees(pose.turn), axis: (x: 0, y: 1, z: 0), perspective: 0.3)
                                .offset(
                                    x: pose.x * size.width * fan, y: (pose.y * fan - (spread ? 0.025 : 0)) * size.height
                                )
                                .zIndex(cover.usesCoverFlow ? Double(cards.count - abs(index)) : 0)
                                .transition(.scale(scale: 0.85).combined(with: .opacity))
                        }
                    }
                    .animation(.spring(duration: 0.32, bounce: 0.18), value: spread)
                    .animation(reduceMotion ? nil : .smooth(duration: 0.2), value: focus)
                    .overlay(alignment: .bottom) {
                        if let focus, projects.indices.contains(focus), size.width >= 180 {
                            HStack(spacing: 7) {
                                Text(projects[focus].name).lineLimit(1).truncationMode(.middle)
                                Text("\(focus + 1) / \(projects.count)").monospacedDigit().fixedSize().opacity(0.8)
                            }
                            .font(.caption.weight(.medium)).foregroundStyle(.white)
                            .shadow(color: .black.opacity(0.6), radius: 2, y: 1)
                            .padding(.horizontal, 12).padding(.bottom, size.height * 0.05)
                        }
                    }
                    .contentShape(Rectangle())
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let point):
                            hoveredIndex = cover.index(at: point.x, width: size.width)
                        case .ended: hoveredIndex = nil
                        }
                    }
                }
            }
            .keyframeAnimator(initialValue: 1.0, trigger: reduceMotion ? 0 : projects.count) { view, scale in
                view.scaleEffect(scale)
            } keyframes: { _ in
                CubicKeyframe(0.95, duration: 0.12)
                SpringKeyframe(1, duration: 0.42, spring: .bouncy)
            }
    }
}

private struct CoverBackground: View {
    let id: UUID

    var body: some View {
        let hue = [0.72, 0.56, 0.88, 0.64, 0.47][Int(id.uuid.0) % 5]
        let shadow = Color(hue: hue, saturation: 0.54, brightness: 0.29)
        let light = Color(hue: hue, saturation: 0.52, brightness: 0.92)
        LinearGradient(colors: [light, shadow], startPoint: .topLeading, endPoint: .bottomTrailing)
            .overlay {
                // A staff curves behind the scores like the lines of a music cover.
                Canvas { context, size in
                    let w = size.width
                    let h = size.height
                    for line in 0..<5 {
                        let y = CGFloat(line) * 0.056 * h
                        var path = Path()
                        path.move(to: CGPoint(x: 0, y: 0.65 * h + y))
                        path.addCurve(
                            to: CGPoint(x: w, y: 0.11 * h + y),
                            control1: CGPoint(x: w * 0.40, y: h * 0.98 + y),
                            control2: CGPoint(x: w * 0.65, y: y - 0.04 * h))
                        context.stroke(path, with: .color(.white.opacity(0.25)), lineWidth: h * 0.006)
                    }
                }
            }
    }
}
