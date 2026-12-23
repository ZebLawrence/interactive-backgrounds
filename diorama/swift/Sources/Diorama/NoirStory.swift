import Foundation

// Diorama — the office skin's story: what happens on which night, and when (noirstory.js). No drawing in here.
//
// The office is a private investigator's, and nobody is ever in it while you watch: the story is told by what
// has changed on the pinboard and the desk since last night, by the shadows that come to the frosted door, and
// by what the light through the blinds is doing. Four nights, with a day run through in a few seconds between
// each (the sun's stripes sweep the floor, the clock's hands spin, and the room is rearranged while it is dark).
//
//   Monday      The client. A woman in a wide hat knocks, waits, and pushes an envelope under the door.
//   Tuesday     The trail. A jeweller has vanished with the Harrow Sapphire. The pinboard has begun. A heavy
//               man tries the door handle, and someone across the street is watching the window.
//   Wednesday   The warning. The office has been turned over: drawers out, a chair on its side, a bullet
//               hole in the door glass and a note knifed to the desk.
//   Thursday    The answer. Every string on the board now ends at the client's photograph. The safe stands
//               open with the sapphire in it, police lights turn in the street, and two officers walk her
//               past the door. Then the rain stops, and it starts again the next Monday.

enum NoirStory {
    /// Seconds a night lasts, and seconds the day between two nights is run through in.
    static let NIGHT = 150.0, LAPSE = 16.0
    /// How far through the day the room is rearranged: in the dark before dawn.
    static let SWAP = 0.14

    /// One beat of a night: seconds into the night, what, details.
    struct Beat {
        let at: Double
        let what: String
        var rings = 0
        var who = ""
        var act = ""
    }

    struct Chapter {
        let key: String, day: String
        let date: Int
        let title: String, caption: String
        let beats: [Beat]
    }

    /**
     * Each night: its caption, and its beats as (seconds into the night, what, details).
     *   ring      the telephone rings `rings` times and nobody answers
     *   train     the elevated train passes outside
     *   visitor   a shadow comes to the door: `who` (client, heavy, escort, passer) and what it does there
     *   lightning
     *   watcher   a window across the street lights up with somebody in it
     *   flicker   the desk lamp stutters
     *   police    a patrol car's lights turn in the street below
     *   dry       the rain stops
     */
    static let CHAPTERS: [Chapter] = [
        Chapter(key: "client", day: "MON", date: 3, title: "The Client", caption: "Monday night. Somebody who would not wait.",
                beats: [Beat(at: 14, what: "ring", rings: 4), Beat(at: 40, what: "train"), Beat(at: 62, what: "visitor", who: "client", act: "envelope"),
                        Beat(at: 108, what: "lightning"), Beat(at: 126, what: "visitor", who: "passer", act: "pass")]),
        Chapter(key: "trail", day: "TUE", date: 4, title: "The Trail", caption: "Tuesday. A jeweller is missing, and so is the Harrow Sapphire.",
                beats: [Beat(at: 12, what: "watcher"), Beat(at: 38, what: "train"), Beat(at: 60, what: "visitor", who: "heavy", act: "handle"),
                        Beat(at: 102, what: "ring", rings: 2), Beat(at: 124, what: "lightning")]),
        Chapter(key: "warning", day: "WED", date: 5, title: "The Warning", caption: "Wednesday. Somebody wants the case dropped.",
                beats: [Beat(at: 9, what: "lightning"), Beat(at: 15, what: "lightning"), Beat(at: 34, what: "ring", rings: 7),
                        Beat(at: 68, what: "visitor", who: "heavy", act: "loiter"), Beat(at: 98, what: "train"), Beat(at: 118, what: "flicker"),
                        Beat(at: 132, what: "watcher")]),
        Chapter(key: "answer", day: "THU", date: 6, title: "The Answer", caption: "Thursday. Every string ends at the client.",
                beats: [Beat(at: 12, what: "police"), Beat(at: 32, what: "visitor", who: "escort", act: "pass"), Beat(at: 78, what: "ring", rings: 3),
                        Beat(at: 100, what: "train"), Beat(at: 120, what: "dry")]),
    ]

