import Foundation
import Testing
@testable import HappyClawKit

@Suite("Git Review API & Connection Diagnostics")
struct GitReviewAndDiagnosticsTests {
    @Test("GitStatusSnapshot and GitFileDiff decode canonical HappyClaw git-review payloads")
    func decodesGitStatusAndDiffPayloads() throws {
        let statusJSON = """
        {
          "state": "ok",
          "branch": "feat/pro-ui",
          "head": "abc1234",
          "upstream": "origin/feat/pro-ui",
          "ahead": 2,
          "behind": 0,
          "total_files": 2,
          "truncated": false,
          "files": [
            { "path": "Sources/App.swift", "status": "modified", "additions": 15, "deletions": 3, "binary": false },
            { "path": "Assets/Logo.png", "status": "added", "additions": null, "deletions": null, "binary": true }
          ]
        }
        """
        let snap = try JSONDecoder().decode(GitStatusSnapshot.self, from: Data(statusJSON.utf8))
        #expect(snap.state == "ok")
        #expect(snap.branch == "feat/pro-ui")
        #expect(snap.ahead == 2)
        #expect(snap.files.count == 2)
        #expect(snap.files[0].shortStatusLetter == "M")
        #expect(snap.files[0].additions == 15)
        #expect(snap.files[1].shortStatusLetter == "A")
        #expect(snap.files[1].binary == true)

        let diffJSON = """
        {
          "state": "ok",
          "path": "Sources/App.swift",
          "diff": "@@ -1,2 +1,2 @@\\n-old\\n+new",
          "binary": false,
          "truncated": false,
          "untracked": false
        }
        """
        let diff = try JSONDecoder().decode(GitFileDiff.self, from: Data(diffJSON.utf8))
        #expect(diff.path == "Sources/App.swift")
        #expect(diff.diff.contains("+new"))
        #expect(diff.binary == false)

        // Non-ok status payloads (error / not_git_repo / unavailable) and truncated/error diffs
        let errorStatusJSON = #"{"state":"error","error":"git status exited with code 128"}"#
        let errSnap = try JSONDecoder().decode(GitStatusSnapshot.self, from: Data(errorStatusJSON.utf8))
        #expect(errSnap.state == "error")
        #expect(errSnap.error == "git status exited with code 128")
        #expect(errSnap.displayErrorMessage == "git status exited with code 128")

        let notRepoJSON = #"{"state":"not_git_repo","message":"当前目录不是 Git 仓库"}"#
        let notRepoSnap = try JSONDecoder().decode(GitStatusSnapshot.self, from: Data(notRepoJSON.utf8))
        #expect(notRepoSnap.state == "not_git_repo")
        #expect(notRepoSnap.displayErrorMessage == "当前目录不是 Git 仓库")

        let unavailableDiffJSON = #"{"state":"unavailable","message":"仅 Host 模式支持 Git 审阅"}"#
        let unavailableDiff = try JSONDecoder().decode(GitFileDiff.self, from: Data(unavailableDiffJSON.utf8))
        #expect(unavailableDiff.state == "unavailable")
        #expect(unavailableDiff.displayErrorMessage == "仅 Host 模式支持 Git 审阅")

        let truncatedDiffJSON = #"{"state":"ok","path":"Big.swift","diff":"+line","truncated":true}"#
        let truncDiff = try JSONDecoder().decode(GitFileDiff.self, from: Data(truncatedDiffJSON.utf8))
        #expect(truncDiff.truncated == true)
    }

    @Test("HCConnectionDiagnosticAdvice classifies TLS, Tailscale/VPN timeout, DNS, connection refused, and WAF errors")
    func connectionDiagnosticsClassification() {
        #expect(HCConnectionDiagnosticAdvice.diagnose(serverURL: "https://claw.example.com", errorDescription: "SSL certificate untrusted (-1202)").category == .tlsCertificate)
        #expect(HCConnectionDiagnosticAdvice.diagnose(serverURL: "http://mac.ts.net:3000", errorDescription: "Cannot find host (-1003)").category == .dnsUnreachable)
        #expect(HCConnectionDiagnosticAdvice.diagnose(serverURL: "http://127.0.0.1:3000", errorDescription: "Could not connect to server (-1004)").category == .connectionRefused)
        // Tailscale MagicDNS hostname exercises private-tunnel timeout classification cleanly.
        #expect(HCConnectionDiagnosticAdvice.diagnose(serverURL: "http://workstation.ts.net:3000", errorDescription: "The request timed out (-1001)").category == .vpnOrTunnelOff)
        // Public domain containing "10." in hostname must NOT be misclassified as private tunnel.
        #expect(HCConnectionDiagnosticAdvice.diagnose(serverURL: "https://api.v10.example.com", errorDescription: "The request timed out (-1001)").category == .timeout)
        #expect(HCConnectionDiagnosticAdvice.diagnose(serverURL: "https://claw.example.com", errorDescription: "HTTP 403 Cloudflare Access blocked").category == .reverseProxyBlocked)
    }
}
