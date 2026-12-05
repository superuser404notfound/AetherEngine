import Testing
import Foundation
@testable import AetherEngine

/// Issue #126 follow-up: `redirectPreservingHeaders` replayed every caller-supplied
/// header, including `Authorization`, onto cross-origin redirect targets. A media
/// server 307-redirecting to a presigned object-storage URL (query-string auth) then
/// rejects the request with 400 because two authentication mechanisms collide, all
/// size probes go blind, and the reader degrades to forward-only streaming. It also
/// disclosed the media-server token to foreign hosts. The policy: credential headers
/// are replayed only when the redirect target is a trustworthy same-host destination
/// (no security downgrade); everything else is still replayed unconditionally so
/// header-dependent proxies keep working (#8).
struct RedirectHeaderPolicyTests {

    private func url(_ s: String) -> URL { URL(string: s)! }

    // MARK: Same-origin replay

    @Test("Same scheme/host/port, different path: all headers replayed")
    func samePathChangeKeepsAll() {
        let out = RedirectHeaderPolicy.headersToReplay(
            extraHeaders: ["Authorization": "Bearer abc", "X-Custom": "1"],
            originalURL: url("https://media.example:8920/emby/videos/42/stream.mp4"),
            redirectURL: url("https://media.example:8920/emby/videos/42/alt.mp4"))
        #expect(out["Authorization"] == "Bearer abc")
        #expect(out["X-Custom"] == "1")
    }

    @Test("Implicit and explicit default port are the same origin")
    func defaultPortEquivalence() {
        let out = RedirectHeaderPolicy.headersToReplay(
            extraHeaders: ["Authorization": "Bearer abc"],
            originalURL: url("https://media.example/a.mp4"),
            redirectURL: url("https://media.example:443/b.mp4"))
        #expect(out["Authorization"] == "Bearer abc")
    }

    @Test("Same-host TLS upgrade keeps credentials (Emby http:8096 to https:8920)")
    func tlsUpgradeSameHostKeepsCredentials() {
        let out = RedirectHeaderPolicy.headersToReplay(
            extraHeaders: ["Authorization": "Bearer abc"],
            originalURL: url("http://media.example:8096/emby/stream.mp4"),
            redirectURL: url("https://media.example:8920/emby/stream.mp4"))
        #expect(out["Authorization"] == "Bearer abc")
    }

    // MARK: Cross-origin credential stripping

    @Test("Host change strips Authorization but keeps non-credential headers")
    func crossHostDropsCredentials() {
        let out = RedirectHeaderPolicy.headersToReplay(
            extraHeaders: [
                "Authorization": "Bearer abc",
                "User-Agent": "Sodalite/1.0",
                "X-Custom": "1",
            ],
            originalURL: url("https://media.example/Items/42/stream.mp4"),
            redirectURL: url("https://storage.cdn.example/bucket/42.mp4?sig=xyz"))
        #expect(out["Authorization"] == nil)
        #expect(out["User-Agent"] == "Sodalite/1.0")
        #expect(out["X-Custom"] == "1")
    }

    @Test("All credential header kinds are stripped cross-host")
    func crossHostDropsAllCredentialHeaderKinds() {
        let out = RedirectHeaderPolicy.headersToReplay(
            extraHeaders: [
                "Authorization": "a",
                "Proxy-Authorization": "b",
                "Cookie": "c",
                "X-Emby-Token": "d",
                "X-Emby-Authorization": "e",
                "X-MediaBrowser-Token": "f",
                "X-Plex-Token": "g",
                "X-Api-Key": "h",
                "Api-Key": "i",
            ],
            originalURL: url("https://media.example/x"),
            redirectURL: url("https://other.example/x"))
        #expect(out.isEmpty)
    }

