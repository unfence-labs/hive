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
        // Scrolling always stays on: SwiftUI sizes the view (see
        // `sizeThatFits`), and past the height cap the text view scrolls and
        // keeps the caret visible by itself, like any UIKit text view.
        view.isScrollEnabled = true
        view.contentInsetAdjustmentBehavior = .never
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.text = text
        return view
    }

    func updateUIView(_ view: ImagePastingTextView, context: Context) {
        context.coordinator.text = $text
        view.onPasteImages = onPasteImages
        view.tintColor = UIColor(tint)
        // The delegate keeps `text` in sync while typing, so a difference here
        // is an external change: send cleared it or autocomplete replaced it.
        guard view.text != text else { return }
        // Finish any composition (dictation, CJK input) first, or committing
        // it later would bring the replaced text back into the binding.
        view.unmarkText()
        view.text = text
        view.scrollRangeToVisible(view.selectedRange)
    }

    /// Grows with the text up to `maxLines` (and never past the proposed
    /// height), then the text view scrolls inside. Pure measurement: SwiftUI
    /// also calls this for probes (e.g. infinite width).
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: ImagePastingTextView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, width > 0, let font = uiView.font else { return nil }
        let contentHeight = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
        let height = min(contentHeight, ceil(font.lineHeight * CGFloat(maxLines)), proposal.height ?? .infinity)
        return CGSize(width: width, height: max(height, ceil(font.lineHeight)))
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

    /// While the field grows, a new line first scrolls the text up by a line
    /// (the caret is briefly below the old frame), then the frame grows in the
    /// same layout pass. Once everything fits, pin the text back to the top so
    /// no line stays hidden. A comparison per pass, no measuring.
    override func layoutSubviews() {
        super.layoutSubviews()
        if contentSize.height <= bounds.height, contentOffset != .zero {
            contentOffset = .zero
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
