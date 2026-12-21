import SwiftUI
import UIKit

/// The home-screen icons to choose from: the default `AppIcon` and the
/// alternates, all drawn by app/ios/icons/make_icons.py (keep the two lists
/// in step).
struct AppIcon: Identifiable, Hashable {
    /// The asset's suffix after `AppIcon-`; nil for the default.
    let suffix: String?
    let label: String

    var id: String { suffix ?? "" }
    /// What `setAlternateIconName` takes.
    var alternateName: String? { suffix.map { "AppIcon-\($0)" } }
    var preview: String { "IconPreview-\(suffix ?? "Classic")" }

    static let all: [AppIcon] = [
        AppIcon(suffix: nil, label: "Classic"),
        AppIcon(suffix: "Code", label: "Code"),
        AppIcon(suffix: "Desktop", label: "Desktop"),
        AppIcon(suffix: "Monogram", label: "Monogram"),
        AppIcon(suffix: "Prompt", label: "Prompt"),
        AppIcon(suffix: "Remote", label: "Mac + phone"),
        AppIcon(suffix: "ANSI", label: "ANSI art"),
        AppIcon(suffix: "Platinum", label: "Platinum"),
        AppIcon(suffix: "CRT", label: "CRT"),
        AppIcon(suffix: "Face", label: "Face"),
    ]
}

struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var current = UIApplication.shared.alternateIconName
    @State private var error: String?

    var body: some View {
        Form {
            Section("App icon") {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 76), spacing: 16)], spacing: 16) {
                    ForEach(AppIcon.all) { icon in
                        Button { choose(icon) } label: { tile(icon) }
                            .buttonStyle(.plain)
                            .accessibilityLabel(icon.label)
                            .accessibilityAddTraits(icon.alternateName == current ? .isSelected : [])
                    }
                }
                .padding(.vertical, 8)
            }
            if let error {
                Section { Text(error).foregroundStyle(.red) }
            }
        }
        .navigationTitle("Settings")
        .toolbar { Button("Done") { dismiss() } }
    }

    private func tile(_ icon: AppIcon) -> some View {
        let selected = icon.alternateName == current
        return VStack(spacing: 6) {
            Image(icon.preview)
                .resizable()
                .interpolation(.high)
                .frame(width: 64, height: 64)
                .padding(3)
                .overlay(
                    RoundedRectangle(cornerRadius: 17, style: .continuous)
                        .stroke(selected ? Color.accentColor : .clear, lineWidth: 3)
                )
            Text(icon.label)
                .font(.caption2)
                .lineLimit(1)
                .foregroundStyle(selected ? Color.accentColor : .primary)
        }
    }

    private func choose(_ icon: AppIcon) {
        guard icon.alternateName != current, UIApplication.shared.supportsAlternateIcons else { return }
        UIApplication.shared.setAlternateIconName(icon.alternateName) { err in
            Task { @MainActor in
                if let err {
                    error = err.localizedDescription
                } else {
                    error = nil
                    current = icon.alternateName
                }
            }
        }
    }
}