    @Test("X-Plex-Token and X-Api-Key survive same-origin hops and are scrubbed on cross-origin redirects and TLS downgrades")
    func plexAndApiKeyHeadersScrubbedOnCrossOriginAndSchemeDowngrade() {
        let creds = [
            "X-Plex-Token": "plex-secret",
            "X-Api-Key": "api-secret",
            "Api-Key": "alt-api-secret",
            "User-Agent": "AetherTest/1.0",
        ]
        // Same-origin (including implicit/explicit :443) preserves tokens.
        let sameOrigin = RedirectHeaderPolicy.scoped(
            creds,
            grantedFor: url("https://portal.example/live/master.m3u8"),
            sentTo: url("https://portal.example:443/live/seg1.ts")
        )
        #expect(sameOrigin["X-Plex-Token"] == "plex-secret")
        #expect(sameOrigin["X-Api-Key"] == "api-secret")
        #expect(sameOrigin["Api-Key"] == "alt-api-secret")

        // Cross-origin URI scoping strips tokens while preserving User-Agent.
        let crossOrigin = RedirectHeaderPolicy.scoped(
            creds,
            grantedFor: url("https://portal.example:8443/live/master.m3u8"),
            sentTo: url("https://cdn.other.example/live/seg1.ts")
        )
        #expect(crossOrigin["X-Plex-Token"] == nil)
        #expect(crossOrigin["X-Api-Key"] == nil)
        #expect(crossOrigin["Api-Key"] == nil)
        #expect(crossOrigin["User-Agent"] == "AetherTest/1.0")

        // URLSession carried-over headers on cross-host 302 and https->http downgrade are scrubbed.
        var carriedCrossHost = URLRequest(url: url("https://cdn.other.example/live/seg1.ts"))
        carriedCrossHost.setValue("plex-secret", forHTTPHeaderField: "X-Plex-Token")
        carriedCrossHost.setValue("api-secret", forHTTPHeaderField: "X-Api-Key")
        carriedCrossHost.setValue("alt-api-secret", forHTTPHeaderField: "Api-Key")
        let scrubbedRedirect = RedirectHeaderPolicy.redirectRequest(
            carriedCrossHost,
            originalURL: url("https://portal.example:8443/live/master.m3u8"),
            originalRange: nil,
            extraHeaders: creds
        )
        #expect(scrubbedRedirect.value(forHTTPHeaderField: "X-Plex-Token") == nil)
        #expect(scrubbedRedirect.value(forHTTPHeaderField: "X-Api-Key") == nil)
        #expect(scrubbedRedirect.value(forHTTPHeaderField: "Api-Key") == nil)
        #expect(scrubbedRedirect.value(forHTTPHeaderField: "User-Agent") == "AetherTest/1.0")

        let downgraded = RedirectHeaderPolicy.headersToReplay(
            extraHeaders: creds,
            originalURL: url("https://portal.example/live/master.m3u8"),
            redirectURL: url("http://192.168.1.20/live/seg1.ts")
        )
        #expect(downgraded["X-Plex-Token"] == nil)
        #expect(downgraded["X-Api-Key"] == nil)
        #expect(downgraded["Api-Key"] == nil)
    }

    @Test("Credential header names match case-insensitively")
    func caseInsensitiveCredentialNames() {
        let out = RedirectHeaderPolicy.headersToReplay(
            extraHeaders: ["authorization": "a", "COOKIE": "c", "x-emby-token": "d"],
            originalURL: url("https://media.example/x"),
            redirectURL: url("https://other.example/x"))
        #expect(out.isEmpty)
    }

    @Test("Same host but TLS downgrade strips credentials")
    func downgradeDropsCredentials() {
        let out = RedirectHeaderPolicy.headersToReplay(
            extraHeaders: ["Authorization": "Bearer abc"],
            originalURL: url("https://media.example/x"),
            redirectURL: url("http://media.example/x"))
        #expect(out["Authorization"] == nil)
    }

    @Test("Same scheme but different port strips credentials")
    func differentPortSameSchemeDrops() {
        let out = RedirectHeaderPolicy.headersToReplay(
            extraHeaders: ["Authorization": "Bearer abc"],
            originalURL: url("https://media.example/x"),
            redirectURL: url("https://media.example:8443/x"))
        #expect(out["Authorization"] == nil)
    }

