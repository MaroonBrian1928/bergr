import ImageIO
import SwiftUI
import UniformTypeIdentifiers

/// The year in review as one continuous scroll, in three layers that move at different speeds:
/// the ground color, which blends from section to section; the year itself, one dot per day,
/// which flies into a new formation for each section (the year, a burst around one day, the
/// streak, a clock of the hours, the projects' shares, falling rain); and giant type on top.
/// Sections without data are left out.
struct WrappedStory: View {
    let stats: WrappedStats
    let themes: WrappedThemes?

    // No state here: the sections and the days are built once per stats, not on every scroll frame.
    var body: some View {
        StoryScroll(stats: stats, themes: themes, sections: WrappedSections.make(stats, themes: themes), days: YearField.days(stats))
    }
}

/// The scroll and what follows it.
private struct StoryScroll: View {
    let stats: WrappedStats
    let themes: WrappedThemes?
    let sections: [WrappedSection]
    let days: [Int]
    /// Where the color and the dots are: they follow the scroll on a slow spring of their own, so a
    /// quick flick still reads as one deliberate move instead of a fast-forward.
    @State private var backdrop: Double = 0
    /// Where the ground color is: a quicker spring, so each section's text (its own ink) never
    /// lands on the previous section's color.
    @State private var ground: Double = 0
    /// The section most on screen (for the navigation bar's colors); changes only between sections.
    @State private var current = 0
    @State private var position: Int?
    @State private var sharing = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            Ground(sections: sections, progress: ground)
                .ignoresSafeArea()
                .allowsHitTesting(false)
            Dots(days: days, sections: sections, progress: backdrop)
                .ignoresSafeArea()
                .allowsHitTesting(false)
            Grain().ignoresSafeArea().allowsHitTesting(false)
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(sections.indices, id: \.self) { i in
                        SectionView(section: sections[i])
                            .containerRelativeFrame(.vertical)
                            .id(i)
                    }
                }
                .scrollTargetLayout()
            }
            .scrollPosition(id: $position)
            .scrollIndicators(.hidden)
            .scrollTargetBehavior(.paging)
            .scrollEdgeEffectHidden(true, for: .all)
            .ignoresSafeArea()
            .onScrollGeometryChange(for: Double.self) { g in
                g.containerSize.height > 0 ? Double(g.contentOffset.y + g.contentInsets.top) / g.containerSize.height : 0
            } action: { _, value in
                let progress = max(0, min(Double(max(sections.count - 1, 0)), value))
                let nearest = Int(progress.rounded())
                if nearest != current { current = nearest }
                if reduceMotion {
                    backdrop = progress
                    ground = progress
                } else {
                    withAnimation(.spring(duration: 1.6, bounce: 0)) { backdrop = progress }
                    withAnimation(.spring(duration: 0.45, bounce: 0)) { ground = progress }
                }
            }
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("Share", systemImage: "square.and.arrow.up") { sharing = true }
                    .accessibilityIdentifier("wrapped-share")
            }
        }
        .sheet(isPresented: $sharing) {
            WrappedShareSheet(stats: stats, sections: sections, days: days, current: current, themes: themes)
        }
        #if os(iOS)
        .toolbarBackground(.hidden, for: .navigationBar)
        .toolbarColorScheme(sections.indices.contains(current) && sections[current].ink == WrappedSections.black ? .light : .dark,
                            for: .navigationBar)
        #endif
        #if DEBUG
        // Design checks: `BERGR_WRAPPED_BEAT=<n>` opens on section n.
        .task {
            guard let n = ProcessInfo.processInfo.environment["BERGR_WRAPPED_BEAT"].flatMap(Int.init) else { return }
            try? await Task.sleep(for: .milliseconds(300))
            position = n
        }
        #endif
    }
}

// MARK: - Sections

/// The formation the year's dots take under a section.
enum Focus: Equatable {
    /// The whole year, bright.
    case year
    /// The year bursts outward from one swollen, glowing day.
    case day(Int)
    /// A run of days lit; the rest dims.
    case span(Int, Int)
    /// The dots gather on 24 spokes, long where that hour was busy.
    case clock([Int], peak: Int)
    /// A waffle of the year in the projects' shares, the biggest brightest.
    case shares([Double])
    /// The dots fall like rain.
    case rain
    /// A faint scattered texture.
    case texture

    /// Whether the dots fill the top of the screen (the text goes under them).
    var isPicture: Bool { self != .texture && self != .rain }
}

struct WrappedSection {
    let ground: Color
    let ink: Color
    let accent: Color
    let focus: Focus
    let content: AnyView
}

enum WrappedSections {
    private static func hex(_ v: UInt32) -> Color {
        Color(red: Double(v >> 16 & 0xff) / 255, green: Double(v >> 8 & 0xff) / 255, blue: Double(v & 0xff) / 255)
    }
    // Saturated grounds, each with the ink that reads on it and an accent for the dots.
    static let black = hex(0x0A0A10), white = Color.white
    static let lime = hex(0xC8F53A), cobalt = hex(0x2233D6), blush = hex(0xFFB8DA), forest = hex(0x0E4A2C)
    static let magenta = hex(0xD3215F), sun = hex(0xFFE04A), midnight = hex(0x0B1030), cyan = hex(0x72E4FF)
    static let orange = hex(0xFF5B1E), violet = hex(0x5A2BDF), acid = hex(0xEFE53C)
    static let cream = hex(0xF2EBDD), teal = hex(0x0B6E66), red = hex(0xD42A1F), peach = hex(0xFF9F7A)
    /// Opacity of each project's dots and swatch, biggest first.
    static let shareLevels: [Double] = [1, 0.66, 0.44, 0.3, 0.2]

