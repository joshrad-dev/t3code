import SwiftUI

enum FeatureThreadInspectorTab: String, CaseIterable, Identifiable {
    case files
    case review
    case git
    case terminal

    var id: String { rawValue }

    var title: String {
        switch self {
        case .files: "Files"
        case .review: "Review"
        case .git: "Git"
        case .terminal: "Terminal"
        }
    }

    var systemImage: String {
        switch self {
        case .files: "folder"
        case .review: "doc.text.magnifyingglass"
        case .git: "arrow.triangle.branch"
        case .terminal: "terminal"
        }
    }

    static func tab(for surface: FeatureThreadToolSurface) -> Self? {
        switch surface {
        case .files, .file: .files
        case .review: .review
        case .sourceControl: .git
        case .terminal: .terminal
        case .devices, .browser: nil
        }
    }

    var defaultSurface: FeatureThreadToolSurface {
        switch self {
        case .files: .files
        case .review: .review
        case .git: .sourceControl(.git)
        case .terminal: .terminal(nil)
        }
    }
}

enum FeatureThreadInspectorPresentation {
    static let defaultWidth: CGFloat = 400

    static func displaysInInspector(
        surface: FeatureThreadToolSurface?,
        horizontalSizeClass: UserInterfaceSizeClass?
    ) -> Bool {
        guard horizontalSizeClass == .regular, let surface else { return false }
        return surface.supportsInspector
    }
}

/// iOS 16.1-safe right-hand inspector pane mounted alongside the thread on iPad
/// regular width so Files, Review, Git, and Terminal stay visible beside chat.
struct FeatureThreadInspector<Content: View>: View {
    let surface: FeatureThreadToolSurface
    let changedFileCount: Int
    let onSelectSurface: (FeatureThreadToolSurface) -> Void
    let onClose: () -> Void
    @ViewBuilder let content: (FeatureThreadToolSurface) -> Content

    private var activeTab: FeatureThreadInspectorTab? {
        FeatureThreadInspectorTab.tab(for: surface)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(FeatureThreadInspectorTab.allCases) { tab in
                            let selected = activeTab == tab
                            Button {
                                if !selected {
                                    onSelectSurface(tab.defaultSurface)
                                }
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: tab.systemImage)
                                        .font(.system(size: 11, weight: .semibold))
                                    Text(tab.title)
                                        .font(T3Typography.supportingStrong)
                                        .lineLimit(1)
                                    if tab == .review && changedFileCount > 0 {
                                        Text("\(changedFileCount)")
                                            .font(.caption2.weight(.semibold).monospacedDigit())
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1)
                                            .background(
                                                (selected ? Color.white.opacity(0.22) : T3Colors.accent.opacity(0.16)),
                                                in: Capsule()
                                            )
                                            .foregroundStyle(selected ? .white : T3Colors.accent)
                                    }
                                }
                                .padding(.horizontal, 9)
                                .frame(height: 30)
                                .background(
                                    selected ? T3Colors.accent : T3Colors.subtle,
                                    in: Capsule()
                                )
                                .foregroundStyle(selected ? .white : T3Colors.textSecondary)
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("thread-inspector-tab-\(tab.rawValue)")
                        }
                    }
                }

                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(T3Colors.textSecondary)
                        .frame(width: 30, height: 30)
                        .background(T3Colors.subtle, in: Circle())
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close inspector")
                .accessibilityIdentifier("thread-inspector-close")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(T3Colors.surface)

            Rectangle()
                .fill(T3Colors.border)
                .frame(height: 1)

            NavigationStack {
                content(surface)
            }
            .id(activeTab ?? .files)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(T3Colors.background)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("thread-inspector-pane")
    }
}
