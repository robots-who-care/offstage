import Foundation
import HostShell
import MCPTools
import Testing

@testable import Offstage

/// The address the question window shows for a question (ofs-gft), worked out from what the request carries.
@Suite("Question wiring")
struct QuestionWiringTests {
    private func login(_ origin: String, site: String) -> ApprovalRequest {
        ApprovalRequest(session: "claude-a", subject: "login:fixture/a", prompt: "Use the login \u{201C}A\u{201D} on \(origin)?", site: site)
    }

    @Test("a login's address is the origin its question names: scheme, host and port")
    func login() {
        #expect(QuestionWiring.address(of: login("https://login.example.com", site: "login.example.com"))?.absoluteString == "https://login.example.com")
        #expect(QuestionWiring.address(of: login("https://login.example.com:8443", site: "login.example.com"))?.absoluteString
            == "https://login.example.com:8443")
        #expect(QuestionWiring.address(of: login("http://127.0.0.1:9000", site: "127.0.0.1"))?.absoluteString == "http://127.0.0.1:9000")
        #expect(QuestionWiring.address(of: login("http://[::1]:9000", site: "::1"))?.absoluteString == "http://[::1]:9000")
        // A title that names another origin does not fool it: the last one, the frame's, is read.
        let tricky = ApprovalRequest(session: "claude-a", subject: "login:fixture/b",
                                     prompt: "Use the login \u{201C}http://example.com\u{201D} on https://example.com?", site: "example.com")
        #expect(QuestionWiring.address(of: tricky)?.absoluteString == "https://example.com")
        // A question whose origin was cut: a fill runs only over https there.
        #expect(QuestionWiring.address(of: login("https://very-long-host\u{2026}", site: "very-long-host.example.com"))?.absoluteString
            == "https://very-long-host.example.com")
        #expect(QuestionWiring.loginAddress(prompt: "Use it on https://example.com.evil.test?", host: "example.com") == nil,
                "a longer host that starts with the site is not the site")
        // The question's 80-character cut can end inside the port, or just after the host: the port is not known then.
        let host = "accounts.billing.vendor-portal-production.region-one.example.com"
        let cutPort = ApprovalRequest(session: "claude-a", subject: "login:fixture/c",
                                      prompt: "Use the login \u{201C}A\u{201D} on https://\(host):8\u{2026}?", site: host)
        #expect(QuestionWiring.loginAddress(prompt: cutPort.prompt, host: host) == nil)
        #expect(QuestionWiring.address(of: cutPort)?.absoluteString == "https://\(host)", "https with no port, never port 8")
        #expect(QuestionWiring.loginAddress(prompt: "Use it on https://\(host)\u{2026}?", host: host) == nil, "a cut just after the host")
    }

    @Test("a passkey's address is its site over https; a loopback site and a question with no site have none")
    func passkey() {
        let passkey = ApprovalRequest(session: "claude-a", subject: "passkey-sign-in:example.com", prompt: "Sign in to example.com with the agent's passkey?",
                                      site: "example.com")
        #expect(QuestionWiring.address(of: passkey)?.absoluteString == "https://example.com")
        let local = ApprovalRequest(session: "claude-a", subject: "passkey-create:localhost", prompt: "Create a passkey for localhost?", site: "localhost")
        #expect(QuestionWiring.address(of: local) == nil)
        let other = ApprovalRequest(session: "claude-a", subject: "download:report", prompt: "Download the report?")
        #expect(QuestionWiring.address(of: other) == nil)
    }
}