    static func make(_ s: WrappedStats, themes: WrappedThemes?) -> [WrappedSection] {
        var out: [WrappedSection] = []
        func add<V: View>(_ ground: Color, _ ink: Color, _ accent: Color, _ focus: Focus, @ViewBuilder _ v: () -> V) {
            out.append(WrappedSection(ground: ground, ink: ink, accent: accent, focus: focus,
                                      content: AnyView(VStack(alignment: .leading, spacing: 0) { v() })))
        }
        let f = s.fun

        add(black, white, lime, .year) {
            Lede("Your \(String(s.year)) with your agents")
            Count(s.prompts.total)
            Headline("prompts. Every dot is a day.")
            let agents = s.top(s.prompts.by_agent, 3).filter { $0.1 > 0 }
            if agents.count > 1 {
                Text(agents.map { "\(WrappedFormat.agent($0.0)) \($0.1.formatted())" }.joined(separator: "  ·  "))
                    .font(.subheadline.weight(.semibold)).opacity(0.75).padding(.top, 14).depth(110)
            }
        }
        if let first = s.prompts.first, let i = YearField.index(first.date) {
            add(cobalt, white, blush, .day(i)) {
                Lede("It started \(WrappedFormat.day(first.date))")
                Said(first.text, big: true)
            }
        }
        if let streak = s.longestStreak, streak.days > 2,
           let a = YearField.index(streak.start), let b = YearField.index(streak.end) {
            add(forest, white, lime, .span(a, b)) {
                Lede("\(WrappedFormat.day(streak.start)) – \(WrappedFormat.day(streak.end))")
                Count(streak.days)
                Headline("days in a row without a break")
            }
        }
        if let day = s.busiestDay, let i = YearField.index(day.date) {
            let said = Array((s.quotes.days[day.date] ?? []).prefix(1))
            add(magenta, white, sun, .day(i)) {
                Lede(WrappedFormat.weekday(day.date))
                Count(day.count)
                Headline("prompts in one day, your busiest")
                ForEach(said.indices, id: \.self) { j in Said(said[j].text, time: said[j].time).padding(.top, 14) }
            }
        }
        if let peak = s.peakHour, s.prompts.by_hour.count == 24 {
            add(midnight, white, cyan, .clock(s.prompts.by_hour, peak: peak)) {
                Lede(peakLine(peak))
                BigWord(WrappedFormat.hour(peak).replacingOccurrences(of: " ", with: ""))
                Headline("was your hour")
                if let late = s.quotes.late {
                    Said(late.text, time: late.time).padding(.top, 14)
                }
            }
        }
        if let eras = s.agentEras {
            add(cream, black, orange, .texture) {
                Lede("Your agent eras")
                EraRibbon(months: s.prompts.by_agent_month ?? [:], eras: eras)
                Headline(eras.map { "\(WrappedFormat.agent($0.agent)) \(WrappedFormat.months($0.from, $0.to))" }
                    .joined(separator: ", then "))
                    .padding(.top, 20)
            }
        }
        let projects = Array(s.projects.filter { !$0.path.isEmpty }.prefix(5))
        if !projects.isEmpty {
            // Shares of every prompt in a project, so the top five don't add up to all of it.
            let total = Double(max(s.prompts.in_projects ?? 0, projects.reduce(0) { $0 + $1.prompts }, 1))
            var shares = projects.map { Double($0.prompts) / total }
            let rest = max(0, 1 - shares.reduce(0, +))
            if rest > 0.005 { shares.append(rest) }
            add(orange, black, black, .shares(shares)) {
                Lede("Where the work went")
                ProjectList(projects: projects, total: total, rest: rest, line: themes?.projects[WrappedFormat.name(projects[0].path)])
            }
        }
        if let back = s.comeback, let a = YearField.index(back.back), back.days >= 21 {
            add(teal, white, sun, .span(max(0, a - back.days), a)) {
                Lede("The comeback")
                BigWord(WrappedFormat.name(back.project))
                Headline("back after \(back.days) days away, on \(WrappedFormat.day(back.back))")
            }
        }
        if let file = s.return_file, file.days >= 4 {
            add(red, white, sun, .texture) {
                Lede("You kept coming back to")
                BigWord(WrappedFormat.name(file.path), lines: 2)
                Headline("edited on \(file.days) different days")
            }
        }
        if let deep = s.turns.most_calls, let calls = deep.calls, calls >= 20, let i = YearField.index(deep.date) {
            add(cobalt, white, cyan, .day(i)) {
                Lede("One prompt on \(WrappedFormat.day(deep.date)) set off")
                Count(calls)
                Headline("tool calls from \(WrappedFormat.agent(deep.agent)). A rabbit hole.")
            }
        }
        if let wait = s.turns.longest, let minutes = wait.minutes, minutes >= 3 {
            add(peach, black, black, .texture) {
                Lede("Your longest wait")
                BigWord(WrappedFormat.duration(minutes))
                Headline("for one answer from \(WrappedFormat.agent(wait.agent)), on \(WrappedFormat.day(wait.date))")
            }
        }
        if f.lines_written > 0 {
            add(violet, white, lime, .texture) {
                Lede("Your agents wrote")
                Count(f.lines_written)
                Headline("lines of code")
                Facts(items: [(f.files_edited, "files"), (f.commits, "commits"), (Int(f.agent_hours.rounded()), "hours working")]
                    .filter { $0.0 > 0 }).padding(.top, 24).depth(140)
            }
        }
        let slop = s.slopTotals
        if slop.count >= 2 {
            let dashes = s.slop.values.reduce(0) { $0 + ($1["em dash"] ?? 0) }
            add(acid, black, black, .rain) {
                Lede("Your agents' favorite phrases")
                SlopStack(items: Array(slop.prefix(5)))
                if dashes > 0 {
                    Text("And \(dashes.formatted()) em dashes.").font(.title3.weight(.heavy)).padding(.top, 18).depth(160)
                }
            }
        }
        if f.words > 0 {
            add(black, white, lime, .texture) {
                Lede("You wrote back")
                Count(f.words)
                Headline("words, about \(max(1, f.words / 300).formatted()) pages")
                if let phrase = f.repeated.first, phrase.count >= 4 {
                    Text("Most of all: “\(phrase.text)”, \(phrase.count) times")
                        .font(.headline).opacity(0.8).padding(.top, 18).depth(140)
                }
            }
        }
        if let themes, !themes.themes.isEmpty {
            add(violet, white, lime, .texture) {
                Lede("What your year was about")
                ThemeList(themes: Array(themes.themes.prefix(6)))
            }
        }
        if let themes, let persona = themes.persona {
            add(blush, black, magenta, .texture) {
                Lede("This year, you were")
                BigWord(persona.title, lines: 3)
                Text(persona.line).font(.title3).opacity(0.85).padding(.top, 12).depth(120)
            }
        }
        // A long last quote needs the whole screen; a short one sits under its day, bursting.
        let lastDay = s.quotes.last.flatMap { $0.text.count <= 90 ? YearField.index($0.date) : nil }
        add(black, white, lime, lastDay.map(Focus.day) ?? (s.quotes.last == nil ? .year : .texture)) {
            if let last = s.quotes.last {
                Lede("And your last word, so far")
                Said(last.text, big: true)
            }
            BigWord("See you in \(String(s.year + 1)).", lines: 2).padding(.top, 24)
        }
        return out
    }

    private static func peakLine(_ h: Int) -> String {
        switch h {
        case 0..<5: "A night owl"
        case 5..<9: "An early riser"
        case 9..<17: "Business hours"
        case 17..<21: "An evening shift"
        default: "Up late"
        }
    }
}