    /// What `Story.step` reports.
    enum Event: Equatable {
        /// A night begins.
        case night(index: Int)
        case beat(what: String, rings: Int, who: String, act: String)
        /// A night ends.
        case lapse
        /// The moment the room is to be rearranged.
        case chapter(index: Int)

        /// The web's `e.type`.
        var type: String {
            switch self {
            case .night: return "night"
            case .beat: return "beat"
            case .lapse: return "lapse"
            case .chapter: return "chapter"
            }
        }

        var index: Int? {
            switch self {
            case let .night(i), let .chapter(i): return i
            default: return nil
            }
        }

        var what: String? { if case let .beat(what, _, _, _) = self { return what }; return nil }
    }

    enum Phase { case night, lapse } // lapse: the day between two nights

    final class Story {
        private(set) var index: Int
        private(set) var phase = Phase.night
        private(set) var t = 0.0
        private(set) var fired = 0
        private(set) var announced = false
        private(set) var swapped = false

        init(_ start: Int = 0) {
            let n = CHAPTERS.count
            index = ((start % n) + n) % n
        }

        var chapter: Chapter { CHAPTERS[index] }
        /// 0..1 through the day between two nights; 0 at night.
        var lapse: Double { phase == .lapse ? min(1, t / LAPSE) : 0 }
        /// The time on the wall clock, in hours: a night runs from ten to one, and the lapse brings it round to ten again.
        var clock: Double { phase == .night ? 22 + 3 * min(1, t / NIGHT) : 25 + 21 * lapse }

        /**
         * Advances by dt seconds. Returns what happened, in order: `.night(index)` as a night begins,
         * `.beat(what, details)`, `.lapse` as a night ends, `.chapter(index)` at the moment the room is to be
         * rearranged.
         */
        func step(_ dt: Double) -> [Event] {
            var out: [Event] = []
            t += dt
            if phase == .night {
                if !announced { announced = true; out.append(.night(index: index)) }
                let beats = chapter.beats
                while fired < beats.count && beats[fired].at <= t {
                    let b = beats[fired]
                    fired += 1
                    out.append(.beat(what: b.what, rings: b.rings, who: b.who, act: b.act))
                }
                if t >= NIGHT { phase = .lapse; t = 0; swapped = false; out.append(.lapse) }
            } else {
                if !swapped && t >= LAPSE * SWAP {
                    swapped = true
                    index = (index + 1) % CHAPTERS.count
                    out.append(.chapter(index: index))
                }
                if t >= LAPSE { phase = .night; t = 0; fired = 0; announced = false }
            }
            return out
        }

        /// Ends the night now (the menu's way on to the next chapter). Returns the same events step() would.
        func skip() -> [Event] {
            if phase != .night { return [] }
            phase = .lapse; t = 0; swapped = false
            return [.lapse]
        }
    }

    /**
     * The light of the day that is run through between two nights, for u = 0..1 through it:
     *   night  how much of the night's own light is on (lamp, neon, street lamp): out before the swap, back at dusk
     *   sun    0..1, the daylight
     *   arc    -1..1, where the sun is along its path (morning to evening)
     */
    static func daylight(_ u: Double) -> (night: Double, sun: Double, arc: Double) {
        func ramp(_ a: Double, _ b: Double, _ x: Double) -> Double { min(1, max(0, (x - a) / (b - a))) }
        let night = u <= 0 ? 1 : max(1 - ramp(0, SWAP * 0.75, u), ramp(0.9, 1, u))
        let day = ramp(SWAP + 0.03, 0.3, u) * (1 - ramp(0.72, 0.9, u))
        return (night, day * day * (3 - 2 * day), ramp(SWAP, 0.9, u) * 2 - 1)
    }
}

// MARK: - noirstory.test.mjs

