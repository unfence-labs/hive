import PhotosUI
import SwiftUI

struct ChatInputBar: View {
    @Binding var draft: String
    let draftAttachments: [ImageAttachment]
    let isBusy: Bool
    @Binding var planModeEnabled: Bool
    @Binding var thinkingLevel: ThinkingLevel
    @Binding var fastModeEnabled: Bool
    @Binding var outputStyle: OutputStyle
    let isOutputStyleLocked: Bool
    let models: [ModelCatalogEntry]
    let groupedModels: [ModelProviderGroup]
    let selectedModelId: String
    let defaultModelId: String
    let lockedProvider: String?
    let capabilities: ProviderCapabilities?
    let onModelSelect: (String) -> Void
    let contextUsage: ContextUsageData
    let onDraftAttachmentsChange: ([ImageAttachment]) -> Void
    let onSend: ([ImageAttachment]) -> Void
    var onStop: (() -> Void)?

    @AppStorage("hiveAccent") private var accentId = AccentOption.defaultId
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var attachedImages: [AttachedImage] = []
    @State private var selectedItems: [PhotosPickerItem] = []
    @State private var showAttachmentError = false
    @State private var showModelMenu = false
    @State private var showEffortMenu = false
    @State private var showOptionsMenu = false

    private var hiveAccent: Color {
        AccentOption(rawValue: accentId)?.color ?? AccentOption.violet.color
    }