/// The section's text: under the picture when the dots draw one, else centered.
private struct SectionView: View {
    let section: WrappedSection
    @Environment(\.wrappedStill) private var still
    var body: some View {
        let low = section.focus.isPicture
        VStack(alignment: .leading, spacing: 0) {
            Spacer(minLength: 0)
            section.content
            if !low { Spacer(minLength: 0) }
        }
        .frame(maxWidth: 560, alignment: .leading)
        .padding(.horizontal, 24)
        .padding(.top, low ? 0 : 110)
        .padding(.bottom, low ? 64 : 40)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: low ? .bottom : .center)
        // Its own ink (it fades out before the ground behind it has changed much).
        .foregroundStyle(section.ink)
        // Each text layer moves at its own speed (`depth`); the section as a whole fades. (No blur:
        // blurring a full screen of text every frame is what made the scroll stutter.)
        .scrollTransition(.interactive, axis: .vertical) { view, phase in
            view.opacity(still ? 1 : 1 - abs(phase.value) * 0.85)
        }
    }
}

extension View {
    /// Parallax: moves `points` with the scroll at a section's edge, so layers part as it leaves.
    fileprivate func depth(_ points: CGFloat) -> some View { modifier(Depth(points: points)) }
}

/// Parallax, except in a share image (no scroll there, so it would sit mid-transition).
private struct Depth: ViewModifier {
    let points: CGFloat
    @Environment(\.wrappedStill) private var still
    func body(content: Content) -> some View {
        content.scrollTransition(.interactive, axis: .vertical) { view, phase in
            view.offset(y: still ? 0 : phase.value * points)
        }
    }
}

/// The ground color at a (fractional) section, interpolated frame by frame while it animates.
private struct Ground: View, Animatable {
    let sections: [WrappedSection]
    var progress: Double
    var animatableData: Double {
        get { progress }
        set { progress = newValue }
    }
    var body: some View { Look.at(progress, in: sections).ground }
}

/// The year's dots at a (fractional) section, on their own slower spring.
private struct Dots: View, Animatable {
    let days: [Int]
    let sections: [WrappedSection]
    var progress: Double
    var animatableData: Double {
        get { progress }
        set { progress = newValue }
    }
    var body: some View {
        YearField(days: days, look: Look.at(progress, in: sections), sections: sections, progress: progress)
    }
}

// MARK: - The blended look

/// The colors between two sections, mixed by how far the scroll is between them.
struct Look {
    var ground: Color
    var ink: Color
    var accent: Color

    static func at(_ p: Double, in s: [WrappedSection]) -> Look {
        guard !s.isEmpty else { return Look(ground: .black, ink: .white, accent: .white) }
        let i = min(s.count - 1, Int(p)), j = min(s.count - 1, i + 1)
        let t = eased(p - Double(i))
        return Look(ground: s[i].ground.mix(with: s[j].ground, by: t),
                    ink: s[i].ink.mix(with: s[j].ink, by: t),
                    accent: s[i].accent.mix(with: s[j].accent, by: t))
    }

    static func eased(_ t: Double) -> Double { t * t * (3 - 2 * t) }
}

// MARK: - The year's dots

/// The year's days as dots, sized by that day's prompts. Each section's focus is a formation;
/// between sections each dot flies from one to the next, a little ahead or behind its
/// neighbors, so the picture regroups instead of cross-fading.
private struct YearField: View {
    let days: [Int]
    let look: Look
    let sections: [WrappedSection]
    let progress: Double
    /// One still frame, no timeline (for the share image).
    var still = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    static let perRow = 21

    private struct Dot { var p: CGPoint; var r: CGFloat; var a: Double; var bright: Bool }

    var body: some View {
        let i = min(max(sections.count - 1, 0), Int(progress)), j = min(max(sections.count - 1, 0), i + 1)
        // Only while some rain shows: on the section before it (no scroll yet) none does.
        let t = progress - Double(i)
        let raining = !sections.isEmpty && ((sections[i].focus == .rain && t < 0.999) || (sections[j].focus == .rain && t > 0.001))
        Group {
            if still {
                Canvas { ctx, size in draw(&ctx, size, time: 0) }
            } else {
                TimelineView(.animation(minimumInterval: 1.0 / 60, paused: !raining || reduceMotion)) { timeline in
                    Canvas { ctx, size in
                        draw(&ctx, size, time: reduceMotion ? 0 : timeline.date.timeIntervalSinceReferenceDate)
                    }
                }
            }
        }
        .accessibilityHidden(true)
    }

