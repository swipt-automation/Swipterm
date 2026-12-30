import UIKit

final class TransferProgressAlert {
    private let progress: Progress
    private lazy var alert: ProgressAlert = .init(title: String(localized: "Receiving…")) { [weak self] in
        guard let self else { return }
        progress.cancel()
        ModalPresentations.terminal.didDismiss(alert.controller)
    }

    private var observation: NSKeyValueObservation?
    private var presentation: Task<Void, Never>?

    init(progress: Progress) {
        self.progress = progress
        observation = progress.observe(\.fractionCompleted, options: .initial) { @Sendable [weak self] progress, _ in
            let fraction = progress.fractionCompleted
            Task { @MainActor in
                self?.alert.update(fraction)
            }
        }
    }

    func present(from view: UIView) {
        presentation = Task {
            do {
                try await Task.sleep(seconds: 0.5)
            } catch {
                return
            }
            guard var presenter = view.window?.rootViewController else { return }
            while let presented = presenter.presentedViewController {
                presenter = presented
            }
            await withCheckedContinuation { continuation in
                ModalPresentations.terminal.present(alert.controller, from: presenter) {
                    continuation.resume()
                }
            }
        }
    }

    func dismiss() async {
        presentation?.cancel()
        await presentation?.value
        observation?.invalidate()
        defer { ModalPresentations.terminal.didDismiss(alert.controller) }
        guard !progress.isCancelled, alert.controller.presentingViewController != nil else { return }
        await withCheckedContinuation { continuation in
            alert.controller.dismiss(animated: true) {
                continuation.resume()
            }
        }
    }
}
