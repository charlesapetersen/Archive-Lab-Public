import Testing
@testable import archivesuite

struct ClientSetupTests {
    @Test func shellPreviewQuotesLiteralApostrophesInUnicodePaths() {
        #expect(ClientSetup.shellQuote("Editor's Café") == #"'Editor'\''s Café'"#)
        #expect(ClientSetup.shellQuote("Letters '\u{0301} revised") == #"'Letters '\''"# + "\u{0301} revised'")
    }
}
