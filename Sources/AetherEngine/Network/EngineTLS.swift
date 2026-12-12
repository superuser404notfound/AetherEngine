import Foundation

/// Host-app TLS trust policy for the engine's outbound HTTP connections.
///
/// URLSession enforces system certificate trust, which the in-demuxer network
/// stacks this engine replaces never did. A media server fronted by a
/// self-signed or private-CA certificate therefore keeps working in a host
/// whose own API layer bypasses trust, while every engine fetch fails its
/// handshake before a byte is read and the open surfaces as bare invalid
/// data. The host answers per origin, and while no evaluator is set every
/// challenge keeps the system's default handling.
public enum EngineTLS {

    /// Decides whether to accept a server certificate that failed system
    /// trust evaluation, for the origin the challenge came from.
    ///
    /// nil, the default, keeps the system's default handling everywhere. The
    /// blunt answer is one line (`{ _ in true }`), and a host holding a LAN
    /// address behind a private certificate alongside a WAN address with a
    /// real one can answer for each rather than relaxing both. A host that
    /// wants to pin an SPKI hash reads the protection space and decides.
    ///
    /// Read per challenge, so replacing it applies from the next connection
    /// without rebuilding sessions. Called off the main actor, from whichever
    /// queue the session raised the challenge on, so it has to be
    /// thread-safe. Lock-guarded like `EngineLog.handler`.
    public static var serverTrustEvaluator: (@Sendable (URLProtectionSpace) -> Bool)? {
        get { lock.lock(); defer { lock.unlock() }; return _evaluator }
        set { lock.lock(); _evaluator = newValue; lock.unlock() }
    }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var _evaluator: (@Sendable (URLProtectionSpace) -> Bool)?

    /// Session-level delegate for the owned sessions that otherwise run
    /// without one (disc reader, HLS ingest readers, audio tap fetcher,
    /// carriage probe, remote-HLS stand-in, live rendition fetch) and the fallback
    /// for tasks that missed a per-task delegate.
    static let sessionDelegate = SessionTrustDelegate()

    /// The redirect rule without the trust answer, for a session that must see
    /// system trust alone (`HLSOriginRelay.systemTrustRefuses`).
    static let redirectDelegate = RedirectScrubbingDelegate()

    /// Single disposition shared by the session-level delegate and the
    /// per-task delegates in AVIOReader. Anything other than a server-trust
    /// challenge the host accepted is left to default handling, so client
    /// certificates and HTTP auth behave exactly as before.
    static func resolve(
        _ challenge: URLAuthenticationChallenge,
        completionHandler: (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard
            challenge.protectionSpace.authenticationMethod
                == NSURLAuthenticationMethodServerTrust,
            let evaluator = serverTrustEvaluator,
            evaluator(challenge.protectionSpace),
            let trust = challenge.protectionSpace.serverTrust
        else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }

    /// Audit NET-108: URLSession's own redirect copies every custom header
    /// except `Authorization` to the new request (measured on CFNetwork 3896:
    /// `X-Emby-Token`, `Cookie`, `Range` and `Referer` all reached a cross-host
    /// target), so without this a 302 took the host's token wherever it
    /// pointed. A task delegate that implements its own redirect method
    /// (AVIOReader, SourcePrewarmFetcher) still answers for its task; one that
    /// does not (the relay's pump) falls back to this.
    class RedirectScrubbingDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        let mergesIsolatedCookieJar: Bool

        init(mergesIsolatedCookieJar: Bool = false) {
            self.mergesIsolatedCookieJar = mergesIsolatedCookieJar
            super.init()
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            let original = task.originalRequest
            // CFNetwork strips Authorization / Proxy-Authorization before calling willPerformHTTPRedirection
            // even on same-origin 302s; pass them as extraHeaders so RedirectHeaderPolicy keeps them on
            // same-origin redirects and scrubs them on cross-origin hops.
            var originalAuthHeaders: [String: String] = [:]
            if let auth = original?.value(forHTTPHeaderField: "Authorization") {
                originalAuthHeaders["Authorization"] = auth
            }
            if let proxyAuth = original?.value(forHTTPHeaderField: "Proxy-Authorization") {
                originalAuthHeaders["Proxy-Authorization"] = proxyAuth
            }
            var redirected = RedirectHeaderPolicy.redirectRequest(
                request,
                originalURL: original?.url,
                redirectedBy: response.url,
                originalRange: original?.value(forHTTPHeaderField: "Range"),
                extraHeaders: originalAuthHeaders)
            if mergesIsolatedCookieJar,
               session.configuration.httpShouldSetCookies,
               session.configuration.httpCookieAcceptPolicy != .never,
               let cookieStorage = session.configuration.httpCookieStorage,
               cookieStorage !== HTTPCookieStorage.shared {
                if let responseURL = response.url,
                   let headerFields = response.allHeaderFields as? [String: String] {
                    let received = HTTPCookie.cookies(withResponseHeaderFields: headerFields, for: responseURL)
                    if !received.isEmpty {
                        cookieStorage.setCookies(received, for: responseURL, mainDocumentURL: nil)
                    }
                }
                if RedirectHeaderPolicy.credentialsAllowed(from: original?.url, to: redirected.url),
                   let callerCookieHeader = redirected.value(forHTTPHeaderField: "Cookie"),
                   let targetURL = redirected.url {
                    let jarCookies = cookieStorage.cookies(for: targetURL) ?? []
                    if !jarCookies.isEmpty {
                        redirected.setValue(
                            RedirectHeaderPolicy.mergeCookieHeader(
                                callerCookieHeader: callerCookieHeader, jarCookies: jarCookies),
                            forHTTPHeaderField: "Cookie"
                        )
                    }
                }
            }
            completionHandler(redirected)
        }
    }

    final class SessionTrustDelegate: RedirectScrubbingDelegate, @unchecked Sendable {
        override init(mergesIsolatedCookieJar: Bool = false) {
            super.init(mergesIsolatedCookieJar: mergesIsolatedCookieJar)
        }

        func urlSession(
            _ session: URLSession,
            didReceive challenge: URLAuthenticationChallenge,
            completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?)
                -> Void
        ) {
            EngineTLS.resolve(challenge, completionHandler: completionHandler)
        }
    }
}
