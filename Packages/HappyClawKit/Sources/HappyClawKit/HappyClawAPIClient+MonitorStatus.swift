public extension HappyClawAPIClient {
    func fetchMonitorStatus() async throws -> MonitorSystemStatus {
        try await request("GET", path: "/api/status")
    }
}
