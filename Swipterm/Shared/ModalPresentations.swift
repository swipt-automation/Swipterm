import Perception
import UIKit

@Perceptible
final class ModalPresentations {
    static let app = ModalPresentations()
    static let terminal = ModalPresentations()

    private var presented: Set<ObjectIdentifier> = []

    var isPresented: Bool { !presented.isEmpty }

    func present(_ controller: UIViewController, from presenter: UIViewController, completion: (() -> Void)? = nil) {
        presented.insert(ObjectIdentifier(controller))
        presenter.present(controller, animated: true, completion: completion)
    }

    func didDismiss(_ controller: UIViewController) {
        presented.remove(ObjectIdentifier(controller))
    }
}
