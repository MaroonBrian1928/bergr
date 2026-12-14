import Foundation

/// What `wrapped.py` prints for one machine, and the sum across machines.
struct WrappedStats: Codable, Equatable {
    struct Day: Codable, Equatable { let date: String; let count: Int }
    struct Streak: Codable, Equatable { let days: Int; let start: String; let end: String }
    struct Project: Codable, Equatable {
        let path: String; let prompts: Int; let sessions: Int
        var months: [Int]? = nil
    }
    /// A real prompt, quoted on the cards.
    struct Quote: Codable, Equatable {
        let date: String; var time: String? = nil; let text: String
        var minutes: Int { time.flatMap { t in Int(t.prefix(2)).map { $0 * 60 + (Int(t.suffix(2)) ?? 0) } } ?? 0 }
    }
    struct Quotes: Codable, Equatable {
        var days: [String: [Quote]] = [:]
        var late: Quote?
        var last: Quote?
    }
    struct Tokens: Codable, Equatable {
        var input = 0, output = 0, cache_read = 0, cache_write = 0
        var total: Int { input + output + cache_read + cache_write }
    }
    struct Prompts: Codable, Equatable {
        var total = 0
        var by_agent: [String: Int] = [:]
        var by_month: [String: Int] = [:]
        var by_weekday = Array(repeating: 0, count: 7)
        var by_hour = Array(repeating: 0, count: 24)
        var by_day: [String: Int] = [:]
        var images = 0
        var first: Quote?
        /// Prompts in a known project (the project list is only the top few).
        var in_projects: Int?
        /// Prompts per agent per month.
        var by_agent_month: [String: [Int]]?
    }
    /// One prompt's turn: how many tool calls it set off, how long it took.
    struct Turn: Codable, Equatable { var calls: Int?; var minutes: Double?; let date: String; let agent: String }
    struct Turns: Codable, Equatable { var most_calls: Turn?; var longest: Turn? }
    /// The project picked back up after the longest break.
    struct Comeback: Codable, Equatable { let project: String; let days: Int; let back: String }
    /// The file edited on the most different days.
    struct ReturnFile: Codable, Equatable { let path: String; let days: Int }

    struct Repeat: Codable, Equatable { let text: String; let count: Int }
    struct File: Codable, Equatable { let path: String; let edits: Int }
    /// The personal ones: manners, habits, what the agents got done.
    struct Fun: Codable, Equatable {
        var chars = 0, words = 0, please = 0, thanks = 0, swears = 0, questions = 0, affirmations = 0
        var top_affirmation: String?
        var repeated: [Repeat] = []
        var programs: [String: Int] = [:]
        var files_edited = 0
        var top_file: File?
        var lines_written = 0, commits = 0, interrupts = 0
        var agent_hours = 0.0
    }

    var year: Int
    var fun = Fun()
    var quotes = Quotes()
    /// Stock phrases in the agents' own replies: agent -> phrase -> count.
    var slop: [String: [String: Int]] = [:]
    /// Replies read per agent, for the slop counts.
    var replies: [String: Int] = [:]
    /// Short prompt samples per project folder (only for the opt-in themes).
    var samples: [String: [String]] = [:]
    var hosts: [String] = []
    var prompts = Prompts()
    var projects: [Project] = []
    var slash_commands: [String: Int] = [:]
    var tools: [String: Int] = [:]
    var subagents = 0
    var tokens: [String: Tokens] = [:]
    var turns = Turns()
    var comeback: Comeback?
    var return_file: ReturnFile?

    private enum CodingKeys: String, CodingKey { case year, host, hosts, prompts, projects, slash_commands, tools, subagents, tokens, fun, samples, quotes, slop, replies, turns, comeback, return_file }
    private struct TokenBox: Codable { let by_model: [String: Tokens] }

