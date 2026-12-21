import Foundation
import Testing
@testable import bergr

struct StarterTemplatesTests {
    @Test func scriptKeepsWhatIsThere() {
        let script = StarterTemplates.script
        #expect(script.contains("set -C"))
        for t in StarterTemplates.all {
            #expect(script.contains("if [ -e \"$d/\(t.name).md\" ]; then echo 'kept \(t.name)'"))
        }
        // For running it by hand in a scratch folder (TEST_RUNNER_BERGR_SHOTS=<folder>).
        if let folder = ProcessInfo.processInfo.environment["BERGR_SHOTS"] {
            try? script.write(toFile: folder + "/starter.sh", atomically: true, encoding: .utf8)
        }
    }

    @Test func reviewersCannotEdit() {
        for t in StarterTemplates.all where t.name.hasSuffix("reviewer") {
            #expect(t.options.contains("read-only") || t.options.contains("disallowedTools")
                || t.options.contains("--mode plan"))
        }
    }

    @Test func readsWhatWasAdded() {
        #expect(StarterTemplates.added("added codex-worker\nkept codex-reviewer\nadded agy-worker\n") == ["codex-worker", "agy-worker"])
        #expect(StarterTemplates.added("").isEmpty)
    }
}
