import Foundation

public extension HappyClawAPIError {
    /// Maps low-level URLSession ATS rejection (`NSURLErrorAppTransportSecurityRequiresSecureConnection`, `-1022`)
    /// into a clear user-facing `HappyClawAPIError.insecureTransportBlocked` while passing all other
    /// errors through unchanged.
    static func mapTransportError(_ error: Error) -> Error {
        if let urlError = error as? URLError,
           urlError.code == .appTransportSecurityRequiresSecureConnection {
            return HappyClawAPIError.insecureTransportBlocked
        }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain,
           nsError.code == NSURLErrorAppTransportSecurityRequiresSecureConnection {
            return HappyClawAPIError.insecureTransportBlocked
        }
        return error
    }
}
