#if DEBUG || SIDELOAD
    import SwiftUI
    import UIKit

    struct EditableValueRow: View {
        let title: String
        let value: String
        var isSecret = false
        var keyboard = UIKeyboardType.default
        let save: (String) -> Void

        @State private var isEditing = false

        var body: some View {
            Button {
                isEditing = true
            } label: {
                LabeledContentCompat {
                    if value.isEmpty {
                        Text("Required")
                    } else {
                        Text(verbatim: isSecret ? String(repeating: "•", count: min(value.count, 3)) : value)
                    }
                } label: {
                    Text(verbatim: title)
                }
            }
            .foregroundStyle(.primary)
            .valueAlert(title, value: value, keyboard: keyboard, isPresented: $isEditing, save: save)
        }
    }

    extension View {
        func valueAlert(
            _ title: String,
            value: String = "",
            keyboard: UIKeyboardType = .default,
            isPresented: Binding<Bool>,
            save: @escaping (String) -> Void
        ) -> some View {
            modifier(ValueAlertModifier(title: title, value: value, keyboard: keyboard, isPresented: isPresented, save: save))
        }
    }

    private struct ValueAlertModifier: ViewModifier {
        let title: String
        let value: String
        let keyboard: UIKeyboardType
        @Binding var isPresented: Bool
        let save: (String) -> Void

        @State private var draft = ""

        func body(content: Content) -> some View {
            if #available(iOS 16, *) {
                content
                    .onChangeCompat(of: isPresented) { isPresented in
                        if isPresented {
                            draft = value
                        }
                    }
                    .alert(title, isPresented: $isPresented) {
                        TextField(title, text: $draft)
                            .keyboardType(keyboard)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        Button("Cancel", role: .cancel) {}
                        Button("OK") { save(draft) }
                    }
            } else {
                content
                    .background {
                        LegacyValueAlert(title: title, value: value, keyboard: keyboard, isPresented: $isPresented, save: save)
                    }
            }
        }
    }

    private struct LegacyValueAlert: UIViewControllerRepresentable {
        let title: String
        let value: String
        let keyboard: UIKeyboardType
        @Binding var isPresented: Bool
        let save: (String) -> Void

        func makeUIViewController(context _: Context) -> UIViewController {
            UIViewController()
        }

        func updateUIViewController(_ presenter: UIViewController, context _: Context) {
            guard isPresented, presenter.presentedViewController == nil else { return }
            let alert = UIAlertController(title: title, message: nil, preferredStyle: .alert)
            alert.addTextField { field in
                field.text = value
                field.placeholder = title
                field.keyboardType = keyboard
                field.autocapitalizationType = .none
                field.autocorrectionType = .no
            }
            alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel) { _ in
                isPresented = false
            })
            alert.addAction(UIAlertAction(title: String(localized: "OK"), style: .default) { [weak alert] _ in
                isPresented = false
                save(alert?.textFields?.first?.text ?? "")
            })
            presenter.present(alert, animated: true)
        }
    }
#endif