    private func draw(_ ctx: inout GraphicsContext, _ size: CGSize, time: Double) {
        guard !sections.isEmpty, !days.isEmpty else { return }
        let top = Double(max(1, days.max() ?? 1))
        let i = min(sections.count - 1, Int(progress)), j = min(sections.count - 1, i + 1)
        let t = progress - Double(i)
        let a = sections[i].focus, b = sections[j].focus
        // A glow behind the day that bursts, as it arrives and leaves.
        for (focus, weight) in [(a, 1 - Look.eased(t)), (b, Look.eased(t))] where weight > 0.01 {
            if case let .day(d) = focus, d < days.count {
                let c = place(d, n: days[d], top: top, focus: focus, size: size, time: time).p
                let r = cell(size) * 9
                ctx.fill(Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)),
                         with: .radialGradient(Gradient(colors: [look.accent.opacity(0.45 * weight), .clear]),
                                               center: c, startRadius: 0, endRadius: r))
            }
        }
        // Into and out of the clock the dots turn together like a wheel: around its hub, a full
        // extra turn, slow at both ends. Elsewhere each dot flies on its own.
        let wheel = Self.isClock(a) || Self.isClock(b)
        let hub = clockCenter(size)
        for (d, n) in days.enumerated() {
            // Each dot leaves a little early or late: the stagger is what makes it read as flight.
            let delay = (wheel ? 0.08 : 0.35) * Self.noise(d, 3)
            let local = Look.eased(min(1, max(0, (t - delay) / (wheel ? 0.92 : 0.65))))
            let x = place(d, n: n, top: top, focus: a, size: size, time: time)
            let y = place(d, n: n, top: top, focus: b, size: size, time: time)
            var p = CGPoint(x: x.p.x + (y.p.x - x.p.x) * local, y: x.p.y + (y.p.y - x.p.y) * local)
            if wheel {
                let r1 = hypot(x.p.x - hub.x, x.p.y - hub.y), r2 = hypot(y.p.x - hub.x, y.p.y - hub.y)
                let a1 = atan2(x.p.y - hub.y, x.p.x - hub.x), a2 = atan2(y.p.y - hub.y, y.p.x - hub.x)
                var turn = a2 - a1
                while turn <= -.pi { turn += 2 * .pi }
                while turn > .pi { turn -= 2 * .pi }
                // Turning toward the clock spins forward; leaving it unwinds the same way.
                let angle = a1 + (turn + 2 * .pi) * local
                let radius = r1 + (r2 - r1) * local
                p = CGPoint(x: hub.x + cos(angle) * radius, y: hub.y + sin(angle) * radius)
            }
            let r = x.r + (y.r - x.r) * local, alpha = x.a + (y.a - x.a) * local
            guard alpha > 0.01, r > 0.2 else { continue }
            let bright = local < 0.5 ? x.bright : y.bright
            ctx.fill(Path(ellipseIn: CGRect(x: p.x - r, y: p.y - r, width: r * 2, height: r * 2)),
                     with: .color(bright ? look.accent.opacity(alpha) : look.ink.opacity(alpha * 0.4)))
        }
    }

    /// The year grid's box: the top of the screen, under the navigation bar.
    private func grid(_ size: CGSize) -> CGRect {
        CGRect(x: 24, y: size.height * 0.12, width: size.width - 48, height: size.height * 0.31)
    }
    private func cell(_ size: CGSize) -> CGFloat {
        let rows = CGFloat((days.count + Self.perRow - 1) / Self.perRow)
        let g = grid(size)
        return min(g.width / CGFloat(Self.perRow), g.height / rows)
    }
    private func gridPoint(_ d: Int, _ size: CGSize) -> CGPoint {
        let g = grid(size), c = cell(size)
        let rows = CGFloat((days.count + Self.perRow - 1) / Self.perRow)
        let x0 = g.midX - c * CGFloat(Self.perRow) / 2, y0 = g.midY - c * rows / 2
        return CGPoint(x: x0 + (CGFloat(d % Self.perRow) + 0.5) * c, y: y0 + (CGFloat(d / Self.perRow) + 0.5) * c)
    }

    /// Where one day's dot sits, how big and how bright, in a formation.
    private func place(_ d: Int, n: Int, top: Double, focus: Focus, size: CGSize, time: Double) -> Dot {
        let c = cell(size)
        let weight = CGFloat(n == 0 ? 0.18 : 0.38 + 0.62 * sqrt(Double(n) / top))
        let home = gridPoint(d, size)
        switch focus {
        case .year:
            return Dot(p: home, r: c * 0.5 * weight, a: n == 0 ? 0.5 : 1, bright: n > 0)
        case let .day(i):
            if d == i { return Dot(p: gridPoint(i, size), r: c * 1.6, a: 1, bright: true) }
            // Pushed away from the day, more the closer they were.
            let center = gridPoint(i, size)
            let dx = home.x - center.x, dy = home.y - center.y
            let dist = max(1, sqrt(dx * dx + dy * dy))
            let push = c * 3.2 * max(0, 1 - dist / (c * 14))
            let p = CGPoint(x: home.x + dx / dist * push, y: min(grid(size).maxY + c, home.y + dy / dist * push))
            return Dot(p: p, r: c * 0.42 * weight, a: n == 0 ? 0.2 : 0.4, bright: n > 0)
        case let .span(x, y):
            let lit = (x...y).contains(d)
            return Dot(p: home, r: c * (lit ? 0.48 : 0.42 * weight), a: lit ? 1 : (n == 0 ? 0.18 : 0.26), bright: lit || n > 0)
        case let .clock(hours, peak):
            let center = clockCenter(size)
            let outer = min(size.width * 0.42, size.height * 0.19), inner = outer * 0.2
            let h = d % 24, k = Double(d / 24) / Double(max(1, (days.count - 1) / 24))
            let busiest = Double(max(1, hours.max() ?? 1))
            let reach = (outer - inner) * CGFloat(0.08 + 0.92 * Double(hours[h]) / busiest)
            let angle = Double(h) / 24 * 2 * .pi - .pi / 2
            let radius = inner + reach * CGFloat(k)
            return Dot(p: CGPoint(x: center.x + cos(angle) * radius, y: center.y + sin(angle) * radius),
                       r: h == peak ? 3.4 : 2.6, a: h == peak ? 1 : 0.55, bright: true)
        case let .shares(shares):
            var level = shares.count, sum = 0.0
            let at = Double(d) / Double(days.count)
            for (k, s) in shares.enumerated() { sum += s; if at < sum { level = k; break } }
            let alpha = level < WrappedSections.shareLevels.count ? WrappedSections.shareLevels[level] : 0.12
            return Dot(p: home, r: c * 0.42, a: alpha, bright: true)
        case .rain:
            let speed = 40 + 120 * Self.noise(d, 5)
            let span = size.height + 40
            let y = (Self.noise(d, 2) * span + time * speed).truncatingRemainder(dividingBy: span) - 20
            return Dot(p: CGPoint(x: Self.noise(d, 1) * size.width, y: y), r: 1.5 + 2.5 * weight, a: 0.3, bright: false)
        case .texture:
            let depth = 0.4 + Self.noise(d, 4)
            let span = size.height + 40
            var y = (Self.noise(d, 2) * span - progress * size.height * 0.18 * depth).truncatingRemainder(dividingBy: span)
            if y < 0 { y += span }
            return Dot(p: CGPoint(x: Self.noise(d, 1) * size.width, y: y - 20), r: c * 0.55 * weight * depth, a: 0.13, bright: n > 0)
        }
    }

    private func clockCenter(_ size: CGSize) -> CGPoint { CGPoint(x: size.width / 2, y: size.height * 0.27) }
    private static func isClock(_ f: Focus) -> Bool { if case .clock = f { true } else { false } }

    /// A steady pseudo-random number in 0..<1 for a dot (the same every frame).
    static func noise(_ d: Int, _ salt: Int) -> Double {
        var x = UInt64(truncatingIfNeeded: d &* 2_654_435_761 &+ salt &* 40_503 &+ 1)
        x ^= x >> 13; x &*= 0x5bd1_e995_5bd1_e995; x ^= x >> 15
        return Double(x % 10_000) / 10_000
    }

    /// Day of the year, from 0.
    static func index(_ iso: String) -> Int? {
        let parts = iso.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3, let date = Calendar.current.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2])),
              let n = Calendar.current.ordinality(of: .day, in: .year, for: date) else { return nil }
        return n - 1
    }

    static func days(_ s: WrappedStats) -> [Int] {
        let length = Calendar.current.date(from: DateComponents(year: s.year, month: 6))
            .flatMap { Calendar.current.range(of: .day, in: .year, for: $0)?.count } ?? 365
        var out = Array(repeating: 0, count: length)
        for (d, n) in s.prompts.by_day { if let i = index(d), i < length { out[i] += n } }
        return out
    }
}