    var body: some View {
        VStack(spacing: 0) {
            // MARK: - Control Bar
            controlBar

            // MARK: - Attachment Chips
            if !attachedImages.isEmpty {
                attachmentChipTray
            }

            if showAttachmentError {
                attachmentErrorBanner
            }

            Divider()
                .overlay(WhisperColor.separator)

            // MARK: - Compose Area
            composeArea
            if let unavailableReason {
                Text(unavailableReason)
                    .font(.caption2)
                    .foregroundStyle(WhisperColor.textMuted)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 8)
            }
        }
        .glassCard(cornerRadius: 20)
        .overlay(planModeOverlay)
        .onAppear {
            restoreAttachedImages(from: draftAttachments)
        }
        .onChange(of: selectedItems) {
            loadImages(from: selectedItems)
        }
        .onChange(of: draftAttachments) {
            restoreAttachedImages(from: draftAttachments)
        }
    }

    // MARK: - Control Bar

    private var selectedModelLabel: String {
        models.first { $0.id == selectedModelId }?.label ?? "Model"
    }

    private var unavailableReason: String? {
        models.first { $0.id == selectedModelId }?.unavailableReason
    }


    /// When a session is locked to a provider, only that provider's models are
    /// selectable, so show just those rather than greying the rest out.
    private var selectableModelGroups: [ModelProviderGroup] {
        guard let lockedProvider else { return groupedModels }
        return groupedModels.filter { $0.provider == lockedProvider }
    }

    private var lockedProviderLabel: String? {
        guard lockedProvider != nil else { return nil }
        return selectableModelGroups.first?.providerLabel
    }

    private var thinkingLevels: [ThinkingLevel] { capabilities?.thinkingLevels ?? [] }
    private var supportsThinking: Bool { !thinkingLevels.isEmpty }
    private var outputStyles: [OutputStyle] { capabilities?.outputStyles ?? [] }
    private var effectiveOutputStyle: OutputStyle? { outputStyle.resolved(in: outputStyles) }
    private var supportsPlanMode: Bool { capabilities?.planMode ?? true }
    /// Fast mode is gated per-model, not by provider capabilities.
    private var supportsFastMode: Bool {
        models.first { $0.id == selectedModelId }?.supportsFastMode ?? false
    }

    private var selectedProvider: String? {
        models.first { $0.id == selectedModelId }?.provider
    }

    /// Whether any model of the selected provider supports fast mode; gates the Fast row.
    private var providerHasFastMode: Bool {
        guard let selectedProvider else { return false }
        return models.contains { $0.provider == selectedProvider && $0.supportsFastMode == true }
    }

    private var isOptionsMenuActive: Bool {
        if let effectiveOutputStyle, effectiveOutputStyle != .default { return true }
        return supportsFastMode && fastModeEnabled
    }

    /// Clamp the bound `thinkingLevel` to a value the current provider supports;
    /// prefer the user's current selection, else `.high`, else the provider's first level.
    private var effectiveThinkingLevel: ThinkingLevel {
        guard !thinkingLevels.isEmpty else { return thinkingLevel }
        if thinkingLevels.contains(thinkingLevel) { return thinkingLevel }
        if thinkingLevels.contains(.high) { return .high }
        return thinkingLevels[0]
    }

    private var controlBar: some View {
        HStack(spacing: 8) {
            Button {
                showModelMenu = true
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "sparkles")
                    Text(selectedModelLabel)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8))
                }
                .font(.caption)
                .foregroundStyle(WhisperColor.textSecondary)
                .fixedSize()
            }
            .frame(minHeight: 44)
            .popover(isPresented: $showModelMenu, attachmentAnchor: .rect(.bounds), arrowEdge: .bottom) {
                ModelMenu(
                    groups: selectableModelGroups,
                    selectedModelId: selectedModelId,
                    accent: hiveAccent,
                    lockedProviderLabel: lockedProviderLabel
                ) { id in
                    Haptics.selection()
                    onModelSelect(id)
                    showModelMenu = false
                }
                .presentationCompactAdaptation(.popover)
            }

            if supportsThinking {
                ControlMenuButton(systemImage: "brain", label: effectiveThinkingLevel.label, highlightColor: hiveAccent) {
                    showEffortMenu = true
                }
                .popover(isPresented: $showEffortMenu, attachmentAnchor: .rect(.bounds), arrowEdge: .bottom) {
                    SelectionMenu(
                        options: Array(thinkingLevels.reversed()),
                        selectedOption: effectiveThinkingLevel,
                        accent: hiveAccent,
                        label: \ThinkingLevel.label
                    ) { level in
                        Haptics.selection()
                        thinkingLevel = level
                        showEffortMenu = false
                    }
                    .presentationCompactAdaptation(.popover)
                }
            }
            if supportsPlanMode {
                ModeToggle(systemImage: "doc.text", label: "Plan", isActive: $planModeEnabled, highlightColor: hiveAccent)
            }
            if effectiveOutputStyle != nil || providerHasFastMode {
                optionsMenu
            }

            Spacer()

            ContextRingView(usage: contextUsage)
        }
        .padding(.horizontal, 16)
    }

    /// Compact popover grouping the output style picker and the fast mode toggle.
    private var optionsMenu: some View {
        Button {
            Haptics.selection()
            showOptionsMenu = true
        } label: {
            Image(systemName: "slider.horizontal.3")
                .font(.caption)
                .foregroundStyle(isOptionsMenuActive ? hiveAccent : WhisperColor.textSecondary)
                .frame(width: 28, height: 28)
                .background(
                    Capsule().fill(isOptionsMenuActive ? hiveAccent.opacity(0.15) : .clear)
                )
                .overlay(
                    Capsule().stroke(
                        isOptionsMenuActive ? hiveAccent.opacity(0.3) : .clear,
                        lineWidth: 0.5
                    )
                )
                .frame(width: 44, height: 44, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("More options")
        .accessibilityValue(isOptionsMenuActive ? "Active" : "Inactive")
        .popover(isPresented: $showOptionsMenu, attachmentAnchor: .rect(.bounds), arrowEdge: .bottom) {
            ComposerOptionsPopover(
                outputStyles: outputStyles,
                outputStyle: $outputStyle,
                selectedOutputStyle: effectiveOutputStyle,
                isOutputStyleLocked: isOutputStyleLocked,
                showsFastMode: providerHasFastMode,
                supportsFastMode: supportsFastMode,
                fastModeEnabled: $fastModeEnabled,
                accent: hiveAccent
            ) {
                showOptionsMenu = false
            }
            .presentationCompactAdaptation(.popover)
        }
    }

    // MARK: - Attachment Chip Tray

    private var attachmentChipTray: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(attachedImages) { item in
                    AttachmentChip(source: item.attachment?.dataUrl, pending: item.attachment == nil) {
                        animateAttachment {
                            attachedImages.removeAll { $0.id == item.id }
                        }
                        onDraftAttachmentsChange(attachedImages.compactMap(\.attachment))
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 4)
        }
        .scrollIndicators(.hidden)
        .transition(.move(edge: .top).combined(with: .opacity))
    }

    private var attachmentErrorBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(WhisperColor.warning)
            Text("Image could not be attached.")
                .foregroundStyle(WhisperColor.textSecondary)
            Spacer()
            Button {
                withAnimation(.spring(duration: 0.25)) {
                    showAttachmentError = false
                }
            } label: {
                Image(systemName: "xmark")
                    .foregroundStyle(WhisperColor.textMuted)
                    .frame(width: 44, height: 32)
            }
            .accessibilityLabel("Dismiss")
        }
        .font(.caption)
        .padding(.horizontal, 16)
        .padding(.vertical, 4)
        .transition(.move(edge: .top).combined(with: .opacity))
    }

    // MARK: - Compose Area

    private var composeArea: some View {
        HStack(alignment: .bottom, spacing: 8) {
            PhotosPicker(
                selection: $selectedItems,
                maxSelectionCount: 5,
                matching: .images
            ) {
                Image(systemName: "plus")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(WhisperColor.textSecondary)
                    .frame(width: 44, height: 44)
            }
            .accessibilityLabel("Attach image")

            ComposerTextView(text: $draft, maxLines: 10, tint: hiveAccent, onPasteImages: attachPastedImages)
                .overlay(alignment: .topLeading) {
                    if draft.isEmpty {
                        Text("Message")
                            .foregroundStyle(Color(uiColor: .placeholderText))
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)

            Button {
                handleSend()
            } label: {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.system(size: 28))
                    .foregroundStyle(canSend ? WhisperColor.text : WhisperColor.textMuted)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .disabled(!canSend)
            .accessibilityLabel("Send message")
            .accessibilityHint(unavailableReason ?? "")

            if isBusy {
                Button {
                    Haptics.impact(.light)
                    onStop?()
                } label: {
                    Image(systemName: "stop.circle.fill")
                        .font(.system(size: 28))
                        .foregroundStyle(.red)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Stop response")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    // MARK: - Plan Mode Overlay

    @ViewBuilder
    private var planModeOverlay: some View {
        if planModeEnabled {
            RoundedRectangle(cornerRadius: 20)
                .strokeBorder(
                    hiveAccent.opacity(0.5),
                    style: StrokeStyle(lineWidth: 1, dash: [5, 4])
                )
        }
    }

    // MARK: - Logic

    private var canSend: Bool {
        let hasPending = attachedImages.contains { $0.attachment == nil }
        let hasContent = !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachedImages.isEmpty
        return hasContent && !hasPending && !isBusy && unavailableReason == nil
    }

    private func animateAttachment(_ body: () -> Void) {
        if reduceMotion { body() } else { withAnimation(.spring(duration: 0.25), body) }
    }

    private func handleSend() {
        guard canSend else { return }
        Haptics.impact(.light)
        let imageAttachments = attachedImages.compactMap(\.attachment)
        attachedImages = []
        onDraftAttachmentsChange([])
        onSend(imageAttachments)
    }

    private func loadImages(from items: [PhotosPickerItem]) {
        guard !items.isEmpty else { return }
        selectedItems = []
        showAttachmentError = false
        for item in items {
            let pending = AttachedImage(attachment: nil)
            animateAttachment {
                attachedImages.append(pending)
            }
            item.loadTransferable(type: Data.self) { result in
                DispatchQueue.main.async {
                    guard let index = attachedImages.firstIndex(where: { $0.id == pending.id }) else { return }
                    if case .success(let data) = result, let data,
                       let uiImage = UIImage(data: data),
                       let attachment = ImageAttachment.makeFromDraftImage(uiImage) {
                        if isAttached(attachment, excluding: pending.id) {
                            animateAttachment {
                                attachedImages.removeAll { $0.id == pending.id }
                            }
                        } else {
                            attachedImages[index].attachment = attachment
                            onDraftAttachmentsChange(attachedImages.compactMap(\.attachment))
                        }
                    } else {
                        animateAttachment {
                            attachedImages.remove(at: index)
                            showAttachmentError = true
                        }
                    }
                }
            }
        }
    }

    /// A pasted image is already in memory, so it is attached at once without
    /// the picker's pending chip.
    private func attachPastedImages(_ images: [UIImage]) {
        showAttachmentError = false
        var attachedAny = false
        for image in images {
            guard let attachment = ImageAttachment.makeFromDraftImage(image) else {
                animateAttachment { showAttachmentError = true }
                continue
            }
            guard !isAttached(attachment, excluding: nil) else { continue }
            animateAttachment {
                attachedImages.append(AttachedImage(attachment: attachment))
            }
            attachedAny = true
        }
        if attachedAny {
            Haptics.impact(.light)
            onDraftAttachmentsChange(attachedImages.compactMap(\.attachment))
        }
    }

    private func isAttached(_ attachment: ImageAttachment, excluding id: UUID?) -> Bool {
        attachedImages.contains { $0.id != id && $0.attachment?.dataUrl == attachment.dataUrl }
    }

    private func restoreAttachedImages(from attachments: [ImageAttachment]) {
        let normalized = attachments.map(\.dataUrl)
        let current = attachedImages.compactMap { $0.attachment?.dataUrl }
        guard normalized != current else { return }

        let restored: [AttachedImage] = attachments.compactMap { attachment in
            guard attachment.hasDecodableImagePayload else { return nil }
            return AttachedImage(attachment: attachment)
        }
        attachedImages = restored + attachedImages.filter { $0.attachment == nil }
        if restored.count != attachments.count {
            onDraftAttachmentsChange(attachedImages.compactMap(\.attachment))
        }
    }
}

// MARK: - Internal Models

private struct AttachedImage: Identifiable {
    let id = UUID()
    var attachment: ImageAttachment?
}

// MARK: - Mode Toggle

private struct ModelMenu: View {
    let groups: [ModelProviderGroup]
    let selectedModelId: String
    let accent: Color
    var lockedProviderLabel: String? = nil
    let onSelect: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            ForEach(Array(groups.enumerated()), id: \.element.id) { index, group in
                if index > 0 {
                    Divider().padding(.vertical, 5)
                }
                Text(group.providerLabel)
                    .font(.caption2)
                    .foregroundStyle(WhisperColor.textMuted)
                    .padding(.horizontal, 14)
                    .padding(.top, index == 0 ? 12 : 0)
                    .padding(.bottom, 3)
                ForEach(group.models) { model in
                    Button {
                        onSelect(model.id)
                    } label: {
                        PopoverCheckRow(
                            label: model.label,
                            isSelected: model.id == selectedModelId,
                            accent: accent
                        )
                    }
                    .buttonStyle(.plain)
                    .disabled(model.unavailableReason != nil)
                    .opacity(model.unavailableReason == nil ? 1 : 0.4)
                    if let reason = model.unavailableReason {
                        Text(reason)
                            .font(.caption2)
                            .foregroundStyle(WhisperColor.textMuted)
                            .padding(.horizontal, 14)
                    }
                }
            }
            if let lockedProviderLabel {
                Divider().padding(.vertical, 5)
                Text("This conversation continues with \(lockedProviderLabel).")
                    .font(.caption2)
                    .foregroundStyle(WhisperColor.textMuted)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 8)
            }
        }
        .padding(.vertical, 5)
        .frame(width: 234)
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct SelectionMenu<Option: Hashable>: View {
    let options: [Option]
    let selectedOption: Option
    let accent: Color
    let label: KeyPath<Option, String>
    let onSelect: (Option) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            ForEach(options, id: \.self) { option in
                Button {
                    onSelect(option)
                } label: {
                    PopoverCheckRow(
                        label: option[keyPath: label],
                        isSelected: option == selectedOption,
                        accent: accent
                    )
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.vertical, 5)
        .frame(width: 180)
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct ComposerOptionsPopover: View {
    private enum Page: Equatable {
        case options
        case outputStyles
    }

    let outputStyles: [OutputStyle]
    @Binding var outputStyle: OutputStyle
    let selectedOutputStyle: OutputStyle?
    let isOutputStyleLocked: Bool
    let showsFastMode: Bool
    let supportsFastMode: Bool
    @Binding var fastModeEnabled: Bool
    let accent: Color
    let onDismiss: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var page = Page.options

    var body: some View {
        ZStack(alignment: .topLeading) {
            switch page {
            case .options:
                optionsPage
                    .transition(
                        .asymmetric(
                            insertion: .move(edge: .leading).combined(with: .opacity),
                            removal: .move(edge: .leading).combined(with: .opacity)
                        )
                    )
            case .outputStyles:
                outputStylesPage
                    .transition(
                        .asymmetric(
                            insertion: .move(edge: .trailing).combined(with: .opacity),
                            removal: .move(edge: .trailing).combined(with: .opacity)
                        )
                    )
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: page)
        .frame(width: 234)
        .fixedSize(horizontal: false, vertical: true)
        .clipped()
        .onDisappear {
            page = .options
        }
    }

    private var optionsPage: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text("Options")
                .font(.caption2)
                .foregroundStyle(WhisperColor.textMuted)
                .padding(.horizontal, 14)
                .padding(.top, 12)
                .padding(.bottom, 3)

            if let selectedOutputStyle {
                Button {
                    page = .outputStyles
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "bubble.left")
                            .foregroundStyle(WhisperColor.textSecondary)
                            .frame(width: 15)

                        Text("Output")
                            .foregroundStyle(WhisperColor.text)

                        Spacer(minLength: 8)

                        Text(selectedOutputStyle.label)
                            .foregroundStyle(WhisperColor.textMuted)
                            .lineLimit(1)

                        Image(systemName: isOutputStyleLocked ? "lock.fill" : "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(WhisperColor.textMuted)
                            .frame(width: 12)
                    }
                    .font(.subheadline)
                    .padding(.horizontal, 14)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isOutputStyleLocked)
                .opacity(isOutputStyleLocked ? 0.55 : 1)
                .accessibilityLabel(
                    isOutputStyleLocked
                        ? "Output, \(selectedOutputStyle.label), locked"
                        : "Output, \(selectedOutputStyle.label)"
                )
                .accessibilityHint(
                    isOutputStyleLocked
                        ? "Output style is fixed after the first message."
                        : "Shows output styles."
                )
            }

            if selectedOutputStyle != nil && showsFastMode {
                Divider()
                    .overlay(WhisperColor.hubSeparator)
                    .padding(.leading, 37)
            }

            if showsFastMode {
                Button {
                    Haptics.selection()
                    fastModeEnabled.toggle()
                    onDismiss()
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "bolt.fill")
                            .foregroundStyle(WhisperColor.textSecondary)
                            .frame(width: 15)

                        Text("Fast mode")
                            .foregroundStyle(WhisperColor.text)

                        Spacer(minLength: 8)

                        if supportsFastMode {
                            Image(systemName: "checkmark")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(accent)
                                .opacity(fastModeEnabled ? 1 : 0)
                                .frame(width: 15)
                        } else {
                            Text("Unavailable")
                                .font(.caption)
                                .foregroundStyle(WhisperColor.textMuted)
                        }
                    }
                    .font(.subheadline)
                    .padding(.horizontal, 14)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!supportsFastMode)
                .opacity(supportsFastMode ? 1 : 0.55)
                .accessibilityLabel("Fast mode")
                .accessibilityValue(supportsFastMode ? (fastModeEnabled ? "On" : "Off") : "Unavailable")
                .accessibilityHint(supportsFastMode ? "Toggles Fast mode." : "Not available for this model.")
            }
        }
        .padding(.bottom, 5)
    }

    private var outputStylesPage: some View {
        VStack(alignment: .leading, spacing: 1) {
            Button {
                page = .options
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "chevron.left")
                        .font(.caption2.weight(.semibold))
                    Text("Options")
                }
                .font(.caption)
                .foregroundStyle(WhisperColor.textSecondary)
                .padding(.horizontal, 14)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Back to options")

            Divider()
                .overlay(WhisperColor.hubSeparator)

            ForEach(outputStyles, id: \.self) { style in
                Button {
                    Haptics.selection()
                    outputStyle = style
                    onDismiss()
                } label: {
                    PopoverCheckRow(
                        label: style.label,
                        isSelected: style == selectedOutputStyle,
                        accent: accent
                    )
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.bottom, 5)
    }
}

private struct PopoverCheckRow: View {
    let label: String
    let isSelected: Bool
    let accent: Color

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "checkmark")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(accent)
                .opacity(isSelected ? 1 : 0)
                .frame(width: 15)

            Text(label)
                .foregroundStyle(WhisperColor.text)

            Spacer(minLength: 8)
        }
        .font(.subheadline)
        .padding(.horizontal, 14)
        .frame(minHeight: 44)
        .contentShape(Rectangle())
        .accessibilityLabel(label)
        .accessibilityValue(isSelected ? "Selected" : "")
    }
}

