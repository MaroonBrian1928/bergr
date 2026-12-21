import Foundation

/// `terminal.send`'s server-side guard: only type if the status is exactly this.
public enum SendGuard: String, Encodable, Sendable {
    case idle, working
}

/// `terminal.send`: pastes text and presses Enter. Never forced: a blocked program refuses it.
public struct SendRequest: Encodable, Sendable, Equatable {
    public var terminal: String
    public var text: String
    public var guardStatus: SendGuard?

    public init(terminal: String, text: String, if guardStatus: SendGuard?) {
        self.terminal = terminal
        self.text = text
        self.guardStatus = guardStatus
    }

    enum CodingKeys: String, CodingKey {
        case terminal, text, guardStatus = "if"
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(terminal, forKey: .terminal)
        try c.encode(text, forKey: .text)
        try c.encodeIfPresent(guardStatus, forKey: .guardStatus)
    }
}

public struct SendResult: Decodable, Sendable, Equatable {
    /// The turn when the text went in.
    public var turn: UInt64
    /// The program's status word then (nil: it never said).
    public var status: String?
    /// Whether it went working within a few seconds; nil when it doesn't report status.
    public var started: Bool?

    public init(turn: UInt64, status: String? = nil, started: Bool? = nil) {
        self.turn = turn
        self.status = status
        self.started = started
    }
}

extension HerdrClient {
    /// Types a message into a terminal (`terminal.send`), only if its status is `guard`.
    public func send(_ request: SendRequest) async throws -> SendResult {
        try await call("terminal.send", request)
    }
}