/// Fine film grain over the color, so the flat grounds read as printed matter.
private struct Grain: View {
    var body: some View {
        Canvas { ctx, size in
            var seed: UInt64 = 0x9E37_79B9_7F4A_7C15
            func next() -> Double {
                seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17
                return Double(seed % 100_000) / 100_000
            }
            let count = Int(size.width * size.height / 90)
            for _ in 0..<count {
                let rect = CGRect(x: next() * size.width, y: next() * size.height, width: 1, height: 1)
                ctx.fill(Path(rect), with: .color(next() < 0.5 ? .white.opacity(0.07) : .black.opacity(0.09)))
            }
        }
        .drawingGroup()
        .accessibilityHidden(true)
    }
}

// MARK: - Type

/// The display face: the system's heaviest compressed cut, sized to fill the width.
private extension Font {
    static func display(_ size: CGFloat) -> Font { .system(size: size, weight: .black).width(.compressed) }
}

private struct Lede: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text).font(.headline.weight(.semibold)).opacity(0.78).padding(.bottom, 2).depth(150)
    }
}

private struct Headline: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text).font(.system(size: 28, weight: .heavy))
            .kerning(-0.4)
            .fixedSize(horizontal: false, vertical: true)
            .depth(90)
    }
}

/// Words set as large as the width allows.
private struct BigWord: View {
    let text: String
    var lines = 1
    init(_ text: String, lines: Int = 1) { self.text = text; self.lines = lines }
    var body: some View {
        Text(text)
            .font(.display(lines == 1 ? 150 : 76))
            .lineLimit(lines).minimumScaleFactor(0.3)
            .lineSpacing(-14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .kinetic()
    }
}

/// A number set edge to edge that counts up from zero when it scrolls into view.
private struct Count: View {
    let value: Int
    init(_ value: Int) { self.value = value }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var shown = 0
    @Environment(\.wrappedStill) private var still
    var body: some View {
        Text((still ? value : shown).formatted())
            .font(.display(190))
            .monospacedDigit()
            .minimumScaleFactor(0.25).lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentTransition(.numericText(value: Double(shown)))
            .accessibilityLabel(value.formatted())
            .kinetic()
            .onScrollVisibilityChange(threshold: 0.6) { visible in
                guard visible, shown != value else { return }
                if reduceMotion { shown = value; return }
                withAnimation(.snappy(duration: 1.2)) { shown = value }
            }
    }
}

extension View {
    /// Giant type stretches tall and narrow as it enters or leaves, as if pulled by the scroll.
    fileprivate func kinetic() -> some View { modifier(Kinetic()) }
}

private struct Kinetic: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.wrappedStill) private var still
    func body(content: Content) -> some View {
        content.scrollTransition(.interactive, axis: .vertical) { view, phase in
            let p = reduceMotion || still ? 0 : phase.value
            return view
                .scaleEffect(x: 1 - abs(p) * 0.18, y: 1 + abs(p) * 0.9, anchor: p < 0 ? .bottomLeading : .topLeading)
                .offset(y: p * 30)
                // A motion blur on the giant type alone: one small layer per section, not the
                // whole screen of text the section-wide blur used to cost.
                .blur(radius: abs(p) * 7)
        }
    }
}

private struct Said: View {
    let text: String
    var time: String? = nil
    var big = false
    init(_ text: String, time: String? = nil, big: Bool = false) { self.text = text; self.time = time; self.big = big }
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let time { Text(time).font(.caption.monospacedDigit()).opacity(0.65) }
            Text("“\(text)”")
                .font(big ? .system(size: 32, weight: .heavy) : .system(.body, weight: .semibold))
                .kerning(big ? -0.6 : 0)
                .lineLimit(big ? 7 : 3)
                .fixedSize(horizontal: false, vertical: true)
        }
        .depth(big ? 60 : 120)
    }
}

// MARK: - Lists

/// The top projects, with swatches matching their dots above.
private struct ProjectList: View {
    let projects: [WrappedStats.Project]
    let total: Double
    var rest = 0.0
    let line: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(projects.indices, id: \.self) { i in
                let p = projects[i]
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Circle().opacity(WrappedSections.shareLevels[i]).frame(width: 12, height: 12)
                    Text(WrappedFormat.name(p.path))
                        .font(i == 0 ? .display(64) : .system(size: 22, weight: .heavy))
                        .lineLimit(1).minimumScaleFactor(0.4)
                    Spacer(minLength: 8)
                    Text("\(Int((Double(p.prompts) / total * 100).rounded()))%").font(.headline.monospacedDigit())
                }
                .depth(CGFloat(50 + 30 * i))
            }
            if rest >= 0.01 {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Circle().opacity(0.12).frame(width: 12, height: 12)
                    Text("Everything else").font(.system(size: 18, weight: .bold)).opacity(0.75)
                    Spacer(minLength: 8)
                    Text("\(Int((rest * 100).rounded()))%").font(.headline.monospacedDigit())
                }
                .depth(200)
            }
            if let line {
                Text(line).font(.subheadline.weight(.medium)).opacity(0.8).padding(.top, 10).depth(200)
            }
        }
    }
}

/// The stock phrases as a stack of clashing, tilted words, most used biggest.
private struct SlopStack: View {
    let items: [(String, Int)]
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.wrappedStill) private var still
    private static let sizes: [CGFloat] = [70, 52, 44, 38, 32]
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(items.indices, id: \.self) { i in
                let right = !i.isMultiple(of: 2)
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(items[i].0)
                        .font(.display(Self.sizes[min(i, Self.sizes.count - 1)]))
                        .lineLimit(1).minimumScaleFactor(0.4)
                    Text(items[i].1.formatted()).font(.headline.monospacedDigit().weight(.heavy))
                }
                .frame(maxWidth: .infinity, alignment: right ? .trailing : .leading)
                .rotationEffect(.degrees(right ? 2.5 : -2))
                .scrollTransition(.interactive, axis: .vertical) { view, phase in
                    view.offset(x: reduceMotion || still ? 0 : phase.value * (right ? 220 : -220))
                }
            }
        }
    }
}