private struct ModeToggle: View {
    let systemImage: String
    let label: String
    @Binding var isActive: Bool
    var highlightColor: Color = .white

    var body: some View {
        Button {
            Haptics.selection()
            isActive.toggle()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: systemImage)
                Text(label)
            }
            .font(.caption)
            .foregroundStyle(isActive ? highlightColor : WhisperColor.textSecondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(
                Capsule().fill(isActive ? highlightColor.opacity(0.15) : .clear)
            )
            .overlay(
                Capsule().stroke(isActive ? highlightColor.opacity(0.3) : .clear, lineWidth: 0.5)
            )
        }
        .frame(minHeight: 44)
    }
}

// MARK: - Control Menu Button

private struct ControlMenuButton: View {
    let systemImage: String
    let label: String
    var highlightColor: Color = .white
    let action: () -> Void

    var body: some View {
        Button {
            Haptics.selection()
            action()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: systemImage)
                Text(label)
                    .lineLimit(1)
            }
            .font(.caption)
            .foregroundStyle(highlightColor)
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(
                Capsule().fill(highlightColor.opacity(0.15))
            )
            .overlay(
                Capsule().stroke(highlightColor.opacity(0.3), lineWidth: 0.5)
            )
        }
        .frame(minHeight: 44)
    }
}