    init(year: Int) { self.year = year }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        year = try c.decode(Int.self, forKey: .year)
        hosts = try c.decodeIfPresent([String].self, forKey: .hosts)
            ?? [try c.decodeIfPresent(String.self, forKey: .host) ?? "?"]
        prompts = try c.decode(Prompts.self, forKey: .prompts)
        projects = try c.decode([Project].self, forKey: .projects)
        slash_commands = try c.decode([String: Int].self, forKey: .slash_commands)
        tools = try c.decode([String: Int].self, forKey: .tools)
        subagents = try c.decode(Int.self, forKey: .subagents)
        tokens = try c.decode(TokenBox.self, forKey: .tokens).by_model
        fun = try c.decodeIfPresent(Fun.self, forKey: .fun) ?? Fun()
        samples = (try? c.decodeIfPresent([String: [String]].self, forKey: .samples)) ?? [:]
        quotes = (try? c.decodeIfPresent(Quotes.self, forKey: .quotes)) ?? Quotes()
        slop = (try? c.decodeIfPresent([String: [String: Int]].self, forKey: .slop)) ?? [:]
        replies = (try? c.decodeIfPresent([String: Int].self, forKey: .replies)) ?? [:]
        turns = (try? c.decodeIfPresent(Turns.self, forKey: .turns)) ?? Turns()
        comeback = try? c.decodeIfPresent(Comeback.self, forKey: .comeback)
        return_file = try? c.decodeIfPresent(ReturnFile.self, forKey: .return_file)
    }

    /// Saved in the same shape `wrapped.py` prints (with every machine's name).
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(year, forKey: .year)
        try c.encode(hosts, forKey: .hosts)
        try c.encode(prompts, forKey: .prompts)
        try c.encode(projects, forKey: .projects)
        try c.encode(slash_commands, forKey: .slash_commands)
        try c.encode(tools, forKey: .tools)
        try c.encode(subagents, forKey: .subagents)
        try c.encode(TokenBox(by_model: tokens), forKey: .tokens)
        try c.encode(fun, forKey: .fun)
        try c.encode(samples, forKey: .samples)
        try c.encode(quotes, forKey: .quotes)
        try c.encode(slop, forKey: .slop)
        try c.encode(replies, forKey: .replies)
        try c.encode(turns, forKey: .turns)
        try c.encodeIfPresent(comeback, forKey: .comeback)
        try c.encodeIfPresent(return_file, forKey: .return_file)
    }

    /// The script's JSON line (a login banner or the launcher's `need-source` may come first).
    static func parse(_ output: String) -> WrappedStats? {
        output.split(whereSeparator: \.isNewline).reversed().lazy
            .compactMap { try? JSONDecoder().decode(WrappedStats.self, from: Data($0.utf8)) }.first
    }

    /// Several machines' years as one.
    static func merged(_ parts: [WrappedStats], year: Int) -> WrappedStats {
        var m = WrappedStats(year: year)
        func add(_ a: inout [String: Int], _ b: [String: Int]) { a.merge(b, uniquingKeysWith: +) }
        for p in parts {
            m.hosts += p.hosts
            m.prompts.total += p.prompts.total
            m.prompts.images += p.prompts.images
            m.prompts.in_projects = (m.prompts.in_projects ?? 0) + (p.prompts.in_projects ?? p.projects.reduce(0) { $0 + $1.prompts })
            for (agent, months) in p.prompts.by_agent_month ?? [:] {
                var sum = m.prompts.by_agent_month?[agent] ?? Array(repeating: 0, count: 12)
                for i in 0..<min(12, months.count) { sum[i] += months[i] }
                m.prompts.by_agent_month = (m.prompts.by_agent_month ?? [:]).merging([agent: sum]) { $1 }
            }
            if let t = p.turns.most_calls, (t.calls ?? 0) > (m.turns.most_calls?.calls ?? 0) { m.turns.most_calls = t }
            if let t = p.turns.longest, (t.minutes ?? 0) > (m.turns.longest?.minutes ?? 0) { m.turns.longest = t }
            if let c = p.comeback, c.days > (m.comeback?.days ?? 0) { m.comeback = c }
            if let f = p.return_file, f.days > (m.return_file?.days ?? 0) { m.return_file = f }
            add(&m.prompts.by_agent, p.prompts.by_agent)
            add(&m.prompts.by_month, p.prompts.by_month)
            add(&m.prompts.by_day, p.prompts.by_day)
            for i in 0..<7 where i < p.prompts.by_weekday.count { m.prompts.by_weekday[i] += p.prompts.by_weekday[i] }
            for i in 0..<24 where i < p.prompts.by_hour.count { m.prompts.by_hour[i] += p.prompts.by_hour[i] }
            add(&m.slash_commands, p.slash_commands)
            add(&m.tools, p.tools)
            m.subagents += p.subagents
            m.projects += p.projects
            m.samples.merge(p.samples) { $0 + $1 }
            for (agent, phrases) in p.slop { m.slop[agent, default: [:]].merge(phrases, uniquingKeysWith: +) }
            add(&m.replies, p.replies)
            if let f = p.prompts.first, (f.date, f.time ?? "") < (m.prompts.first?.date ?? "9999", m.prompts.first?.time ?? "") { m.prompts.first = f }
            m.quotes.days.merge(p.quotes.days) { ($0 + $1).sorted { ($0.time ?? "") < ($1.time ?? "") } }
            if let l = p.quotes.late, l.minutes > (m.quotes.late?.minutes ?? -1) { m.quotes.late = l }
            if let l = p.quotes.last, (l.date, l.time ?? "") > (m.quotes.last?.date ?? "", m.quotes.last?.time ?? "") { m.quotes.last = l }
            let f = p.fun
            m.fun.chars += f.chars; m.fun.words += f.words; m.fun.please += f.please; m.fun.thanks += f.thanks
            m.fun.swears += f.swears; m.fun.questions += f.questions; m.fun.affirmations += f.affirmations
            m.fun.top_affirmation = m.fun.top_affirmation ?? f.top_affirmation
            m.fun.repeated += f.repeated
            add(&m.fun.programs, f.programs)
            m.fun.files_edited += f.files_edited
            if let t = f.top_file, t.edits > (m.fun.top_file?.edits ?? 0) { m.fun.top_file = t }
            m.fun.lines_written += f.lines_written; m.fun.commits += f.commits; m.fun.interrupts += f.interrupts
            m.fun.agent_hours += f.agent_hours
            for (model, t) in p.tokens {
                var s = m.tokens[model] ?? Tokens()
                s.input += t.input; s.output += t.output; s.cache_read += t.cache_read; s.cache_write += t.cache_write
                m.tokens[model] = s
            }
        }
        // The same repository on two machines is one project (same folder name), as is a phrase.
        var byName: [String: Project] = [:], order: [String] = []
        for p in m.projects {
            let name = (p.path as NSString).lastPathComponent
            guard var q = byName[name] else { byName[name] = p; order.append(name); continue }
            var months = q.months ?? Array(repeating: 0, count: 12)
            for (i, n) in (p.months ?? []).enumerated() where i < 12 { months[i] += n }
            q = Project(path: q.path, prompts: q.prompts + p.prompts, sessions: q.sessions + p.sessions,
                        months: q.months == nil && p.months == nil ? nil : months)
            byName[name] = q
        }
        m.projects = order.compactMap { byName[$0] }.sorted { $0.prompts > $1.prompts }
        var phrases: [String: Int] = [:]
        for r in m.fun.repeated { phrases[r.text, default: 0] += r.count }
        m.fun.repeated = phrases.map { Repeat(text: $0.key, count: $0.value) }.sorted { ($0.count, $1.text) > ($1.count, $0.text) }
        return m
    }

    var busiestDay: Day? {
        prompts.by_day.max { ($0.value, $1.key) < ($1.value, $0.key) }.map { Day(date: $0.key, count: $0.value) }
    }

    /// Recomputed from the merged days, since streaks don't add across machines.
    var longestStreak: Streak? {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; f.locale = Locale(identifier: "en_US_POSIX")
        let days = prompts.by_day.filter { $0.value > 0 }.keys.sorted().compactMap { f.date(from: $0) }
        var best: (Date, Date, Int)?, run: (Date, Date, Int)?
        for d in days {
            if let r = run, Calendar.current.dateComponents([.day], from: r.1, to: d).day == 1 {
                run = (r.0, d, r.2 + 1)
            } else { run = (d, d, 1) }
            if best == nil || run!.2 > best!.2 { best = run }
        }
        return best.map { Streak(days: $0.2, start: f.string(from: $0.0), end: f.string(from: $0.1)) }
    }

    /// Every agent's stock phrases added up, most used first (the em dash apart: it's punctuation).
    var slopTotals: [(String, Int)] {
        var all: [String: Int] = [:]
        for phrases in slop.values { all.merge(phrases, uniquingKeysWith: +) }
        return all.filter { $0.key != "em dash" && $0.value > 0 }.sorted { ($0.value, $1.key) > ($1.value, $0.key) }
    }

    /// Which agent led each month, as runs ("Codex" Feb–Apr, "Claude" Jun–Dec), but only when
    /// that's a story: at least two agents each led two or more busy months. A year with one
    /// agent nearly throughout is not shown.
    var agentEras: [(agent: String, from: Int, to: Int)]? {
        guard let months = prompts.by_agent_month, months.count > 1 else { return nil }
        var leaders: [(Int, String)] = []
        for i in 0..<12 {
            let counts = months.map { ($0.key, i < $0.value.count ? $0.value[i] : 0) }
            let total = counts.reduce(0) { $0 + $1.1 }
            guard total >= 20, let lead = counts.max(by: { ($0.1, $1.0) < ($1.1, $0.0) }) else { continue }
            leaders.append((i, lead.0))
        }
        let led = Dictionary(grouping: leaders, by: \.1).mapValues(\.count)
        guard led.values.filter({ $0 >= 2 }).count >= 2 else { return nil }
        var runs: [(agent: String, from: Int, to: Int)] = []
        for (i, a) in leaders {
            if let last = runs.last, last.agent == a { runs[runs.count - 1].to = i } else { runs.append((a, i, i)) }
        }
        // A single stray month inside another agent's run is noise, not an era.
        runs = runs.filter { $0.to > $0.from || runs.count <= 2 }
        var merged: [(agent: String, from: Int, to: Int)] = []
        for r in runs {
            if let last = merged.last, last.agent == r.agent { merged[merged.count - 1].to = r.to } else { merged.append(r) }
        }
        return merged.count >= 2 ? merged : nil
    }

    var peakHour: Int? { prompts.total == 0 ? nil : prompts.by_hour.indices.max { prompts.by_hour[$0] < prompts.by_hour[$1] } }
    var busiestMonth: String? { prompts.by_month.filter { $0.value > 0 }.max { $0.value < $1.value }?.key }

    func top(_ d: [String: Int], _ n: Int) -> [(String, Int)] {
        d.sorted { ($0.value, $1.key) > ($1.value, $0.key) }.prefix(n).map { ($0.key, $0.value) }
    }
}
