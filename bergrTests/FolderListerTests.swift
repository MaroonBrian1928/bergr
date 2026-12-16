import Testing
@testable import bergr

struct FolderListerTests {
    @Test func foldersFirstThenNames() {
        let out = "BERGR:ok\nf\t3\tb.txt\nd\t\tsrc\nf\t0\t.env\nd\t\tApp\n"
        guard case .entries(let e, let truncated) = FolderLister.parse(out) else { Issue.record("not parsed"); return }
        #expect(!truncated)
        #expect(e.map(\.name) == ["App", "src", ".env", "b.txt"])
        #expect(e[3].size == 3 && e[2].hidden)
    }

    @Test func missingFolder() {
        #expect(FolderLister.parse("BERGR:notfound\n") == .notFound)
    }

    @Test func folderTravelsAsOneQuotedArgument() {
        let cmd = FolderLister.command("/tmp/it's; rm -rf ~")
        #expect(cmd.hasSuffix(" sh '/tmp/it'\\''s; rm -rf ~'"))
    }
}
