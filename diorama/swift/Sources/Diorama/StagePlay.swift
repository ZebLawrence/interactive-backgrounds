import Foundation

// Diorama — the paper theatre's play: which scene is on, how far through it is, and its cues. No drawing here
// (stageplay.js).
//
// "The Voyage of the Petrel", a play for a mechanical toy theatre in five scenes. Nothing in it is alive:
// every player is a piece of painted card on a rod, a wire or a slide, and the sea is four rows of cut waves
// rocking against one another. The ship is the hero.
//
//   I    The Harbour    Dawn over the town. The sun comes up on its rod, the gulls turn, and the Petrel
//                       leaves the quay.
//   II   Fair Wind      Open sea. Islands go by on the painted panorama, clouds drift, dolphins leap between
//                       the rows of waves.
//   III  The Storm      The sky cloth goes slate. Black cloud is lowered, rain comes down on its threads, the
//                       waves heave, lightning is dropped in, and a sea serpent rises round the ship.
//   IV   The Calm       Night. The moon comes up, the stars are let down, a whale surfaces and blows, and a
//                       star falls.
//   V    Landfall       Home at dusk: the town and the lighthouse slide back in, the lamps are lit, and
//                       there are fireworks. Then the curtain.

/// Seconds the curtain takes to open or close, the scenery takes to change, and the house waits between performances.
let STAGE_CURTAIN = 7.0, STAGE_CHANGE = 8.0, STAGE_INTERVAL = 9.0

/// One scene: its number and title (for the placard), its caption, how long it runs, and its cues as
/// (fraction of the scene, what). Cues:
///   sail      the ship leaves the quay            leap      a dolphin jumps
///   bolt      lightning                           serpent / dive   the serpent rises, and goes
///   whale / sound    the whale surfaces, and goes spout     it blows
///   fall      a shooting star                     rocket    a firework
///   lamps     the harbour's lamps are lit
struct StageScene {
    let key: String, numeral: String, title: String, caption: String
    let seconds: Double
    let cues: [(Double, String)]
}

let STAGE_SCENES: [StageScene] = [
    StageScene(key: "harbour", numeral: "I", title: "The Harbour", caption: "Scene one. The Petrel sails on the morning tide.", seconds: 62,
               cues: [(0.46, "sail")]),
    StageScene(key: "fair", numeral: "II", title: "Fair Wind", caption: "Scene two. Fair wind, and dolphins at the bow.", seconds: 66,
               cues: [(0.2, "leap"), (0.31, "leap"), (0.36, "leap"), (0.58, "leap"), (0.63, "leap"), (0.84, "leap")]),
    StageScene(key: "storm", numeral: "III", title: "The Storm", caption: "Scene three. The storm, and what came up out of it.", seconds: 76,
               cues: [(0.16, "bolt"), (0.27, "bolt"), (0.33, "serpent"), (0.42, "bolt"), (0.5, "bolt"), (0.58, "bolt"), (0.69, "bolt"),
                      (0.72, "dive"), (0.86, "bolt")]),
    StageScene(key: "calm", numeral: "IV", title: "The Calm", caption: "Scene four. Becalmed, under a moon, in company.", seconds: 70,
               cues: [(0.3, "whale"), (0.42, "spout"), (0.52, "spout"), (0.6, "fall"), (0.66, "sound")]),
    StageScene(key: "landfall", numeral: "V", title: "Landfall", caption: "Scene five. Home, and the town has seen the sail.", seconds: 64,
               cues: [(0.5, "lamps"), (0.58, "rocket"), (0.66, "rocket"), (0.72, "rocket"), (0.8, "rocket"), (0.85, "rocket"), (0.92, "rocket")]),
]

/// The performance as a clock. Phases, in order:
///   opening   the curtain rises on scene one       scene      a scene is playing
///   change    the scenery is changing (the lights are down but the curtain stays up)
///   closing   the curtain falls on scene five       interval   the curtain is down
final class StagePlay {
    enum Phase: String { case opening, scene, change, closing, interval }

    /// What `step` reports: a scene starts playing, a cue, or the moment the scenery for a scene should be set.
    enum Event: Equatable {
        case scene(Int)
        case cue(String)
        case set(Int)
    }

    private(set) var index: Int
    private(set) var phase: Phase
    var t = 0.0
    private var fired = 0
    private var announced = false
    private var isSet = false

    init(_ start: Int = 0) {
        let n = STAGE_SCENES.count
        index = ((start % n) + n) % n
        phase = index == 0 ? .opening : .scene
    }

    var scene: StageScene { STAGE_SCENES[index] }
    /// 0..1 through whatever phase this is.
    var u: Double { min(1, t / length) }

    var length: Double {
        switch phase {
        case .opening, .closing: return STAGE_CURTAIN
        case .change: return STAGE_CHANGE
        case .interval: return STAGE_INTERVAL
        case .scene: return scene.seconds
        }
    }

    /// How far up the curtain is, 0 down .. 1 up.
    var curtain: Double { phase == .opening ? u : phase == .closing ? 1 - u : phase == .interval ? 0 : 1 }

    /// How much of the stage lighting is up: it dips for a change of scene.
    var lights: Double {
        if phase == .change { return min(1, abs(u - 0.5) * 2 / 0.6) }
        return phase == .interval ? 0 : phase == .opening ? u : phase == .closing ? 1 - u : 1
    }