    @Test("Host comparison is case-insensitive")
    func hostCaseInsensitive() {
        let out = RedirectHeaderPolicy.headersToReplay(
            extraHeaders: ["Authorization": "Bearer abc"],
            originalURL: url("https://Media.Example/x"),
            redirectURL: url("https://media.example/x"))
        #expect(out["Authorization"] == "Bearer abc")
    }

    @Test("Missing original URL strips credentials, keeps the rest")
    func nilOriginalDropsCredentials() {
        let out = RedirectHeaderPolicy.headersToReplay(
            extraHeaders: ["Authorization": "Bearer abc", "X-Custom": "1"],
            originalURL: nil,
            redirectURL: url("https://media.example/x"))
        #expect(out["Authorization"] == nil)
        #expect(out["X-Custom"] == "1")
    }

    // MARK: Request-level sanitization

    @Test("Credential carried over by URLSession is removed cross-host")
    func carriedOverCredentialRemovedCrossHost() {
        var carried = URLRequest(url: url("https://storage.cdn.example/o.mp4?sig=x"))
        carried.setValue("Bearer abc", forHTTPHeaderField: "Authorization")
        let out = RedirectHeaderPolicy.redirectRequest(
            carried,
            originalURL: url("https://media.example/Items/42/stream.mp4"),
            originalRange: nil,
            extraHeaders: ["Authorization": "Bearer abc"])
        #expect(out.value(forHTTPHeaderField: "Authorization") == nil)
    }

    @Test("Range from the original request survives a cross-host redirect")
    func rangePreservedCrossHost() {
        let carried = URLRequest(url: url("https://storage.cdn.example/o.mp4?sig=x"))
        let out = RedirectHeaderPolicy.redirectRequest(
            carried,
            originalURL: url("https://media.example/Items/42/stream.mp4"),
            originalRange: "bytes=0-1",
            extraHeaders: ["Authorization": "Bearer abc"])
        #expect(out.value(forHTTPHeaderField: "Range") == "bytes=0-1")
        #expect(out.value(forHTTPHeaderField: "Authorization") == nil)
    }

    @Test("Same-origin redirect request keeps credentials and Range")
    func sameOriginRequestKeepsCredentialsAndRange() {
        let carried = URLRequest(url: url("https://media.example/Items/42/alt.mp4"))
        let out = RedirectHeaderPolicy.redirectRequest(
            carried,
            originalURL: url("https://media.example/Items/42/stream.mp4"),
            originalRange: "bytes=1024-",
            extraHeaders: ["Authorization": "Bearer abc", "X-Custom": "1"])
        #expect(out.value(forHTTPHeaderField: "Authorization") == "Bearer abc")
        #expect(out.value(forHTTPHeaderField: "X-Custom") == "1")
        #expect(out.value(forHTTPHeaderField: "Range") == "bytes=1024-")
    }

    @Test("An https source redirected to http on a public host is asked for over https")
    func publicDowngradeUpgradedToHTTPS() {
        let carried = URLRequest(url: url("http://addons.example/api/v1/usenet/stream/7.mkv?t=1"))
        let out = RedirectHeaderPolicy.redirectRequest(
            carried,
            originalURL: url("https://addons.example/jellyfin/Videos/42/stream.mkv"),
            originalRange: "bytes=0-",
            extraHeaders: ["Authorization": "Bearer abc"])
        #expect(out.url?.absoluteString == "https://addons.example/api/v1/usenet/stream/7.mkv?t=1")
        #expect(out.value(forHTTPHeaderField: "Authorization") == "Bearer abc")
        #expect(out.value(forHTTPHeaderField: "Range") == "bytes=0-")

        let local = RedirectHeaderPolicy.redirectRequest(
            URLRequest(url: url("http://192.168.1.20:8096/stream.mkv")),
            originalURL: url("https://media.example/stream.mkv"),
            originalRange: nil, extraHeaders: [:])
        #expect(local.url?.scheme == "http")
        let plain = RedirectHeaderPolicy.redirectRequest(
            URLRequest(url: url("http://cdn.example/o.mkv")),
            originalURL: url("http://media.example/stream.mkv"),
            originalRange: nil, extraHeaders: [:])
        #expect(plain.url?.scheme == "http")
    }

