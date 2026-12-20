import SwiftUI
import ReachCore

extension Color {
    static let reach = Color(red: 0.31, green: 0.32, blue: 0.88)
    static let panel = Color("Card")
    static let canvas = Color("Canvas")
}

extension Route {
    var label: String {
        switch self {
        case .lan: "局域网"
        case .mesh: "跨网"
        }
    }
}
extension Access {
    var title: String { self == .view ? "仅查看" : "远程控制" }
}

struct Panel<Content: View>: View {
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 17, content: content)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(22)
            .background(Color.panel, in: RoundedRectangle(cornerRadius: 19, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 19).stroke(.primary.opacity(0.08), lineWidth: 0.75))
            .shadow(color: .black.opacity(0.035), radius: 9, y: 3)
    }
}

struct Heading: View {
    let symbol: String
    let title: String
    let detail: String
    var color: Color = .reach
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            Image(systemName: symbol)
                .font(.system(size: 20, weight: .medium))
                .frame(width: 44, height: 44)
                .foregroundStyle(scheme == .dark && color == .reach ? Color(red: 0.71, green: 0.73, blue: 1) : color)
                .background(color.opacity(0.11), in: RoundedRectangle(cornerRadius: 13))
            VStack(alignment: .leading, spacing: 5) {
                Text(title).font(.title3.weight(.semibold))
                Text(detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

struct PrimaryStyle: ButtonStyle {
    var danger = false
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.body.weight(.semibold))
            .padding(.horizontal, 18).frame(minHeight: 40)
            .foregroundStyle(.white)
            .background(danger ? Color.red : Color.reach, in: RoundedRectangle(cornerRadius: 11))
            .opacity(enabled ? (configuration.isPressed ? 0.7 : 1) : 0.44)
            .contentShape(Rectangle())
    }
}

struct PageContent<Content: View>: View {
    @ViewBuilder var content: () -> Content
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18, content: content)
                .frame(maxWidth: 760)
                #if os(macOS)
                .padding(28)
                #else
                .padding(16)
                #endif
                .frame(maxWidth: .infinity)
        }
        .background(Color.canvas)
    }
}

struct Banner: View {
    let deviceID: String
    @Environment(\.dynamicTypeSize) private var typeSize
    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 9) {
                Label("本机设备", systemImage: "circle.fill")
                    .font(.callout.weight(.medium)).foregroundStyle(Color(red: 0.55, green: 0.98, blue: 0.90))
                Text(deviceID).font(.system(.title, design: .monospaced, weight: .bold))
                    .lineLimit(1).minimumScaleFactor(0.6)
                    .textSelection(.enabled)
                Text("首次配对后可授权无人值守").font(.callout).foregroundStyle(.white.opacity(0.82))
            }
            .layoutPriority(1)
            Spacer()
            if !typeSize.isAccessibilitySize {
                NetworkMark().frame(maxWidth: 220, minHeight: 98, maxHeight: 120)
                    .accessibilityHidden(true)
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 24).padding(.vertical, 16)
        .background {
            LinearGradient(colors: [Color(red: 0.11, green: 0.12, blue: 0.31), Color(red: 0.29, green: 0.28, blue: 0.78)],
                           startPoint: .leading, endPoint: .trailing)
                .overlay(alignment: .trailing) {
                    Circle().stroke(.white.opacity(0.08), lineWidth: 40).frame(width: 226).offset(x: 40, y: -18)
                }
        }
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
    }
}

struct NetworkMark: View {
    var body: some View {
        Canvas { context, size in
            let scale = min(size.width / 210, size.height / 108)
            context.translateBy(x: (size.width - 210 * scale) / 2, y: (size.height - 108 * scale) / 2)
            context.scaleBy(x: scale, y: scale)
            var link = Path()
            link.move(to: CGPoint(x: 20, y: 84))
            link.addCurve(to: CGPoint(x: 182, y: 38), control1: CGPoint(x: 88, y: 122), control2: CGPoint(x: 110, y: -18))
            context.stroke(link, with: .color(.mint), style: StrokeStyle(lineWidth: 2, dash: [4, 5]))
            for (x, y) in [(20, 84), (72, 80), (138, 25), (182, 38)] {
                context.fill(Path(ellipseIn: CGRect(x: x - 4, y: y - 4, width: 8, height: 8)), with: .color(.mint))
            }
            for (x, y, width, height, angle) in [(25.0, 10.0, 89.0, 57.0, -0.12), (140.0, 39.0, 39.0, 65.0, 0.16)] {
                var layer = context
                layer.translateBy(x: x + width / 2, y: y + height / 2)
                layer.rotate(by: .radians(angle))
                let rect = CGRect(x: -width / 2, y: -height / 2, width: width, height: height)
                let panel = Path(roundedRect: rect, cornerRadius: 8)
                layer.fill(panel, with: .linearGradient(Gradient(colors: [.indigo, .cyan]),
                                                        startPoint: rect.origin, endPoint: CGPoint(x: 28, y: 38)))
                layer.stroke(panel, with: .color(.white.opacity(0.94)), lineWidth: 3)
                if width > height {
                    layer.fill(Path(roundedRect: CGRect(x: -16, y: height / 2 + 6, width: 32, height: 3), cornerRadius: 2),
                               with: .color(.white))
                }
                layer.draw(Image(systemName: "arrow.up.right.and.arrow.down.left"), at: .zero)
            }
        }
    }
}
