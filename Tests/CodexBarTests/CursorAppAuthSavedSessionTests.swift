import Foundation
import Security
import Testing
@testable import CodexBarCore

@Suite(.serialized, CodexCredentialFixtures())
struct CursorAppAuthSavedSessionTests {
    private typealias Keychain = CursorAppAuthEncryptionTests

    @Test
    func `saved session for the same encrypted token skips the Keychain`() throws {
        let envelope = try Keychain.envelope(makeCursorAppAuthToken())
        let saved = try #require(try Keychain.withKeychain(accounts: ["Cursor Key"]) { try Keychain.load(envelope) })
        #expect(saved.isUsable)
        #expect(saved.encryptedTokenFingerprint?.count == 64)

        let session = try Keychain.withDatabase(envelope) { path in
            try Self.withKeychainForbidden {
                try CursorAppAuthStore(dbPath: path).loadSession(savedSession: saved)
            }
        }
        #expect(session == saved)
    }

    @Test
    func `changed encrypted token never reuses the saved session`() throws {
        let saved = try Self.decrypted(makeCursorAppAuthToken(subject: "auth0|old-account"))
        let changed = try Keychain.envelope(makeCursorAppAuthToken(subject: "auth0|new-account"))

        let session = try #require(try Keychain.withKeychain(
            accounts: ["Cursor Key"],
            preflight: .interactionRequired)
        { _ in
            Issue.record("A background refresh must not read the secret")
            return (errSecSuccess, nil)
        } operation: {
            try Keychain.withDatabase(changed) { try CursorAppAuthStore(dbPath: $0).loadSession(savedSession: saved) }
        })

        #expect(session.isAwaitingKeychainAccess)
        #expect(!session.isUsable)
        #expect(session.encryptedTokenFingerprint != saved.encryptedTokenFingerprint)
    }

    @Test
    func `readable key replaces the saved session after the encrypted token changes`() throws {
        let saved = try Self.decrypted(makeCursorAppAuthToken(subject: "auth0|old-account"))
        let token = try makeCursorAppAuthToken(subject: "auth0|new-account")
        let session = try #require(try Keychain.withKeychain(accounts: ["Cursor Key"]) {
            try Keychain.withDatabase(Keychain.envelope(token)) {
                try CursorAppAuthStore(dbPath: $0).loadSession(savedSession: saved)
            }
        })
        #expect(session.accessToken == token)
        #expect(session.encryptedTokenFingerprint != saved.encryptedTokenFingerprint)
    }

    @Test
    func `only an unreadable key asks for Keychain access`() throws {
        let envelope = try Keychain.envelope(makeCursorAppAuthToken())

        let wrongKey = try #require(try Keychain.withKeychain(accounts: ["Cursor Key"]) { _ in
            (errSecSuccess, Data("wrong-synthetic-password".utf8))
        } operation: { try Keychain.load(envelope) })
        #expect(wrongKey.accessToken.isEmpty)
        #expect(!wrongKey.isAwaitingKeychainAccess)

        let disabled = try #require(try Keychain.withKeychain(accounts: ["Cursor Key"]) {
            try KeychainAccessGate.withTaskOverrideForTesting(true) { try Keychain.load(envelope) }
        })
        #expect(disabled.accessToken.isEmpty)
        #expect(!disabled.isAwaitingKeychainAccess)

        let malformed = try #require(try Keychain.load("cursor-safe-storage:v2:AAAA"))
        #expect(malformed.accessToken.isEmpty)
        #expect(!malformed.isAwaitingKeychainAccess)
    }

    @Test
    func `saved cookie keeps its encrypted token fingerprint across restarts`() async throws {
        let directory = Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("cursor-session.json")
        let token = try makeCursorAppAuthToken()
        let session = CursorAppAuthSession(
            accessToken: token,
            encryptedTokenFingerprint: String(repeating: "a", count: 64))

        await CursorSessionStore(fileURL: fileURL).persistAppSession(session)
        let cookies = await CursorSessionStore(fileURL: fileURL).getCookies()
        let cookie = try #require(cookies.first)

        #expect(CursorAppAuthSession.isPersistedCookie(cookie))
        #expect(CursorAppAuthSession.from(persistedCookie: cookie) == session)
    }

    @Test
    func `cookies from older builds stay recognized without a fingerprint`() throws {
        let token = try makeCursorAppAuthToken()
        let cookie = try CursorAppAuthSession(accessToken: token).makeCookie()
        #expect(cookie.comment == CursorAppAuthSession.persistedCookieMarker)
        #expect(CursorAppAuthSession.isPersistedCookie(cookie))
        #expect(CursorAppAuthSession.from(persistedCookie: cookie) == CursorAppAuthSession(accessToken: token))

        let browser = try #require(HTTPCookie(properties: [
            .name: "WorkosCursorSessionToken", .value: "synthetic-browser-session",
            .domain: "cursor.com", .path: "/", .secure: true,
        ]))
        #expect(CursorAppAuthSession.from(persistedCookie: browser) == nil)
    }

    @Test
    func `refreshes after one Keychain read keep using the saved login`() async throws {
        let directory = Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let token = try makeCursorAppAuthToken(subject: "auth0|saved-account")
        let store = CursorSessionStore(fileURL: directory.appendingPathComponent("session.json"))
        let probe = try Self.probe(
            appAuthStore: CursorAppAuthStore(dbPath: Self.makeDatabase(Keychain.envelope(token), in: directory)),
            sessionStore: store)
        let expected = try CursorAppAuthSession(accessToken: token).cookieHeader()

        try await Self.withIsolatedCookieCache(directory) {
            let reads = LockIsolated(0)
            let first = try await Self.withReadableKeychain(reads: reads) {
                try await probe.resolveSession { cookieHeader, _ in cookieHeader }
            }
            #expect(first == expected)
            #expect(reads.value == 1)

            // The status and cost fetches of later refreshes, including after a restart reloads the file.
            let restarted = try Self.probe(
                appAuthStore: CursorAppAuthStore(dbPath: directory.appendingPathComponent("state.vscdb").path),
                sessionStore: CursorSessionStore(fileURL: directory.appendingPathComponent("session.json")))
            for probe in [probe, probe, restarted] {
                let header = try await Self.withKeychainForbidden {
                    try await probe.resolveSession { cookieHeader, _ in cookieHeader }
                }
                #expect(header == expected)
            }
        }
        #expect(await store.getCookies().contains(where: CursorAppAuthSession.isPersistedCookie))
    }

    @Test
    func `locked read of a changed token keeps the saved login without using it`() async throws {
        let directory = Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = CursorSessionStore(fileURL: directory.appendingPathComponent("session.json"))
        let saved = try CursorAppAuthSession(
            accessToken: makeCursorAppAuthToken(subject: "auth0|old-account"),
            encryptedTokenFingerprint: "old")
        await store.persistAppSession(saved)
        let probe = Self.probe(
            appAuthStore: CursorAppAuthSessionProviderStub(session: CursorAppAuthSession(
                accessToken: "",
                encryptedTokenFingerprint: "new")),
            sessionStore: store)

        try await Self.withIsolatedCookieCache(directory) {
            do {
                _ = try await probe.resolveSession { _, _ in
                    Issue.record("The saved login may belong to another account")
                    return ""
                }
                Issue.record("Expected a Keychain access error")
            } catch CursorStatusProbeError.appSessionKeychainAccessRequired {}
        }
        let cookies = await store.getCookies()
        #expect(cookies.compactMap(CursorAppAuthSession.from(persistedCookie:)) == [saved])
    }

    @Test
    func `rejected saved login is removed`() async throws {
        let directory = Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let envelope = try Keychain.envelope(makeCursorAppAuthToken())
        let saved = try #require(try Keychain.withKeychain(accounts: ["Cursor Key"]) { try Keychain.load(envelope) })
        let store = CursorSessionStore(fileURL: directory.appendingPathComponent("session.json"))
        await store.persistAppSession(saved)
        let probe = try Self.probe(
            appAuthStore: CursorAppAuthStore(dbPath: Self.makeDatabase(envelope, in: directory)),
            sessionStore: store)

        try await Self.withIsolatedCookieCache(directory) {
            do {
                let _: String = try await Self.withKeychainForbidden {
                    try await probe.resolveSession { _, _ in throw CursorStatusProbeError.notLoggedIn }
                }
                Issue.record("Expected no session to remain")
            } catch CursorStatusProbeError.noSessionCookie {}
        }
        #expect(await store.getCookies().isEmpty)
    }

    @Test(arguments: [
        "https://api.workos.com/user_management/authorize?client_id=synthetic",
        "https://WORKOS.com/authorize",
    ])
    func `WorkOS authorize redirects count as signed out`(location: String) {
        #expect(CursorStatusProbeError.isLoginRedirect(Self.response(statusCode: 307, location: location)))
    }

    @Test(arguments: [
        (307, "https://cursor.com/api/usage-summary"),
        (307, "/api/auth/callback"),
        (307, "https://workos.com.example.test/authorize"),
        (307, "https://api.workos.com/user_management/users"),
        (200, "https://api.workos.com/user_management/authorize"),
        (500, "https://api.workos.com/user_management/authorize"),
    ])
    func `other responses are not login redirects`(statusCode: Int, location: String) {
        #expect(!CursorStatusProbeError.isLoginRedirect(Self.response(statusCode: statusCode, location: location)))
    }

    @Test
    func `redirect without a location is not a login redirect`() throws {
        let response = try #require(HTTPURLResponse(
            url: URL(fileURLWithPath: "/"),
            statusCode: 307,
            httpVersion: nil,
            headerFields: nil))
        #expect(!CursorStatusProbeError.isLoginRedirect(response))
    }

    @Test
    func `login redirect signs out both the cost and usage requests`() async {
        let transport = ProviderHTTPTransportStub { _ in
            (Data(), Self.response(
                statusCode: 307,
                location: "https://api.workos.com/user_management/authorize?client_id=synthetic"))
        }

        do {
            _ = try await CursorUsageEventsFetcher(transport: transport)
                .fetchUsage(cookieHeader: "WorkosCursorSessionToken=synthetic", since: nil, until: nil)
            Issue.record("Expected the cost request to report signed out")
        } catch CursorStatusProbeError.notLoggedIn {
        } catch {
            Issue.record("Unexpected cost error: \(error)")
        }

        do {
            _ = try await CursorStatusProbe(browserDetection: BrowserDetection(cacheTTL: 0), urlSession: transport)
                .fetchWithCookieHeader("WorkosCursorSessionToken=synthetic")
            Issue.record("Expected the usage request to report signed out")
        } catch CursorStatusProbeError.notLoggedIn {
        } catch {
            Issue.record("Unexpected usage error: \(error)")
        }
    }

    // MARK: - Helpers

    private static func decrypted(_ token: String) throws -> CursorAppAuthSession {
        let envelope = try Keychain.envelope(token)
        return try #require(try Keychain.withKeychain(accounts: ["Cursor Key"]) { try Keychain.load(envelope) })
    }

    private static func probe(
        appAuthStore: any CursorAppAuthSessionProviding,
        sessionStore: CursorSessionStore) -> CursorStatusProbe
    {
        CursorStatusProbe(
            browserDetection: BrowserDetection(cacheTTL: 0),
            browserCookieImportOrder: [],
            appAuthStore: appAuthStore,
            sessionStore: sessionStore,
            persistAppAuthSession: { await sessionStore.persistAppSession($0) },
            conditionalMutationCoordinator: CookieHeaderCache.ConditionalMutationCoordinator())
    }

    private static func response(statusCode: Int, location: String) -> HTTPURLResponse {
        HTTPURLResponse(
            url: URL(fileURLWithPath: "/"),
            statusCode: statusCode,
            httpVersion: nil,
            headerFields: ["Location": location])!
    }

    private static func temporaryDirectory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("cursor-saved-session-\(UUID().uuidString)")
    }

    /// `withDatabase` removes its file when the closure returns, so async callers need their own copy.
    private static func makeDatabase(_ token: String, in directory: URL) throws -> String {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let copy = directory.appendingPathComponent("state.vscdb").path
        try Keychain.withDatabase(token) { try FileManager.default.copyItem(atPath: $0, toPath: copy) }
        return copy
    }

    private static func withIsolatedCookieCache<T>(
        _ directory: URL,
        operation: () async throws -> T) async throws -> T
    {
        try await KeychainCacheStore.withServiceOverrideForTesting("cursor-saved-session-\(UUID())") {
            try await KeychainCacheStore.withImplicitTestStoreForTesting {
                try await CookieHeaderCache.withLegacyBaseURLOverrideForTesting(
                    directory.appendingPathComponent("legacy"),
                    operation: operation)
            }
        }
    }

    private static func withKeychainForbidden<T>(operation: () throws -> T) rethrows -> T {
        try KeychainAccessGate.withTaskOverrideForTesting(false) {
            try KeychainAccessPreflight.withCheckGenericPasswordOverrideForTesting { _, _ in
                Issue.record("A saved login must not inspect the Keychain item")
                return .notFound
            } operation: {
                try ChromiumSafeStorage.$readOverrideForTesting.withValue({ _ in
                    Issue.record("A saved login must not read the Keychain secret")
                    return (errSecItemNotFound, nil)
                }, operation: operation)
            }
        }
    }

    private static func withKeychainForbidden<T>(operation: () async throws -> T) async rethrows -> T {
        try await KeychainAccessGate.withTaskOverrideForTesting(false) {
            try await KeychainAccessPreflight.withCheckGenericPasswordOverrideForTesting { _, _ in
                Issue.record("A saved login must not inspect the Keychain item")
                return .notFound
            } operation: {
                try await ChromiumSafeStorage.$readOverrideForTesting.withValue({ _ in
                    Issue.record("A saved login must not read the Keychain secret")
                    return (errSecItemNotFound, nil)
                }, operation: operation)
            }
        }
    }

    private static func withReadableKeychain<T>(
        reads: LockIsolated<Int>,
        operation: () async throws -> T) async rethrows -> T
    {
        try await KeychainAccessGate.withTaskOverrideForTesting(false) {
            try await KeychainAccessPreflight.withCheckGenericPasswordOverrideForTesting { _, _ in
                KeychainAccessPreflight.Outcome.allowed
            } operation: {
                try await ChromiumSafeStorage.$readOverrideForTesting.withValue({ _ in
                    reads.setValue(reads.value + 1)
                    return (errSecSuccess, Data(Keychain.password.utf8))
                }, operation: operation)
            }
        }
    }
}
