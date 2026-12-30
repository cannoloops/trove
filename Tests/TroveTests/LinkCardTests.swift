import Testing
@testable import Trove

@MainActor @Suite struct LinkCardTests {
    @Test func maskedLinkHidesQueryAndFragment() {
        #expect(Flags.withoutQuery("https://bob:<PASSWORD_1>@example.com/a/b?session=abc123&code=xyz") == "https://bob:<PASSWORD_1>@example.com/a/b")
        #expect(Flags.withoutQuery(" https://example.com/reset/<TOKEN_1>#access=abc\n") == "https://example.com/reset/<TOKEN_1>")
        #expect(Flags.withoutQuery("https://example.com/a") == "https://example.com/a")
    }
}
