import SwiftUI
import UIKit

/// The composer's growing text field. It is a `UITextView` so the system Paste
/// (edit menu or hardware keyboard) also accepts a copied image such as a
/// screenshot: SwiftUI text fields only paste text before iOS 27.
struct ComposerTextView: UIViewRepresentable {
    @Binding var text: String
    let maxLines: Int
    let tint: Color
    let onPasteImages: ([UIImage]) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(text: $text)
    }

    func makeUIView(context: Context) -> ImagePastingTextView {
        let view = ImagePastingTextView()
        view.delegate = context.coordinator
        view.font = .preferredFont(forTextStyle: .body)
        view.adjustsFontForContentSizeCategory = true
        view.textColor = .label
        view.backgroundColor = .clear
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.isScrollEnabled = false
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.text = text
        return view
    }

    func updateUIView(_ view: ImagePastingTextView, context: Context) {
        context.coordinator.text = $text
        view.onPasteImages = onPasteImages
        view.tintColor = UIColor(tint)
        // Never overwrite text mid-composition (dictation, CJK input).
        if view.text != text, view.markedTextRange == nil {
            view.text = text
        }
    }

    /// Grows with the text up to `maxLines` (and never past the proposed
    /// height), then the text view scrolls inside. Pure measurement: SwiftUI
    /// also calls this for probes (e.g. infinite width), so it must not touch
    /// the view; scrolling is decided from the real bounds in `layoutSubviews`.
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: ImagePastingTextView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, width > 0 else { return nil }
        let lineHeight = uiView.font?.lineHeight ?? 22
        let contentHeight = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
        var height = min(contentHeight, ceil(lineHeight * CGFloat(maxLines)))
        if let proposedHeight = proposal.height, proposedHeight.isFinite {
            height = min(height, proposedHeight)
        }
        return CGSize(width: width, height: max(height, lineHeight))
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var text: Binding<String>

        init(text: Binding<String>) {
            self.text = text
        }

        func textViewDidChange(_ textView: UITextView) {
            text.wrappedValue = textView.text
            textView.invalidateIntrinsicContentSize()
        }
    }
}

final class ImagePastingTextView: UITextView {
    var onPasteImages: (([UIImage]) -> Void)?

    /// Scroll only when the text is taller than the frame SwiftUI assigned:
    /// with scrolling off, a text view draws all its text past its frame.
    /// `contentSize` is already kept up to date by UIKit, so this costs a
    /// comparison even though it runs on every scroll frame. The 1pt slack
    /// absorbs rounding between the measured and the assigned height.
    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 0 else { return }
        let overflows = contentSize.height > bounds.height + 1
        guard isScrollEnabled != overflows else { return }
        isScrollEnabled = overflows
        if overflows {
            scrollRangeToVisible(selectedRange)
        }
    }

    /// A copied screenshot holds an image and no text. Anything with text keeps
    /// the normal paste. Checking types does not trigger the paste prompt.
    private var pastesImages: Bool {
        let pasteboard = UIPasteboard.general
        return onPasteImages != nil && pasteboard.hasImages && !pasteboard.hasStrings
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(paste(_:)), pastesImages {
            return true
        }
        return super.canPerformAction(action, withSender: sender)
    }

    override func paste(_ sender: Any?) {
        guard pastesImages, let images = UIPasteboard.general.images, !images.isEmpty else {
            super.paste(sender)
            return
        }
        onPasteImages?(images)
    }
}
