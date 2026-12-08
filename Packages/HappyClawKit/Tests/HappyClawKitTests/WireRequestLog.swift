import Foundation

/// HTTPTransport stubs may run on any executor. Tests assert captured requests on their own task.
final class WireRequestLog: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [(URLRequest, Data?)] = []
    func append(_ request: URLRequest, _ data: Data? = nil) { lock.withLock { items.append((request, data)) } }
    var requests: [(URLRequest, Data?)] { lock.withLock { items } }
}
