import Foundation

/// Safari requires a principal class. The extension talks to the app over loopback HTTP from its
/// own scripts, so there is no native messaging and every request is completed empty.
final class SafariWebExtensionHandler: NSObject, NSExtensionRequestHandling {
    func beginRequest(with context: NSExtensionContext) {
        context.completeRequest(returningItems: [], completionHandler: nil)
    }
}