func noirStorySelfTest(_ t: SelfTest) {
    typealias Story = NoirStory.Story
    let CHAPTERS = NoirStory.CHAPTERS, NIGHT = NoirStory.NIGHT, LAPSE = NoirStory.LAPSE, SWAP = NoirStory.SWAP
    let daylight = NoirStory.daylight

    /// Runs a story for `seconds` at 60 steps a second; returns every event with the time it happened.
    @discardableResult func run(_ story: Story, _ seconds: Double, _ dt: Double = 1.0 / 60) -> [(at: Double, e: NoirStory.Event)] {
        var log: [(at: Double, e: NoirStory.Event)] = []
        var time = 0.0
        while time < seconds {
            for e in story.step(dt) { log.append((time, e)) }
            time += dt
        }
        return log
    }

    t.test("a night announces itself, plays every beat once and in order, then ends") {
        let s = Story(0)
        let log = run(s, NIGHT + 1)
        t.equal(log[0].e.type, "night")
        let beats = log.filter { $0.e.type == "beat" }
        t.equal(beats.map { $0.e.what! }, CHAPTERS[0].beats.map { $0.what })
        for i in 0..<min(beats.count, CHAPTERS[0].beats.count) { t.ok(abs(beats[i].at - CHAPTERS[0].beats[i].at) < 0.05, "beat \(i) at \(beats[i].at)") }
        t.equal(log.last!.e.type, "lapse")
        t.ok(s.phase == .lapse)
    }

    t.test("the room is rearranged once, in the dark, and the next night follows") {
        let s = Story(0)
        let log = run(s, NIGHT + LAPSE + 1)
        let swaps = log.filter { $0.e.type == "chapter" }
        t.equal(swaps.count, 1)
        t.equal(swaps[0].e.index, 1)
        t.ok(abs(swaps[0].at - (NIGHT + LAPSE * SWAP)) < 0.05)
        let d = daylight(SWAP)
        t.ok(d.night < 0.01 && d.sun < 0.01, "nothing is lit at the moment of the swap")
        t.equal(log.filter { $0.e.type == "night" }.count, 2)
        t.equal(s.index, 1)
    }

    t.test("four nights come round to Monday again") {
        let s = Story(0)
        let log = run(s, (NIGHT + LAPSE) * Double(CHAPTERS.count) + 1, 1.0 / 30)
        t.equal(log.filter { $0.e.type == "night" }.map { $0.e.index! }, [0, 1, 2, 3, 0])
    }

    t.test("skip ends the night at once and does nothing during the day") {
        let s = Story(2)
        run(s, 10)
        t.equal(s.skip(), [.lapse])
        t.equal(s.skip(), [])
        let log = run(s, LAPSE + 0.5)
        t.equal(log.first { $0.e.type == "chapter" }?.e.index, 3)
        t.equal(log.last!.e.type, "night")
    }

    t.test("the clock runs from ten to one at night and round to ten again by day") {
        let s = Story(0)
        t.equal(s.clock, 22)
        run(s, NIGHT - 0.01)
        t.ok(abs(s.clock - 25) < 0.01)
        run(s, LAPSE - 0.05)
        t.ok(abs(s.clock - 46) < 0.1, "clock \(s.clock)")
    }

    t.test("daylight: night at both ends, sun in the middle, and the sun crosses from one side to the other") {
        let d0 = daylight(0)
        t.ok(d0.night == 1 && d0.sun == 0 && d0.arc == -1, "daylight(0) is \(d0)")
        t.equal(daylight(1).night, 1)
        t.equal(daylight(1).sun, 0)
        t.ok(daylight(0.5).sun > 0.99 && daylight(0.5).night == 0)
        t.ok(daylight(0.3).arc < daylight(0.7).arc)
        var u = 0.0
        while u <= 1 { let d = daylight(u); t.ok(d.night >= 0 && d.night <= 1 && d.sun >= 0 && d.sun <= 1); u += 0.01 }
    }

    t.test("every chapter has a caption and beats in time order within the night") {
        for c in CHAPTERS {
            t.ok(c.caption.count > 10)
            var last = 0.0
            for b in c.beats { t.ok(b.at > last && b.at < NIGHT - 10, "\(c.key) beat at \(b.at)"); last = b.at }
        }
    }
}