/// Each month as a column split by agent, the leading agent solid, the others faint.
private struct EraRibbon: View {
    let months: [String: [Int]]
    let eras: [(agent: String, from: Int, to: Int)]
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var grown = false
    @Environment(\.wrappedStill) private var still
    var body: some View {
        let full = grown || still
        let agents = months.keys.sorted { (months[$0]?.reduce(0, +) ?? 0) > (months[$1]?.reduce(0, +) ?? 0) }
        let leads = Dictionary(uniqueKeysWithValues: eras.flatMap { e in (e.from...e.to).map { ($0, e.agent) } })
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .bottom, spacing: 5) {
                ForEach(0..<12, id: \.self) { i in
                    let total = Double(max(1, agents.reduce(0) { $0 + (months[$1]?[safe: i] ?? 0) }))
                    VStack(spacing: 2) {
                        ForEach(agents, id: \.self) { a in
                            let n = Double(months[a]?[safe: i] ?? 0)
                            RoundedRectangle(cornerRadius: 3, style: .continuous)
                                .opacity(leads[i] == a ? 1 : 0.18)
                                .frame(height: max(0, 150 * n / total * (full ? 1 : 0.02)))
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .bottom)
                }
            }
            .frame(height: 160, alignment: .bottom)
            HStack(spacing: 5) {
                ForEach(0..<12, id: \.self) { i in
                    Text(WrappedFormat.monthLetter(i)).font(.caption2.weight(.bold)).opacity(0.6).frame(maxWidth: .infinity)
                }
            }
        }
        .accessibilityElement().accessibilityLabel(eras.map { "\(WrappedFormat.agent($0.agent)) \(WrappedFormat.months($0.from, $0.to))" }.joined(separator: ", then "))
        .onScrollVisibilityChange(threshold: 0.5) { visible in
            if reduceMotion { grown = true; return }
            withAnimation(.spring(duration: 1.1, bounce: 0.2)) { grown = visible }
        }
    }
}

extension Array {
    fileprivate subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}

/// The themes, each a heavy name over its sentence, arriving one after another.
private struct ThemeList: View {
    let themes: [WrappedThemes.Theme]
    var body: some View {
        // With their sentences when the screen has room (a small phone may not), else names only.
        ViewThatFits(in: .vertical) {
            list(blurbs: true)
            list(blurbs: false)
        }
    }

    private func list(blurbs: Bool) -> some View {
        VStack(alignment: .leading, spacing: blurbs ? 16 : 10) {
            ForEach(themes.indices, id: \.self) { i in
                VStack(alignment: .leading, spacing: 3) {
                    Text(themes[i].name).font(.display(34)).lineLimit(2).minimumScaleFactor(0.6)
                    if blurbs, !themes[i].blurb.isEmpty {
                        Text(themes[i].blurb).font(.subheadline.weight(.medium)).opacity(0.82)
                            .lineLimit(3).fixedSize(horizontal: false, vertical: true)
                    }
                }
                .depth(CGFloat(40 + 35 * i))
            }
        }
    }
}

private struct Facts: View {
    let items: [(Int, String)]
    var body: some View {
        HStack(alignment: .top, spacing: 28) {
            ForEach(items.indices, id: \.self) { i in
                VStack(alignment: .leading, spacing: 2) {
                    Text(items[i].0.formatted()).font(.display(40)).monospacedDigit()
                    Text(items[i].1).font(.footnote.weight(.medium)).opacity(0.75)
                }
            }
        }
    }
}

// MARK: - Formatting

enum WrappedFormat {
    private static func date(_ iso: String) -> Date? {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; f.locale = Locale(identifier: "en_US_POSIX")
        return f.date(from: iso)
    }
    static func day(_ iso: String) -> String { date(iso)?.formatted(.dateTime.month(.abbreviated).day()) ?? iso }
    static func weekday(_ iso: String) -> String {
        date(iso)?.formatted(.dateTime.weekday(.wide).month(.wide).day()) ?? iso
    }
    static func hour(_ h: Int) -> String {
        var c = DateComponents(); c.hour = h
        return Calendar.current.date(from: c)?.formatted(.dateTime.hour()) ?? "\(h):00"
    }
    static func name(_ path: String) -> String { (path as NSString).lastPathComponent }
    static func monthLetter(_ i: Int) -> String { String(Calendar.current.veryShortMonthSymbols[i % 12]) }
    /// "Feb–Apr", or "June" for one month.
    static func months(_ a: Int, _ b: Int) -> String {
        let s = Calendar.current.shortMonthSymbols
        return a == b ? Calendar.current.monthSymbols[a % 12] : "\(s[a % 12])–\(s[b % 12])"
    }
    /// "2h 41m", "47m".
    static func duration(_ minutes: Double) -> String {
        let m = Int(minutes.rounded())
        return m >= 60 ? "\(m / 60)h \(m % 60)m" : "\(m)m"
    }
    static func agent(_ id: String) -> String {
        switch id {
        case "claude": "Claude"
        case "codex": "Codex"
        case "agy": "Antigravity"
        default: id.capitalized
        }
    }
}

// MARK: - Sharing

extension EnvironmentValues {
    /// Drawn once for a share image: numbers show their value instead of counting up.
    @Entry var wrappedStill = false
}

/// A story-sized picture of one section, or of the whole year, to post: the section as it shows,
/// with "Bergr Wrapped" and bergr.dev along the bottom; the share message says the rest.
enum WrappedShare {
    static let message = "Check out my Bergr Wrapped! https://bergr.dev"
    static let size = CGSize(width: 390, height: 844)

    @MainActor static func render<V: View>(_ view: V) -> (png: WrappedPNG, image: Image)? {
        let renderer = ImageRenderer(content: view.frame(width: size.width, height: size.height))
        renderer.scale = 3
        guard let cg = renderer.cgImage, let data = png(cg) else { return nil }
        return (WrappedPNG(data: data), Image(decorative: cg, scale: 3))
    }

    private static func png(_ cg: CGImage) -> Data? {
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, cg, nil)
        return CGImageDestinationFinalize(dest) ? out as Data : nil
    }
}

struct WrappedPNG: Transferable {
    let data: Data
    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .png) { $0.data }
            .suggestedFileName("Bergr Wrapped.png")
    }
}

/// The only mark on a share image: bergr.dev, small, bottom right.
private struct ShareFooter: View {
    let ink: Color
    var body: some View {
        Text("bergr.dev")
            .font(.caption.weight(.bold))
            .kerning(0.2)
            .foregroundStyle(ink.opacity(0.62))
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding(.horizontal, 22)
            .padding(.bottom, 22)
    }
}

/// One section, still, as a share image.
private struct SectionShareCard: View {
    let sections: [WrappedSection]
    let days: [Int]
    let index: Int
    var body: some View {
        let s = sections[index]
        ZStack(alignment: .bottom) {
            s.ground
            YearField(days: days, look: Look(ground: s.ground, ink: s.ink, accent: s.accent),
                      sections: sections, progress: Double(index), still: true)
            Grain()
            SectionView(section: s).padding(.bottom, 36)
            ShareFooter(ink: s.ink)
        }
        .environment(\.wrappedStill, true)
    }
}

