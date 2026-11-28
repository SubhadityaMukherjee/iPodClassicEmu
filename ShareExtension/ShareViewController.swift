import UIKit
import UniformTypeIdentifiers

/// Share-extension principal controller for "Add to Reader": shows the
/// URL the host app shared and parks it in the App Group container
/// (PendingArticles). The iPod app turns parked URLs into Reader
/// articles at its next launch/foreground — extraction runs there,
/// where the reader pipeline lives, so saving here is instant and works
/// offline.
///
/// Concept: share-extensions → docs/concepts/share-extensions.md
final class ShareViewController: UIViewController {
    // UI (all wired in buildUI).
    private let headingLabel = UILabel()
    private let urlLabel = UILabel()
    private let statusLabel = UILabel()
    private let saveButton = UIButton(type: .system)

    /// Validates the shared item and builds the small compose UI.
    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(red: 0.09, green: 0.09, blue: 0.10, alpha: 1)
        buildUI()
        extractPayload()
    }

    // MARK: UI

    /// A fixed pod: heading, URL preview, status line, save button.
    private func buildUI() {
        headingLabel.text = "Add to Reader"
        headingLabel.font = UIFont.systemFont(ofSize: 17, weight: .semibold)
        headingLabel.textColor = .white

        urlLabel.numberOfLines = 3
        urlLabel.font = UIFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        urlLabel.textColor = UIColor(white: 0.72, alpha: 1)

        statusLabel.numberOfLines = 0
        statusLabel.font = UIFont.systemFont(ofSize: 13)
        statusLabel.textColor = UIColor(white: 0.8, alpha: 1)

        saveButton.setTitle("Save Article", for: .normal)
        saveButton.setTitleColor(.white, for: .normal)
        saveButton.setTitleColor(UIColor(white: 1, alpha: 0.4), for: .disabled)
        saveButton.titleLabel?.font = UIFont.systemFont(ofSize: 15, weight: .semibold)
        saveButton.backgroundColor = UIColor(red: 0.22, green: 0.38, blue: 0.85, alpha: 1)
        saveButton.layer.cornerRadius = 10
        saveButton.addTarget(self, action: #selector(save), for: .touchUpInside)

        let stack = UIStackView(arrangedSubviews: [headingLabel, urlLabel, statusLabel, saveButton])
        stack.axis = .vertical
        stack.spacing = 14
        stack.setCustomSpacing(6, after: headingLabel)
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            stack.leadingAnchor.constraint(equalTo: view.layoutMarginsGuide.leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: view.layoutMarginsGuide.trailingAnchor, constant: -8),
            saveButton.heightAnchor.constraint(equalToConstant: 44),
        ])
        saveButton.isEnabled = false
    }

    // MARK: Input

    /// What the user is saving: an article URL, or a whole PDF document.
    enum Payload {
        case article(String)
        case pdf(Data)
    }

    /// The validated payload; set once extraction succeeds.
    private var payload: Payload?

    /// Hosts deliver wildly different shapes for the "same" page share:
    /// Safari's Send-As Automatic may deliver a web ARCHIVE or a PDF
    /// document instead of a URL (2026-11-28: the URL-only activation
    /// rule made the action invisible from Safari). Probe attachments in
    /// priority order; the first parseable payload wins.
    private func extractPayload() {
        let items = (extensionContext?.inputItems as? [NSExtensionItem]) ?? []
        let attachments = items.flatMap { $0.attachments ?? [] }

        // (type identifier to probe, extractor) pairs, most specific first.
        let probes: [(String, @Sendable (Any) -> Payload?)] = [
            (UTType.url.identifier, Self.payload(fromURLItem:)),
            (UTType.webArchive.identifier, Self.payload(fromWebArchiveItem:)),
            (UTType.pdf.identifier, Self.payload(fromPDFItem:)),
            (UTType.plainText.identifier, Self.payload(fromTextItem:)),
            (UTType.data.identifier, Self.payload(fromDataItem:)),
        ]

        func attempt(_ index: Int) {
            guard index < attachments.count else {
                reject("Nothing savable in the shared content")
                return
            }
            let provider = attachments[index]
            let matching = probes.first { provider.hasItemConformingToTypeIdentifier($0.0) }
            guard let matching else {
                attempt(index + 1)
                return
            }
            let (typeID, extractor) = matching
            provider.loadItem(forTypeIdentifier: typeID, options: nil) { [weak self] value, _ in
                DispatchQueue.main.async {
                    if let payload = extractor(value) {
                        self?.accept(payload)
                    } else {
                        attempt(index + 1)
                    }
                }
            }
        }
        attempt(0)
    }

    // MARK: Payload extraction (static + pure-ish for testability)

    /// `public.url` item: hosts deliver NSURL, sometimes a String.
    static func payload(fromURLItem value: Any) -> Payload? {
        let raw: String?
        if let url = value as? URL {
            raw = url.absoluteString
        } else if let text = value as? String {
            raw = text
        } else {
            raw = nil
        }
        guard let raw, let url = URL(string: raw), isWeb(url) else { return nil }
        return .article(url.absoluteString)
    }

    /// Web archive data: plist whose WebMainResource.WebResourceURL names
    /// the page.
    static func payload(fromWebArchiveItem value: Any) -> Payload? {
        guard let data = value as? Data,
              let raw = PendingArticles.url(inWebArchive: data) else { return nil }
        return .article(raw)
    }

    /// PDF item: the document bytes itself (or a temp file URL). No link
    /// exists inside — the whole PDF parks and becomes a Reader book.
    static func payload(fromPDFItem value: Any) -> Payload? {
        if let data = value as? Data { return .pdf(data) }
        if let file = value as? URL, let data = try? Data(contentsOf: file) { return .pdf(data) }
        return nil
    }

    /// Plain text: parse the first http(s) URL out of it.
    static func payload(fromTextItem value: Any) -> Payload? {
        guard let text = value as? String,
              let raw = PendingArticles.url(inText: text) else { return nil }
        return .article(raw)
    }

    /// Generic data fallback (raw HTML etc.): text-decode and hunt for a
    /// URL (picks up og:url / canonical in page snapshots).
    static func payload(fromDataItem value: Any) -> Payload? {
        guard let data = value as? Data,
              let text = String(data: data, encoding: .utf8),
              let raw = PendingArticles.url(inText: text) else { return nil }
        return .article(raw)
    }

    /// http(s) only — the article pipeline fetches from the web.
    private static func isWeb(_ url: URL) -> Bool {
        let scheme = url.scheme?.lowercased()
        return scheme == "http" || scheme == "https"
    }

    /// Shows the payload ready to save (button label reflects the kind).
    private func accept(_ payload: Payload) {
        self.payload = payload
        switch payload {
        case .article(let raw):
            urlLabel.text = raw
            statusLabel.text = "Saves to iPodClassic → Reader → Articles"
        case .pdf:
            urlLabel.text = "PDF document"
            statusLabel.text = "Saves to iPodClassic → Reader → Books"
            saveButton.setTitle("Save PDF", for: .normal)
        }
        saveButton.isEnabled = true
    }

    /// Nothing usable was shared: say so briefly, then dismiss.
    private func reject(_ message: String) {
        statusLabel.text = message
        statusLabel.textColor = UIColor.systemRed
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { [weak self] in
            self?.extensionContext?.completeRequest(returningItems: nil, completionHandler: nil)
        }
    }

    // MARK: Save

    /// Parks the payload in the App Group container and dismisses — the
    /// app does the actual extraction/registration when the user next
    /// opens it.
    @objc private func save() {
        switch payload {
        case .article(let raw):
            PendingArticles.append(raw)
            saveButton.isHidden = true
            statusLabel.textColor = UIColor(white: 0.8, alpha: 1)
            statusLabel.text = "Saved. It'll be in Reader → Articles next time you open iPodClassic."
        case .pdf(let data):
            guard PendingArticles.appendPDF(data) else {
                reject("Couldn't stash the PDF (no shared container)")
                return
            }
            saveButton.isHidden = true
            statusLabel.textColor = UIColor(white: 0.8, alpha: 1)
            statusLabel.text = "Saved. It'll be in Reader → Books next time you open iPodClassic."
        case nil:
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.1) { [weak self] in
            self?.extensionContext?.completeRequest(returningItems: nil, completionHandler: nil)
        }
    }
}
