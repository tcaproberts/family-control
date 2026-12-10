import ManagedSettings

/// Handles taps on the shield's button ("OK").
///
/// The button re-reads the lock state saved in the App Group and sets the shields again. If the
/// state says unlocked (a push or a schedule saved it, but the shields were not cleared), the
/// shields come off and the kid stays in the app they opened. Otherwise the blocked app closes.
class ShieldActionHandler: ShieldActionDelegate {
    override func handle(action: ShieldAction, for application: ApplicationToken,
                         completionHandler: @escaping (ShieldActionResponse) -> Void) {
        completionHandler(response())
    }

    override func handle(action: ShieldAction, for webDomain: WebDomainToken,
                         completionHandler: @escaping (ShieldActionResponse) -> Void) {
        completionHandler(response())
    }

    override func handle(action: ShieldAction, for category: ActivityCategoryToken,
                         completionHandler: @escaping (ShieldActionResponse) -> Void) {
        completionHandler(response())
    }

    /// `.none` leaves the app in front, so it shows as soon as its shield is cleared.
    private func response() -> ShieldActionResponse {
        LockSync.reapply() == nil ? ShieldActionResponse.none : ShieldActionResponse.close
    }
}