// MARK: - Attachment Chip

private struct AttachmentChip: View {
    private static let size = CGSize(width: 52, height: 52)

    let source: String?
    let pending: Bool
    let onRemove: () -> Void

    var body: some View {
        ZStack(alignment: .topTrailing) {
            ChatImageTile(
                source: source,
                pending: pending,
                size: Self.size,
                cornerRadius: 8
            )

            Button {
                onRemove()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 18))
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, .black.opacity(0.55))
            }
            .accessibilityLabel("Remove image")
            .offset(x: 4, y: -4)
        }
    }
}

// MARK: - UIImage Resizing

private extension UIImage {
    func constrainedTo(maxDimension: CGFloat) -> UIImage {
        let longest = max(size.width, size.height)
        guard longest > maxDimension else { return self }
        let scale = maxDimension / longest
        let newSize = CGSize(width: size.width * scale, height: size.height * scale)
        let renderer = UIGraphicsImageRenderer(size: newSize)
        return renderer.image { _ in draw(in: CGRect(origin: .zero, size: newSize)) }
    }
}

private extension ImageAttachment {
    static func makeFromDraftImage(_ image: UIImage) -> ImageAttachment? {
        let resized = image.constrainedTo(maxDimension: 1536)
        guard let data = resized.jpegData(compressionQuality: 0.7) else { return nil }
        return .init(
            name: "image.jpg",
            mediaType: "image/jpeg",
            dataUrl: "data:image/jpeg;base64,\(data.base64EncodedString())"
        )
    }

