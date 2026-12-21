import Foundation
import Testing
@testable import HerdrKit

private func term(_ address: String, parent: String? = nil, labels: [String: String] = [:], name: String? = nil) throws -> Terminal {
    var json: [String: Any] = ["address": address, "argv": ["sh"], "cwd": "/", "state": "live", "labels": labels]
    if let parent { json["parent"] = parent }
    if let name { json["name"] = name }
    return try JSONDecoder().decode(Terminal.self, from: JSONSerialization.data(withJSONObject: json))
}

@Test func childrenGoUnderShownParents() throws {
    let split = TerminalFamilies.split([try term("t1"), try term("t2", parent: "t1"), try term("t3", parent: "t9"), try term("t4")])
    #expect(split.top.map(\.address) == ["t1", "t3", "t4"])
    #expect(split.children["t1"]?.map(\.address) == ["t2"])
    #expect(split.children["t9"] == nil)
    #expect(TerminalFamilies.note(1) == "1 helper running")
    #expect(TerminalFamilies.note(2) == "2 helpers running")
}

@Test func taskLabelNamesTheTerminal() throws {
    #expect(try term("t2", labels: ["task": "review"], name: "codex").displayName == "review")
    #expect(try term("t2", name: "codex").displayName == "codex")
}