/// The ways the whole year fits on one card.
enum SummaryStyle: String, CaseIterable, Identifiable {
    /// Top projects beside top themes, the numbers, the persona.
    case year
    /// Where the work went: the projects' waffle, their shares, the agents.
    case projects
    /// Who you were: the persona, every theme with its line, the numbers.
    case persona
    var id: String { rawValue }
    var label: String {
        switch self {
        case .year: "Year"
        case .projects: "Projects"
        case .persona: "Persona"
        }
    }
    static func available(_ stats: WrappedStats, _ themes: WrappedThemes?) -> [SummaryStyle] {
        [.year] + (stats.projects.contains { !$0.path.isEmpty } ? [.projects] : [])
            + (themes?.persona != nil || themes?.themes.isEmpty == false ? [.persona] : [])
    }
}

/// The year on one card, dense like a recap: ranked lists and a grid of numbers. The dots get a
/// short band at the top and no text over them.
private struct SummaryShareCard: View {
    let stats: WrappedStats
    let themes: WrappedThemes?
    let style: SummaryStyle
    let days: [Int]
    let sections: [WrappedSection]

    private var year: String { String(stats.year) }
    private var projects: [WrappedStats.Project] { Array(stats.projects.filter { !$0.path.isEmpty }.prefix(5)) }
    private var projectTotal: Double {
        Double(max(stats.prompts.in_projects ?? 0, projects.reduce(0) { $0 + $1.prompts }, 1))
    }

    /// The year's numbers, the ones there are, for the grid.
    private var numbers: [(String, String)] {
        let f = stats.fun
        var out: [(String, String)] = [(stats.prompts.total.formatted(), "prompts")]
        if f.lines_written > 0 { out.append((f.lines_written.formatted(), "lines of code")) }
        if let s = stats.longestStreak, s.days > 2 { out.append(("\(s.days) days", "longest streak")) }
        if let p = stats.peakHour { out.append((WrappedFormat.hour(p), "my hour")) }
        if let d = stats.busiestDay { out.append((d.count.formatted(), "prompts on \(WrappedFormat.day(d.date))")) }
        if f.commits > 0 { out.append((f.commits.formatted(), "commits")) }
        if f.agent_hours >= 1 { out.append((Int(f.agent_hours.rounded()).formatted(), "hours of agent work")) }
        if f.words > 0 { out.append((f.words.formatted(), "words I wrote")) }
        return Array(out.prefix(6))
    }

    var body: some View {
        let look: (ground: Color, ink: Color, accent: Color) = switch style {
        case .year: (WrappedSections.black, WrappedSections.white, WrappedSections.lime)
        case .projects: (WrappedSections.orange, WrappedSections.black, WrappedSections.black)
        case .persona: (WrappedSections.violet, WrappedSections.white, WrappedSections.lime)
        }
        ZStack(alignment: .top) {
            look.ground
            Grain()
            VStack(alignment: .leading, spacing: 0) {
                switch style {
                case .year: yearBody(look.ground, look.ink, look.accent)
                case .projects: projectsBody(look.ground, look.ink, look.accent)
                case .persona: personaBody(look.ink, look.accent)
                }
                Spacer(minLength: 0)
            }
            .foregroundStyle(look.ink)
            .padding(.horizontal, 22)
            .padding(.top, 34)
            .padding(.bottom, 44)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            ShareFooter(ink: look.ink).frame(maxHeight: .infinity, alignment: .bottom)
        }
        .environment(\.wrappedStill, true)
    }

    /// The dots in a band of their own (the field draws its grid in a third of its height).
    private func dots(_ ground: Color, _ ink: Color, _ accent: Color, progress: Double, height: CGFloat) -> some View {
        YearField(days: days, look: Look(ground: ground, ink: ink, accent: accent),
                  sections: sections, progress: progress, still: true)
            .frame(width: WrappedShare.size.width, height: height / 0.31)
            .offset(y: -height / 0.31 * 0.12)
            .frame(width: WrappedShare.size.width - 44, height: height, alignment: .top)
            .clipped()
    }

    private func title(_ text: String) -> some View {
        Text(text).font(.subheadline.weight(.semibold)).opacity(0.78)
    }