    @Test("The upgrade stands down where the app's ATS configuration already allows plain http")
    func atsConfigurationAllowsPlainHTTP() {
        #expect(!RedirectHeaderPolicy.atsAllowsPlainHTTP(to: "cdn.example", in: [:]))
        #expect(RedirectHeaderPolicy.atsAllowsPlainHTTP(
            to: "cdn.example", in: ["NSAllowsArbitraryLoads": true]))
        // The system ignores arbitrary loads next to any of the narrower global keys.
        #expect(!RedirectHeaderPolicy.atsAllowsPlainHTTP(
            to: "cdn.example", in: ["NSAllowsArbitraryLoads": true, "NSAllowsLocalNetworking": true]))
        let exceptions: [String: Any] = ["NSExceptionDomains": [
            "example.org": ["NSIncludesSubdomains": true, "NSExceptionAllowsInsecureHTTPLoads": true],
            "strict.example": ["NSExceptionAllowsInsecureHTTPLoads": false],
        ]]
        #expect(RedirectHeaderPolicy.atsAllowsPlainHTTP(to: "media.example.org", in: exceptions))
        #expect(RedirectHeaderPolicy.atsAllowsPlainHTTP(to: "example.org", in: exceptions))
        #expect(!RedirectHeaderPolicy.atsAllowsPlainHTTP(to: "strict.example", in: exceptions))
        #expect(!RedirectHeaderPolicy.atsAllowsPlainHTTP(to: "other.example", in: exceptions))
    }

    @Test("AE#1159: a downgrade back to the source's own origin is upgraded even where ATS allows http")
    func sameOriginDowngradeUpgradedDespiteATS() {
        let allowsAll: (String) -> Bool = { _ in true }
        let source = url("https://media.example/Videos/42/stream.mkv")
        let back = RedirectHeaderPolicy.upgradedDowngrade(
            url("http://media.example/stream/7.mkv?t=1"), from: source, plainHTTPAllowed: allowsAll)
        #expect(back?.absoluteString == "https://media.example/stream/7.mkv?t=1")
        let explicit80 = RedirectHeaderPolicy.upgradedDowngrade(
            url("http://media.example:80/s.mkv"), from: url("https://media.example:443/x"),
            plainHTTPAllowed: allowsAll)
        #expect(explicit80?.absoluteString == "https://media.example/s.mkv")
        let lan = RedirectHeaderPolicy.upgradedDowngrade(
            url("http://192.168.1.20:8920/s.mkv"), from: url("https://192.168.1.20:8920/x"),
            plainHTTPAllowed: allowsAll)
        #expect(lan?.absoluteString == "https://192.168.1.20:8920/s.mkv")

        // Another port or another host is not proved to speak TLS, so the app's ATS rule decides.
        #expect(RedirectHeaderPolicy.upgradedDowngrade(
            url("http://media.example:8096/s.mkv"), from: source, plainHTTPAllowed: allowsAll) == nil)
        #expect(RedirectHeaderPolicy.upgradedDowngrade(
            url("http://cdn.example/s.mkv"), from: source, plainHTTPAllowed: allowsAll) == nil)
        #expect(RedirectHeaderPolicy.upgradedDowngrade(
            url("http://cdn.example/s.mkv"), from: source, plainHTTPAllowed: { _ in false })?.scheme == "https")
    }

    @Test("AE#1159: X-Profile-Token is a credential header")
    func profileTokenIsCredential() {
        let headers = ["X-Profile-Token": "p", "User-Agent": "AetherTest/1.0"]
        let out = RedirectHeaderPolicy.headersToReplay(
            extraHeaders: headers,
            originalURL: url("https://media.example/x"),
            redirectURL: url("https://cdn.example/x"))
        #expect(out == ["User-Agent": "AetherTest/1.0"])

        var carried = URLRequest(url: url("https://cdn.example/x"))
        carried.setValue("p", forHTTPHeaderField: "X-Profile-Token")
        let scrubbed = RedirectHeaderPolicy.redirectRequest(
            carried, originalURL: url("https://media.example/x"), originalRange: nil, extraHeaders: [:])
        #expect(scrubbed.value(forHTTPHeaderField: "X-Profile-Token") == nil)
    }

    @Test("AE#1159: a server that sends a URL from https to http on purpose is not upgraded back into a loop")
    func deliberateDowngradeOfTheSameURLIsNotLooped() {
        let allowsAll: (String) -> Bool = { _ in true }
        #expect(RedirectHeaderPolicy.upgradedDowngrade(
            url("http://media.example/x?a=1"), from: url("https://media.example/x?a=1"),
            plainHTTPAllowed: allowsAll) == nil)
        // Without an ATS allowance the http hop would fail anyway, so the old upgrade stands.
        #expect(RedirectHeaderPolicy.upgradedDowngrade(
            url("http://media.example/x"), from: url("https://media.example/x"),
            plainHTTPAllowed: { _ in false })?.scheme == "https")
    }

    @Test("AE#1159: the upgrade is decided against the hop that redirected, not the first URL of the chain")
    func upgradeFollowsTheRedirectingHop() {
        // https://media.example -> https://edge.example/y -> http://edge.example/z
        let out = RedirectHeaderPolicy.redirectRequest(
            URLRequest(url: url("http://edge.example/z")),
            originalURL: url("https://media.example/x"),
            redirectedBy: url("https://edge.example/y"),
            originalRange: nil, extraHeaders: [:])
        let edgeOrigin = RedirectHeaderPolicy.upgradedDowngrade(
            url("http://edge.example/z"), from: url("https://edge.example/y"), plainHTTPAllowed: { _ in true })
        #expect(edgeOrigin?.absoluteString == "https://edge.example/z")
        #expect(out.url?.scheme == "https")
    }

    @Test("A cross-port hop on the same host gets no jar cookies, another host and the same origin keep them")
    func crossOriginRedirectDisablesAutomaticCookies() {
        let sameOrigin = RedirectHeaderPolicy.redirectRequest(
            URLRequest(url: url("https://portal.example:443/live/media.m3u8")),
            originalURL: url("https://portal.example/live/start.m3u8"),
            originalRange: nil,
            extraHeaders: [:]
        )
        #expect(sameOrigin.httpShouldHandleCookies)

        let crossPort = RedirectHeaderPolicy.redirectRequest(
            URLRequest(url: url("http://127.0.0.1:8081/seg0.ts")),
            originalURL: url("http://127.0.0.1:8080/start.m3u8"),
            originalRange: nil,
            extraHeaders: [:]
        )
        #expect(!crossPort.httpShouldHandleCookies)

        let crossHost = RedirectHeaderPolicy.redirectRequest(
            URLRequest(url: url("https://cdn.example.org/seg0.ts")),
            originalURL: url("https://portal.example.org/start.m3u8"),
            originalRange: nil,
            extraHeaders: [:]
        )
        // Domain matching already limits the jar to the CDN's own cookies, and a CDN that set a
        // session cookie refuses every request without it.
        #expect(crossHost.httpShouldHandleCookies)
        #expect(crossHost.value(forHTTPHeaderField: "Cookie") == nil)
    }

    @Test("mergeCookieHeader preserves '=' on empty-valued RFC 6265 cookies")
    func mergeCookieHeaderPreservesEqualsOnEmptyCookieValues() throws {
        let clearedCookie = try #require(HTTPCookie(properties: [
            .domain: "portal.example",
            .path: "/",
            .name: "auth",
            .value: "",
        ]))
        let merged = RedirectHeaderPolicy.mergeCookieHeader(
            callerCookieHeader: "auth=oldtoken; theme=dark; empty_caller=",
            jarCookies: [clearedCookie]
        )
        #expect(merged == "auth=; theme=dark; empty_caller=")
    }
}
