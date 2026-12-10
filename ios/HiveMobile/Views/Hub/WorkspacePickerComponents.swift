import SwiftUI
import UIKit

// Building blocks shared by the "New workspace from…" and "Restore
// workspace…" sheets.

/// Fetch state of a picker list.
enum PickerLoadState<Value> {
    case loading
    case loaded(Value)
    case failed(String)

    var value: Value? {
        guard case .loaded(let value) = self else { return nil }
        return value
    }

    var errorMessage: String? {
        guard case .failed(let message) = self else { return nil }
        return message
    }

    var isLoading: Bool {
        guard case .loading = self else { return false }
        return true
    }

    /// State of a GitHub-backed list response, which reports failures in-band.
    init(items: Value, error: String?) {
        if let error {
            self = .failed(error)
        } else {
            self = .loaded(items)
        }
    }
}

extension WorkspaceSourceGlyph {
    /// SF Symbols has no git glyphs; these are the closest Apple symbols.
    var systemImage: String {
        switch self {
        case .pr, .prDraft: "arrow.triangle.pull"
        case .branch: "arrow.triangle.branch"
        case .issue: "smallcircle.filled.circle"
        }
    }

    /// Same palette as the desktop pickers: open PRs and issues green, the rest muted.
    var color: Color {
        switch self {
        case .pr, .issue: WhisperColor.success
        case .prDraft, .branch: WhisperColor.textMuted
        }
    }

    /// Spoken kind, so a draft PR is not told apart by color alone.
    var accessibilityName: String {
        switch self {
        case .pr: "Pull request"
        case .prDraft: "Draft pull request"
        case .branch: "Branch"
        case .issue: "Issue"
        }
    }
}

/// Row of the picker sheets: glyph, optional "#number", title, and a muted
/// detail line. A pending row swaps its glyph for a spinner.
struct WorkspacePickerRow: View {
    let glyph: WorkspaceSourceGlyph
    var prefix: String? = nil
    let title: String
    var detail: String? = nil
    var trailing: String? = nil
    var isPending = false
    var isMuted = false

    var body: some View {
        HStack(spacing: HiveSpacing.md) {
            Group {
                if isPending {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Image(systemName: glyph.systemImage)
                        .font(.subheadline)
                        .foregroundStyle(glyph.color)
                        .accessibilityLabel(glyph.accessibilityName)
                }
            }
            .frame(width: 20)

            VStack(alignment: .leading, spacing: 2) {
                titleText
                    .font(.subheadline)
                    .lineLimit(2)
                if let detail {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(WhisperColor.textMuted)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: HiveSpacing.sm)

            if let trailing {
                Text(trailing)
                    .font(.caption)
                    .foregroundStyle(WhisperColor.textMuted)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private var titleText: Text {
        let label = Text(self.title).foregroundStyle(isMuted ? WhisperColor.textMuted : WhisperColor.text)
        guard let prefix else { return label }
        return Text("\(Text(prefix).foregroundStyle(WhisperColor.textMuted).monospacedDigit()) \(label)")
    }
}

/// Two-line sheet title: the action, then the project it targets.
struct PickerSheetTitle: View {
    let title: String
    let project: Project

    var body: some View {
        VStack(spacing: 0) {
            Text(title)
                .font(.headline)
                .foregroundStyle(WhisperColor.text)
            Text(HubProjectDisplay.name(for: project).plain)
                .font(.caption)
                .foregroundStyle(WhisperColor.textSecondary)
        }
        .lineLimit(1)
        .accessibilityElement(children: .combine)
    }
}

/// Inline error of a picker sheet, pinned above the bottom edge so it stays
/// visible while the list scrolls or the keyboard is up.
struct PickerErrorFooter: View {
    let message: String?

    var body: some View {
        if let message {
            Label(message, systemImage: "exclamationmark.triangle")
                .font(.footnote)
                .foregroundStyle(WhisperColor.danger)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, HiveSpacing.lg)
                .padding(.vertical, HiveSpacing.md)
                .glassCard(cornerRadius: 16)
                .padding(.horizontal, HiveSpacing.lg)
                .padding(.bottom, HiveSpacing.sm)
                .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }
}

/// Error feedback of a picker sheet: an error haptic, plus a VoiceOver
/// announcement since the inline message appears away from the tapped row.
@MainActor
func announcePickerError(_ message: String) {
    Haptics.notify(.error)
    UIAccessibility.post(notification: .announcement, argument: message)
}