    var hasDecodableImagePayload: Bool {
        let payload: String
        if let commaIndex = dataUrl.firstIndex(of: ",") {
            payload = String(dataUrl[dataUrl.index(after: commaIndex)...])
        } else {
            payload = dataUrl
        }
        return Data(base64Encoded: payload) != nil
    }
}

// MARK: - Preview

#Preview {
    let sampleModels: [ModelCatalogEntry] = [
        .init(id: "claude:opus-4-7", label: "Opus 4.7", provider: "claude", providerLabel: "Claude Code",
              unavailableReason: nil,
              isDefault: true,
              capabilities: .init(thinkingLevels: [.low, .medium, .high, .xhigh, .max], outputStyles: [.default, .proactive, .concise, .explanatory, .learning], planMode: true, blockingTools: true, completions: true, goals: false),
              contextWindow: 1_000_000, supportsFastMode: true),
        .init(id: "claude:sonnet-4-6", label: "Sonnet 4.6", provider: "claude", providerLabel: "Claude Code",
              unavailableReason: nil,
              isDefault: nil,
              capabilities: .init(thinkingLevels: [.low, .medium, .high, .xhigh, .max], outputStyles: [.default, .proactive, .concise, .explanatory, .learning], planMode: true, blockingTools: true, completions: true, goals: false),
              contextWindow: 1_000_000, supportsFastMode: nil),
    ]
    let grouped = [ModelProviderGroup(provider: "claude", providerLabel: "Claude Code", models: sampleModels)]

    VStack {
        Spacer()
        ChatInputBar(
            draft: .constant("Hello"),
            draftAttachments: [],
            isBusy: false,
            planModeEnabled: .constant(false),
            thinkingLevel: .constant(.high),
            fastModeEnabled: .constant(false),
            outputStyle: .constant(.default),
            isOutputStyleLocked: false,
            models: sampleModels,
            groupedModels: grouped,
            selectedModelId: "claude:opus-4-7",
            defaultModelId: "claude:opus-4-7",
            lockedProvider: nil,
            capabilities: .init(thinkingLevels: [.low, .medium, .high, .xhigh, .max], outputStyles: [.default, .proactive, .concise, .explanatory, .learning], planMode: true, blockingTools: true, completions: true, goals: false),
            onModelSelect: { _ in },
            contextUsage: ContextUsageData(inputTokens: 62_000, contextWindow: 200_000),
            onDraftAttachmentsChange: { _ in },
            onSend: { _ in }
        )
        ChatInputBar(
            draft: .constant(""),
            draftAttachments: [],
            isBusy: true,
            planModeEnabled: .constant(true),
            thinkingLevel: .constant(.low),
            fastModeEnabled: .constant(true),
            outputStyle: .constant(.explanatory),
            isOutputStyleLocked: true,
            models: sampleModels,
            groupedModels: grouped,
            selectedModelId: "claude:sonnet-4-6",
            defaultModelId: "claude:opus-4-7",
            lockedProvider: "claude",
            capabilities: .init(thinkingLevels: [.low, .medium, .high, .xhigh, .max], outputStyles: [.default, .proactive, .concise, .explanatory, .learning], planMode: true, blockingTools: true, completions: true, goals: false),
            onModelSelect: { _ in },
            contextUsage: ContextUsageData(inputTokens: 170_000, contextWindow: 200_000),
            onDraftAttachmentsChange: { _ in },
            onSend: { _ in },
            onStop: {}
        )
    }
    .padding()
    .preferredColorScheme(.dark)
}
