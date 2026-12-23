// Lakr233's Inhouse Code, from FlowDown.
// I CAN DO WHAT THE FUCK I WANT.

import UIKit

extension ComposerInputView {
    /// The text view, with a hardware keyboard's return keys: return sends
    /// (or breaks the line, by `ComposerBehavior`), ⌘ return sends, ⌥ return
    /// breaks the line. A pasted image, or a long paste, goes to the
    /// composer instead of the text.
    class TextEditorView: UITextView {
        init() {
            super.init(frame: .zero, textContainer: nil)
        }

        @available(*, unavailable)
        required init?(coder _: NSCoder) {
            fatalError("Use init()")
        }

        override var keyCommands: [UIKeyCommand]? {
            var commands = [
                UIKeyCommand(input: "\r", modifierFlags: .alternate, action: #selector(insertNewLine)),
                UIKeyCommand(input: "\r", modifierFlags: [], action: #selector(returnPressed)),
                UIKeyCommand(input: "\r", modifierFlags: .command, action: #selector(commandReturnPressed)),
            ]
            if text.isEmpty {
                commands.append(UIKeyCommand(input: UIKeyCommand.inputUpArrow, modifierFlags: [], action: #selector(recallLastMessage)))
            }
            return commands
        }

        // UIKit exposes no setNeedsUpdateOfKeyCommands() API on iOS 17.4;
        // keyCommands is queried again when the first responder changes.
        @objc dynamic var onReturnKeyPressed: () -> Void = {}
        @objc dynamic var onCommandReturnKeyPressed: () -> Void = {}
        @objc dynamic var onRecallLastMessage: () -> Void = {}
        @objc dynamic var onImagePasted: (UIImage) -> Void = { _ in }

        override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
            if action == #selector(paste(_:)) {
                // no need to check the pasteboard: reading it asks the user
                return true
            }
            return super.canPerformAction(action, withSender: sender)
        }

        override func paste(_ sender: Any?) {
            if UIPasteboard.general.itemProviders.contains(where: ComposerAttachmentImport.isVideo) {
                var parent: UIView? = superview
                while let view = parent {
                    if let editor = view as? ComposerInputView {
                        editor.delegate?.onComposerInputPasteAsAttachmentTapped()
                        return
                    }
                    parent = view.superview
                }
            }
            if let image = UIPasteboard.general.image {
                onImagePasted(image)
                return
            }
            if ComposerBehavior.pasteLargeTextContentAsFile,
               let text = UIPasteboard.general.string,
               text.count > ComposerBehavior.longPasteThreshold
            {
                var superView: UIView? = self
                while superView != nil, !(superView is ComposerInputView) {
                    superView = superView?.superview
                }
                guard let editor = superView as? ComposerInputView else { return }
                editor.delegate?.onComposerInputPastingLargeTextAsDocument(content: text)
                return
            }
            super.paste(sender)
        }

        @objc dynamic private func insertNewLine() {
            insertText("\n")
        }

        @objc dynamic private func returnPressed() {
            onReturnKeyPressed()
        }

        @objc dynamic private func commandReturnPressed() {
            onCommandReturnKeyPressed()
        }

        @objc dynamic private func recallLastMessage() {
            guard text.isEmpty else { return }
            onRecallLastMessage()
        }
    }
}

extension ComposerInputView: UITextViewDelegate {
    @objc dynamic func textViewDidBeginEditing(_ textView: UITextView) {
        delegate?.onComposerInputBeginEditing()
        updateTextHeight()
        delegate?.onComposerInputTextChanged(text: textView.text)
        switchToRequiredStatus()
    }

    @objc dynamic func textViewDidEndEditing(_ textView: UITextView) {
        clearAttributedText()
        updateTextHeight()
        delegate?.onComposerInputTextChanged(text: textView.text)
        delegate?.onComposerInputEndEditing()
        switchToRequiredStatus()
    }

    @objc dynamic func textViewDidChange(_ textView: UITextView) {
        refreshCommandStyle()
        updatePlaceholderAlpha()
        scheduleTextHeightUpdate()
        updateOverflowState()
        delegate?.onComposerInputTextChanged(text: textView.text)
        switchToRequiredStatus()
    }

    @objc dynamic func textView(
        _ textView: UITextView,
        editMenuForTextIn _: NSRange,
        suggestedActions: [UIMenuElement],
    ) -> UIMenu? {
        let pasteboard = UIPasteboard.general
        let canPasteAttachment = pasteboard.hasStrings

        let actions: [UIAction] = [
            UIAction(title: String(localized: "Insert New Line")) { _ in
                textView.insertText("\n")
            },
            UIAction(
                title: String(localized: "Paste as Attachment"),
                attributes: canPasteAttachment ? [] : [.disabled],
            ) { [weak self] _ in
                self?.delegate?.onComposerInputPasteAsAttachmentTapped()
            },
            UIAction(title: String(localized: "More")) { [weak self] _ in
                self?.delegate?.onComposerInputMoreButtonTapped()
            },
        ]
        return UIMenu(children: suggestedActions + actions)
    }

    @objc dynamic func textView(_ textView: UITextView, shouldChangeTextIn _: NSRange, replacementText text: String) -> Bool {
        if text == "\n", !ComposerBehavior.useConfirmationOnSend {
            textView.resignFirstResponder()
            delegate?.onComposerInputSubmitButtonTapped()
            return false
        }
        return true
    }

    /// Shows or hides the tip with the text, and only when that changed: a roll
    /// animates the label's own alpha, and a layout pass that wrote it again
    /// would cut the animation short.
    @objc dynamic func updatePlaceholderAlpha() {
        setPlaceholderVisible(textView.text.isEmpty)
    }

    @objc dynamic func updateTextHeight() {
        let attrText = textView.attributedText ?? .init()
        let width = textLayoutWidth
        textMeasuredWidth = width
        guard width > 0 || attrText.length == 0 else { return }
        let height = width > 0 ? TextMeasurement.shared.measureSize(of: attrText, usingWidth: width).height : 0
        let decision = ceil(max(height, font.lineHeight))
        if textHeight.value != decision {
            doWithAnimation { self.textHeight.send(decision) } completion: { [weak self] in
                self?.textView.layoutIfNeeded()
                self?.scrollTextToTopIfItFits()
            }
        }
        updateOverflowState()
    }

    func scheduleTextHeightUpdate() {
        guard !isTextHeightUpdateScheduled else { return }
        isTextHeightUpdateScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.isTextHeightUpdateScheduled = false
            self.updateTextHeight()
        }
    }

    @objc dynamic func clearAttributedText() {
        refreshCommandStyle()
    }

    /// 只改属性，不重建 attributedText；保留选区、撤销栈及中文输入法组合文本。
    func refreshCommandStyle() {
        guard !refreshingCommandStyle, textView.markedTextRange == nil else { return }
        refreshingCommandStyle = true
        defer { refreshingCommandStyle = false }
        let font = UIFont.preferredFont(forTextStyle: .body)
        let base: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: UIColor.label]
        let storage = textView.textStorage
        storage.beginEditing()
        storage.setAttributes(base, range: NSRange(location: 0, length: storage.length))
        if let range = commandNameRange?(storage.string), range.location >= 0, range.length > 0,
           NSMaxRange(range) <= storage.length {
            storage.addAttributes(ComposerCommandStyle.attributes(font: font), range: range)
        }
        storage.endEditing()
        textView.typingAttributes = base
    }
}
