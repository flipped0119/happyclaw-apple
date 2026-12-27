/// `domainErrors` keys the platform hub loads itself. Loaders and the hub's error section share
/// these, so a renamed or new domain cannot drift out of the hub's filter.
public enum PlatformDomainKey {
    public static let workItems = "workItems"
    public static let inboxQuestions = "inboxQuestions"
    /// Errors shown on the platform hub, in display order.
    public static let overview = [workItems, inboxQuestions]
}
