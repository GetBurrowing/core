import UIKit

/// The shell's terminal web-load error (task 01a23377 stage 4): one line of
/// copy and a Retry that runs the boot load again with a fresh recovery
/// budget. Before this, the error was a bare label and the only way out was
/// to quit the app. Kept free of the bridge so a unit test can build it.
final class WebLoadErrorView: UIView {
    static let message = "Unable to load Burrow. If it keeps happening, switch installs."

    let label = UILabel()
    let retryButton: UIButton

    init(retry: @escaping () -> Void) {
        var configuration = UIButton.Configuration.filled()
        configuration.title = "Retry"
        configuration.cornerStyle = .capsule
        configuration.baseBackgroundColor = BurrowColor.primary.uiColor
        configuration.baseForegroundColor = BurrowColor.onPrimary.uiColor
        retryButton = UIButton(configuration: configuration, primaryAction: UIAction { _ in retry() })
        super.init(frame: .zero)

        label.text = Self.message
        label.accessibilityIdentifier = "web-load-error"
        label.textColor = BurrowColor.onSurface.uiColor
        label.font = .preferredFont(forTextStyle: .body)
        label.adjustsFontForContentSizeCategory = true
        label.numberOfLines = 0
        label.textAlignment = .center

        retryButton.accessibilityIdentifier = "web-load-retry"

        let stack = UIStackView(arrangedSubviews: [label, retryButton])
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 16
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            retryButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }
}
