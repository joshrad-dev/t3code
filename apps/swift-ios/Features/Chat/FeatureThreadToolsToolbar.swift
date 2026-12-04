import SwiftUI

struct FeatureThreadToolsToolbar: ToolbarContent {
    let changedFileCount: Int
    let isCompact: Bool
    let open: (FeatureThreadToolSurface) -> Void

    var body: some ToolbarContent {
        ToolbarItemGroup(placement: .navigationBarTrailing) {
            if !isCompact {
                Button {
                    open(.files)
                } label: {
                    Image(systemName: "folder")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(T3Colors.textSecondary)
                        .frame(minWidth: 34, minHeight: 34)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Files")
                .accessibilityIdentifier("thread-toolbar-files")
            }

            Button {
                open(.review)
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.triangle.branch")
                        .font(.system(size: 14, weight: .medium))
                    if changedFileCount > 0 {
                        Text("\(changedFileCount)")
                            .font(.caption2.weight(.semibold).monospacedDigit())
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(T3Colors.accent.opacity(0.16), in: Capsule())
                            .foregroundStyle(T3Colors.accent)
                    }
                }
                .foregroundStyle(changedFileCount > 0 ? T3Colors.textPrimary : T3Colors.textSecondary)
                .frame(minWidth: 34, minHeight: 34)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .contextMenu {
                Button {
                    open(.review)
                } label: {
                    Label("Review changes", systemImage: "doc.text.magnifyingglass")
                }
                Button {
                    open(.sourceControl(.git))
                } label: {
                    Label("Source control", systemImage: "arrow.triangle.branch")
                }
            }
            .accessibilityLabel(
                changedFileCount > 0
                    ? "Review changes, \(changedFileCount) files"
                    : "Review changes"
            )
            .accessibilityHint("Opens review changes. Press and hold for source control.")
            .accessibilityIdentifier("thread-toolbar-review")

            if !isCompact {
                Button {
                    open(.terminal(nil))
                } label: {
                    Image(systemName: "terminal")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(T3Colors.textSecondary)
                        .frame(minWidth: 34, minHeight: 34)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Terminal")
                .accessibilityIdentifier("thread-toolbar-terminal")
            }
        }
    }
}