    private func numberGrid(_ accent: Color, size: CGFloat = 34) -> some View {
        let items = numbers
        return Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 12) {
            ForEach(Array(stride(from: 0, to: items.count, by: 2)), id: \.self) { i in
                GridRow {
                    ForEach(i..<min(i + 2, items.count), id: \.self) { j in
                        VStack(alignment: .leading, spacing: 0) {
                            Text(items[j].0).font(.display(size)).foregroundStyle(accent)
                                .lineLimit(1).minimumScaleFactor(0.5)
                            Text(items[j].1).font(.caption.weight(.semibold)).opacity(0.75).lineLimit(1)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        }
    }

    private func ranked(_ heading: String, _ names: [String], accent: Color) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            title(heading).padding(.bottom, 3)
            ForEach(names.indices, id: \.self) { i in
                HStack(alignment: .firstTextBaseline, spacing: 7) {
                    Text("\(i + 1)").font(.display(19)).foregroundStyle(accent).frame(width: 12, alignment: .leading)
                    Text(names[i]).font(.system(size: 14, weight: .heavy)).lineLimit(1).minimumScaleFactor(0.72)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    @ViewBuilder private func yearBody(_ ground: Color, _ ink: Color, _ accent: Color) -> some View {
        dots(ground, ink, accent, progress: 0, height: 150)
        Text("My \(year) with my agents").font(.headline.weight(.semibold)).opacity(0.8).padding(.top, 18)
        if let persona = themes?.persona {
            Text(persona.title).font(.display(50)).foregroundStyle(accent)
                .lineLimit(2).minimumScaleFactor(0.6).padding(.top, 2)
        }
        HStack(alignment: .top, spacing: 16) {
            ranked("Top projects", projects.map { WrappedFormat.name($0.path) }, accent: accent)
            if let t = themes?.themes, !t.isEmpty {
                ranked("Top themes", t.prefix(5).map(\.name), accent: accent)
            }
        }
        .padding(.top, 20)
        numberGrid(accent).padding(.top, 24)
        let agents = stats.top(stats.prompts.by_agent, 3).filter { $0.1 > 0 }
        if !agents.isEmpty {
            Text(agents.map { "\(WrappedFormat.agent($0.0)) \($0.1.formatted())" }.joined(separator: "  ·  "))
                .font(.caption.weight(.semibold)).opacity(0.7).padding(.top, 18)
        }
    }

    @ViewBuilder private func projectsBody(_ ground: Color, _ ink: Color, _ accent: Color) -> some View {
        let at = sections.firstIndex { if case .shares = $0.focus { true } else { false } } ?? 0
        dots(ground, ink, accent, progress: Double(at), height: 190)
        Text("Where my \(year) went").font(.headline.weight(.semibold)).opacity(0.8).padding(.top, 16)
        VStack(alignment: .leading, spacing: 4) {
            ForEach(projects.indices, id: \.self) { i in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Circle().opacity(WrappedSections.shareLevels[min(i, WrappedSections.shareLevels.count - 1)])
                        .frame(width: 9, height: 9)
                    Text(WrappedFormat.name(projects[i].path))
                        .font(i == 0 ? .display(34) : .system(size: 19, weight: .heavy))
                        .lineLimit(1).minimumScaleFactor(0.5)
                    Spacer(minLength: 6)
                    Text("\(Int((Double(projects[i].prompts) / projectTotal * 100).rounded()))%")
                        .font(.callout.weight(.bold).monospacedDigit())
                }
            }
            let rest = 1 - projects.reduce(0.0) { $0 + Double($1.prompts) / projectTotal }
            if rest > 0.005 {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Circle().opacity(0.12).frame(width: 9, height: 9)
                    Text("Everything else").font(.system(size: 17, weight: .semibold)).opacity(0.8)
                    Spacer(minLength: 6)
                    Text("\(Int((rest * 100).rounded()))%").font(.callout.weight(.bold).monospacedDigit())
                }
            }
        }
        .padding(.top, 8)
        if let line = themes?.projects[WrappedFormat.name(projects.first?.path ?? "")] {
            Text(line).font(.footnote.weight(.medium)).opacity(0.85)
                .lineLimit(3).fixedSize(horizontal: false, vertical: true).padding(.top, 10)
        }
        numberGrid(accent, size: 30).padding(.top, 18)
        let agents = stats.top(stats.prompts.by_agent, 3).filter { $0.1 > 0 }
        if !agents.isEmpty {
            Text("With " + agents.map { "\(WrappedFormat.agent($0.0)) \($0.1.formatted())" }.joined(separator: "  ·  "))
                .font(.caption.weight(.semibold)).opacity(0.75).padding(.top, 16)
        }
        if stats.projects.count(where: { !$0.path.isEmpty }) > projects.count {
            Text("…and \(stats.projects.count(where: { !$0.path.isEmpty }) - projects.count) more projects")
                .font(.caption.weight(.semibold)).opacity(0.75).padding(.top, 4)
        }
    }

    @ViewBuilder private func personaBody(_ ink: Color, _ accent: Color) -> some View {
        Text("In \(year), I was").font(.headline.weight(.semibold)).opacity(0.8)
        if let persona = themes?.persona {
            Text(persona.title).font(.display(64)).foregroundStyle(accent)
                .lineLimit(2).minimumScaleFactor(0.5).lineSpacing(-10).padding(.top, 2)
            Text(persona.line).font(.footnote.weight(.medium)).opacity(0.86)
                .lineLimit(4).fixedSize(horizontal: false, vertical: true).padding(.top, 8)
        }
        let t = Array((themes?.themes ?? []).prefix(5))
        VStack(alignment: .leading, spacing: 9) {
            ForEach(t.indices, id: \.self) { i in
                VStack(alignment: .leading, spacing: 1) {
                    Text(t[i].name).font(.display(26)).lineLimit(1).minimumScaleFactor(0.6)
                    Text(t[i].blurb).font(.caption.weight(.medium)).opacity(0.78).lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(.top, 18)
        numberGrid(accent, size: 28).padding(.top, 18)
    }
}

/// Pick the card you're on or the summary, see it, share it.
private struct WrappedShareSheet: View {
    let stats: WrappedStats
    let sections: [WrappedSection]
    let days: [Int]
    let current: Int
    let themes: WrappedThemes?
    /// nil: the card you're on; else a summary.
    @State private var summary: SummaryStyle?
    @State private var rendered: (png: WrappedPNG, image: Image)?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                Picker("Share", selection: $summary) {
                    Text("This card").tag(SummaryStyle?.none)
                    ForEach(SummaryStyle.available(stats, themes)) { s in Text(s.label).tag(SummaryStyle?.some(s)) }
                }
                .pickerStyle(.segmented)
                Group {
                    if let rendered {
                        rendered.image.resizable().scaledToFit()
                            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                            .shadow(radius: 12, y: 4)
                    } else {
                        ProgressView()
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                if let rendered {
                    ShareLink(item: rendered.png, message: Text(WrappedShare.message),
                              preview: SharePreview("My Bergr Wrapped", image: rendered.image)) {
                        Label("Share Image", systemImage: "square.and.arrow.up")
                            .font(.headline)
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("wrapped-share-image")
                }
            }
            .padding()
            .navigationTitle("Share Wrapped")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
            }
        }
        .task(id: summary) {
            rendered = nil
            if let summary {
                rendered = WrappedShare.render(SummaryShareCard(stats: stats, themes: themes, style: summary,
                                                                days: days, sections: sections))
            } else if sections.indices.contains(current) {
                rendered = WrappedShare.render(SectionShareCard(sections: sections, days: days, index: current))
            }
        }
    }
}

#if DEBUG
extension WrappedShare {
    /// Design checks: `BERGR_WRAPPED_SHARE_DUMP=<saved wrapped.json>` and
    /// `BERGR_WRAPPED_SHARE_OUT=<dir>` write every share image there as PNGs, then quit.
    @MainActor static func dumpIfAsked() {
        let env = ProcessInfo.processInfo.environment
        guard let input = env["BERGR_WRAPPED_SHARE_DUMP"], let out = env["BERGR_WRAPPED_SHARE_OUT"] else { return }
        struct Saved: Codable { var year: Int; var stats: String; var themes: WrappedThemes? }
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: input)),
              let saved = try? JSONDecoder().decode(Saved.self, from: data),
              let stats = try? JSONDecoder().decode(WrappedStats.self, from: Data(saved.stats.utf8)) else { exit(2) }
        let sections = WrappedSections.make(stats, themes: saved.themes), days = YearField.days(stats)
        let dir = URL(fileURLWithPath: out)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for s in SummaryStyle.available(stats, saved.themes) {
            let r = render(SummaryShareCard(stats: stats, themes: saved.themes, style: s, days: days, sections: sections))
            try? r?.png.data.write(to: dir.appendingPathComponent("summary-\(s.rawValue).png"))
        }
        for i in sections.indices {
            let r = render(SectionShareCard(sections: sections, days: days, index: i))
            try? r?.png.data.write(to: dir.appendingPathComponent("card-\(i).png"))
        }
        exit(0)
    }
}
#endif
