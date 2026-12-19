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

struct FolderPreview: View {
    let group: RecentFolder
    let projects: [RecentProject]
    let incoming: Set<URL>
    let targeted: Bool
    let previews: RecentPreviews
    let artwork: Namespace.ID
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false

    // Bring a new arrival to the front briefly even when there are already
    // four more recently played songs in the folder.
    private var cover: [RecentProject] {
        if projects.count <= 4 || incoming.isEmpty { return Array(projects.prefix(4)) }
        let added = projects.filter { incoming.contains($0.id) }.suffix(4)
        return Array(projects.filter { !incoming.contains($0.id) }.prefix(4 - added.count) + added)
    }

    var body: some View {
        let cards = cover
        let spread = !reduceMotion && (targeted || hovered)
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
                        ForEach(Array(cards.enumerated()), id: \.element.id) { index, project in
                            let pose = pose(index, count: cards.count)
                            let fan: CGFloat = spread ? 1.13 : 1
                            ProjectThumbnail(project: project, previews: previews, radius: radius * 0.66)
                                .overlay {
                                    RoundedRectangle(cornerRadius: radius * 0.66).strokeBorder(.white.opacity(0.45))
                                }
                                .shadow(color: .black.opacity(0.36), radius: radius * 0.8, y: radius * 0.5)
                                .matchedGeometryEffect(id: project.id, in: artwork)
                                .frame(width: size.width * pose.width)
                                .rotationEffect(.degrees(pose.angle * fan))
                                .offset(
                                    x: pose.x * size.width * fan, y: (pose.y * fan - (spread ? 0.025 : 0)) * size.height
                                )
                                .transition(.scale(scale: 0.85).combined(with: .opacity))
                        }
                    }
                    .animation(.spring(duration: 0.32, bounce: 0.18), value: spread)
                }
            }
            .keyframeAnimator(initialValue: 1.0, trigger: reduceMotion ? 0 : projects.count) { view, scale in
                view.scaleEffect(scale)
            } keyframes: { _ in
                CubicKeyframe(0.95, duration: 0.12)
                SpringKeyframe(1, duration: 0.42, spring: .bouncy)
            }
            .onHover { hovered = $0 }
    }

    // Coordinates are fractions of the cover, relative to its center.
    private func pose(_ index: Int, count: Int) -> (x: CGFloat, y: CGFloat, width: CGFloat, angle: Double) {
        let side: CGFloat = index.isMultiple(of: 2) ? -1 : 1
        switch count {
        case 1: return (0, 0, 0.67, -4)
        case 2: return (side * 0.16, side * 0.055, 0.55, side * 7)
        case 3 where index == 2: return (0, 0.14, 0.5, -2)
        case 3: return (side * 0.185, -0.105, 0.465, side * 9)
        default: return (side * 0.195, index < 2 ? -0.175 : 0.175, 0.415, side * (index < 2 ? 5 : 3))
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