    /// Advances by dt. Returns, in order: `.scene(index)` as a scene starts playing, `.cue(what)`, `.set(index)` at
    /// the moment the scenery for scene `index` should be set (in the dark of a change, or behind the curtain).
    func step(_ dt: Double) -> [Event] {
        var out: [Event] = []
        t += dt
        switch phase {
        case .scene:
            if !announced { announced = true; out.append(.scene(index)) }
            let cues = scene.cues
            while fired < cues.count && cues[fired].0 * scene.seconds <= t { out.append(.cue(cues[fired].1)); fired += 1 }
            if t >= scene.seconds { go(index == STAGE_SCENES.count - 1 ? .closing : .change) }
        case .change:
            if !isSet && u >= 0.5 { isSet = true; index += 1; out.append(.set(index)) }
            if t >= STAGE_CHANGE { go(.scene) }
        case .closing:
            if t >= STAGE_CURTAIN { go(.interval) }
        case .interval:
            if !isSet && u >= 0.5 { isSet = true; index = 0; out.append(.set(0)) }
            if t >= STAGE_INTERVAL { go(.opening) }
        case .opening:
            if t >= STAGE_CURTAIN { go(.scene) }
        }
        return out
    }

    func go(_ phase: Phase) { self.phase = phase; t = 0; fired = 0; announced = false; isSet = false }

    /// Cuts the scene short (the menu's way on to the next one).
    func skip() { if phase == .scene { go(index == STAGE_SCENES.count - 1 ? .closing : .change) } }
}

// MARK: - stageplay.test.mjs

func stagePlaySelfTest(_ t: SelfTest) {
    struct Logged { let at: Double; let phase: StagePlay.Phase; let event: StagePlay.Event }
    func run(_ play: StagePlay, _ seconds: Double, _ dt: Double = 1.0 / 30) -> [Logged] {
        var log: [Logged] = []
        var at = 0.0
        while at < seconds {
            for e in play.step(dt) { log.append(Logged(at: at, phase: play.phase, event: e)) }
            at += dt
        }
        return log
    }
    func scenes(_ log: [Logged]) -> [Int] { log.compactMap { if case let .scene(i) = $0.event { return i }; return nil } }
    func sets(_ log: [Logged]) -> [Logged] { log.filter { if case .set = $0.event { return true }; return false } }
    func setIndex(_ l: Logged) -> Int { if case let .set(i) = l.event { return i }; return -1 }
    func cues(_ log: [Logged]) -> [String] { log.compactMap { if case let .cue(w) = $0.event { return w }; return nil } }
    let SCENES = STAGE_SCENES, CURTAIN = STAGE_CURTAIN, CHANGE = STAGE_CHANGE, INTERVAL = STAGE_INTERVAL
    let total = SCENES.reduce(0) { $0 + $1.seconds } + CURTAIN * 2 + CHANGE * Double(SCENES.count - 1) + INTERVAL

    t.test("the curtain rises before scene one, and the scene plays every cue once, in order") {
        let p = StagePlay(0)
        t.equal(p.phase, .opening)
        t.equal(p.curtain, 0)
        let log = run(p, CURTAIN + SCENES[0].seconds + 0.5)
        t.equal(log[0].event, .scene(0))
        t.ok(abs(log[0].at - CURTAIN) < 0.1)
        t.equal(cues(log), SCENES[0].cues.map { $0.1 })
        t.equal(p.phase, .change)
        t.equal(p.curtain, 1)
    }
    t.test("scenery is set in the dark, halfway through a change") {
        let p = StagePlay(1)
        let log = run(p, SCENES[1].seconds + CHANGE + 0.5)
        let set = sets(log).first
        t.equal(set.map(setIndex), 2)
        t.ok(abs((set?.at ?? -1) - (SCENES[1].seconds + CHANGE / 2)) < 0.1)
        let q = StagePlay(1); q.go(.change); q.t = CHANGE / 2
        t.ok(q.lights < 0.01, "the lights are out at that moment")
        t.equal(p.index, 2)
    }
    t.test("a whole performance: five scenes, the curtain, the interval, and round again") {
        let p = StagePlay(0)
        let log = run(p, total + CURTAIN + 2)
        t.equal(scenes(log), [0, 1, 2, 3, 4, 0])
        t.equal(sets(log).map(setIndex), [1, 2, 3, 4, 0])
        let reset = sets(log).last
        t.equal(reset?.phase, .interval)
    }
    t.test("the curtain is down for the whole interval and the lights with it") {
        let p = StagePlay(4)
        _ = run(p, SCENES[4].seconds + CURTAIN + 0.2)
        t.equal(p.phase, .interval)
        t.equal(p.curtain, 0)
        t.equal(p.lights, 0)
    }
    t.test("skip cuts a scene short and does nothing otherwise") {
        let p = StagePlay(2)
        _ = run(p, 5)
        p.skip()
        t.equal(p.phase, .change)
        p.skip()
        t.equal(p.phase, .change)
        let last = StagePlay(4); last.skip()
        t.equal(last.phase, .closing)
    }
    t.test("every scene has a title, a caption and cues in order inside it") {
        for s in SCENES {
            t.ok(!s.title.isEmpty && s.caption.count > 10 && s.seconds > 30)
            var last = 0.0
            for (at, _) in s.cues { t.ok(at > last && at < 1, "\(s.key) cue at \(at)"); last = at }
        }
    }
}
