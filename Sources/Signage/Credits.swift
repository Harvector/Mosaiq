import AppKit
import SwiftUI

/// The makers' links that always stay at the right end of the status bar.
struct CreditLinks: View {
    var body: some View {
        HStack(spacing: 14) {
            ForEach(Credit.all) { CreditLink(credit: $0) }
        }
        .fixedSize()
    }
}

struct Credit: Identifiable {
    var name: String
    var url: URL
    var icon: IconShape
    var id: String { name }

    static let all = [
        Credit(name: "Takuan_147", url: URL(string: "https://takuan-147.xyz")!, icon: .takuan),
        Credit(name: "Harvector", url: URL(string: "https://harvector.net")!, icon: .harvector)
    ]
}

@MainActor
enum AboutPanel {
    /// The version and copyright lines come from Info.plist.
    static func show() {
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        let credits = NSAttributedString(string: "Mosaïq by Harvector", attributes: [
            .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize),
            .foregroundColor: NSColor.labelColor, .paragraphStyle: style
        ])
        NSApp.activate(ignoringOtherApps: true)
        NSApp.orderFrontStandardAboutPanel(options: [.credits: credits])
    }
}

private struct CreditLink: View {
    let credit: Credit
    @Environment(\.openURL) private var openURL

    var body: some View {
        Button { openURL(credit.url) } label: {
            Label { Text(credit.name) } icon: {
                credit.icon.aspectRatio(credit.icon.box.width / credit.icon.box.height, contentMode: .fit).frame(height: 11)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .pointerStyleLink()
        .help(credit.url.absoluteString)
        .accessibilityLabel("\(credit.name) のサイトを開く")
        .accessibilityAddTraits(.isLink)
    }
}

private extension View {
    @ViewBuilder func pointerStyleLink() -> some View {
        if #available(macOS 15, *) { pointerStyle(.link) } else { self }
    }
}

/// A single filled SVG path that uses only absolute M, L, C and Z commands.
struct IconShape: Shape {
    var box: CGRect
    var outline: Path

    init(box: CGRect, data: String) {
        self.box = box
        outline = Self.parse(data)
    }

    func path(in rect: CGRect) -> Path {
        let scale = min(rect.width / box.width, rect.height / box.height)
        return outline.applying(CGAffineTransform(translationX: rect.midX, y: rect.midY)
            .scaledBy(x: scale, y: scale).translatedBy(x: -box.midX, y: -box.midY))
    }

    private static func parse(_ data: String) -> Path {
        var path = Path()
        let scanner = Scanner(string: data)
        scanner.charactersToBeSkipped = CharacterSet(charactersIn: " ,\n")
        func points(_ count: Int) -> [CGPoint]? {
            var result: [CGPoint] = []
            for _ in 0..<count {
                guard let x = scanner.scanDouble(), let y = scanner.scanDouble() else { return nil }
                result.append(CGPoint(x: x, y: y))
            }
            return result
        }
        while let command = scanner.scanCharacter() {
            switch command {
            case "M": if let p = points(1) { path.move(to: p[0]) }
            case "L": if let p = points(1) { path.addLine(to: p[0]) }
            case "C": if let p = points(3) { path.addCurve(to: p[2], control1: p[0], control2: p[1]) }
            case "Z": path.closeSubpath()
            default: assertionFailure("Unsupported path command \(command)")
            }
        }
        return path
    }

    static let takuan = IconShape(box: CGRect(x: 242.168, y: 231.587, width: 515.663, height: 536.827), data: """
    M635.093 231.587 C524.627 231.587 512.355 316.439 512.355 452.514 C512.355 466.073 523.355 477.063 536.905 \
    477.063 L733.282 477.063 C746.832 477.063 757.832 466.078 757.832 452.514 C757.827 316.439 745.554 231.587 \
    635.093 231.587Z M274.195 236.498 C259.567 236.498 250.088 251.867 256.619 264.919 L359.868 471.392 C367.085 \
    485.866 387.753 485.866 394.97 471.392 L498.219 264.919 C504.75 251.867 495.221 236.498 480.643 236.498 \
    L274.195 236.498Z M536.905 522.937 C523.355 522.937 512.355 533.927 512.355 547.486 C512.355 683.561 524.627 \
    768.413 635.093 768.413 C745.559 768.413 757.832 683.561 757.832 547.486 C757.832 533.932 746.837 522.937 \
    733.282 522.937 L536.905 522.937 L536.905 522.937Z M447.454 524.159 C444.114 524.05 440.729 524.811 437.488 \
    526.615 L252.349 628.457 C238.75 635.923 238.8 655.417 252.349 662.878 L437.389 764.521 C450.447 771.714 \
    466.452 762.245 466.452 747.313 L466.452 543.798 C466.452 532.595 457.47 524.488 447.454 524.159 L447.454 \
    524.159Z
    """)

    static let harvector = IconShape(box: CGRect(x: 268.958, y: 230.475, width: 262.083, height: 339.05), data: """
    M343.607 230.475 C338.714 230.482 333.983 231.184 329.575 232.761 C294.313 245.381 279.311 314.537 279.311 \
    314.537 C275.513 328.957 272.451 343.667 270.737 357.905 C262.322 427.8 286.502 486.036 286.502 486.036 \
    C309.855 551.259 381.461 585.292 446.735 562.391 C446.735 562.391 400.261 431.17 380.761 376.104 C378.976 \
    371.791 381.02 366.844 385.334 365.06 C386.412 364.613 387.536 364.406 388.634 364.414 C391.928 364.44 395.04 \
    366.397 396.379 369.632 C424.195 428.068 451.998 486.495 479.814 544.93 C523.427 512.787 542.844 454.752 \
    523.643 401.126 C523.643 401.126 505.365 340.784 454.498 292.116 C444.141 282.207 432.429 272.779 420.349 \
    264.052 C420.349 264.052 377.856 230.428 343.607 230.475Z
    """)
}
