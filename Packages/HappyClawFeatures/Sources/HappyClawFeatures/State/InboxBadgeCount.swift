extension AppStore {
    /// `pendingInboxCount` (derived from every reducer, so it changes at the streaming flush rate)
    /// republished by the root's snapshot observer only when it changes. Views read this one
    /// (RFC-0003 P0-1).
    public internal(set) var pendingInboxBadgeCount: Int {
        get { sharedData.pendingInboxBadgeCount }
        set { sharedData.pendingInboxBadgeCount = newValue }
    }
}
