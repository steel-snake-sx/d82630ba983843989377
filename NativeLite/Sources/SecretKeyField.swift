import SwiftUI
import UIKit

/// Standard masked key/token/cookie field with an eye toggle (show/hide) and a copy button.
/// Keeps long secrets truncated cleanly so form layouts never break.
struct SecretKeyField: View {
    let placeholder: String
    @Binding var text: String
    var savedValue: String = ""

    @State private var isRevealed = false
    @State private var copied = false

    private var copyableValue: String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? savedValue : trimmed
    }

    var body: some View {
        HStack(spacing: 8) {
            Group {
                if isRevealed {
                    TextField(placeholder, text: $text)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } else {
                    SecureField(placeholder, text: $text)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
            }
            .lineLimit(1)
            .truncationMode(.middle)

            Button {
                isRevealed.toggle()
            } label: {
                Image(systemName: isRevealed ? "eye.slash" : "eye")
                    .foregroundStyle(.secondary)
                    .frame(width: 28, height: 28)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(isRevealed ? "Скрыть значение" : "Показать значение")

            if !copyableValue.isEmpty {
                Button {
                    UIPasteboard.general.string = copyableValue
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                        copied = false
                    }
                } label: {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        .foregroundStyle(copied ? .green : .secondary)
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Скопировать")
            }
        }
    }
}

/// Displays an already-saved secret from Keychain masked by dots with an eye toggle and copy button.
struct SavedSecretPreview: View {
    let label: String
    let value: String

    @State private var isRevealed = false
    @State private var copied = false

    var body: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(label)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(isRevealed ? value : String(repeating: "•", count: min(max(value.count, 8), 20)))
                    .font(.subheadline.monospaced())
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 8)
            Button {
                isRevealed.toggle()
            } label: {
                Image(systemName: isRevealed ? "eye.slash" : "eye")
                    .foregroundStyle(.secondary)
                    .frame(width: 28, height: 28)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(isRevealed ? "Скрыть сохранённый ключ" : "Показать сохранённый ключ")

            Button {
                UIPasteboard.general.string = value
                copied = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    copied = false
                }
            } label: {
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    .foregroundStyle(copied ? .green : .secondary)
                    .frame(width: 28, height: 28)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Скопировать сохранённый ключ")
        }
    }
}
