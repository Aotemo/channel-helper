import SwiftUI

struct SyncDryRunPreviewView: View {
    let result: SyncDryRunResult
    let onDismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label("试运行预览：\(result.summaryText)", systemImage: "eye")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(result.deletedCount > 0 ? .orange : .primary)
                Spacer()
                Button {
                    onDismiss()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
            }

            if result.items.isEmpty {
                Text("两端目录内容一致，无需同步任何文件。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        ForEach(result.items.prefix(120)) { item in
                            HStack(spacing: 6) {
                                Text(item.action.symbol)
                                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                                    .foregroundStyle(color(for: item.action))
                                    .frame(width: 12, alignment: .center)

                                Text(item.directionLabel)
                                    .font(.system(size: 9))
                                    .padding(.horizontal, 4)
                                    .padding(.vertical, 1)
                                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 3))
                                    .foregroundStyle(.secondary)

                                Text(item.path)
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(item.action == .deleted ? .red : .primary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        if result.items.count > 120 {
                            Text("... 其余 \(result.items.count - 120) 项已省略")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .frame(maxHeight: 120)
            }
        }
        .padding(8)
        .background(.black.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
    }

    private func color(for action: SyncDryRunItem.Action) -> Color {
        switch action {
        case .added:
            return .green
        case .updated:
            return .blue
        case .deleted:
            return .red
        case .directory:
            return .secondary
        }
    }
}
