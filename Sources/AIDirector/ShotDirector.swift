import Foundation
import CoreGraphics
import Combine
import QuartzCore
import FoundationModels

// MARK: - What Apple Intelligence decides

@Generable
enum DirSubject {
    case everyone
    case mainPerson
    case specificPerson
    case object
    case wholeScene
}

@Generable
enum DirShot {
    case wide
    case medium
    case closeUp
}

@Generable
enum DirFraming {
    case centered
    case headroom
    case leftThird
    case rightThird
}

@Generable
struct ShotPlan {
    @Guide(description: "everyone = keep all the people in the frame together. mainPerson = follow whoever is the main subject. specificPerson = follow the one person named in person.")
    var subject: DirSubject
    @Guide(description: "The letter of the person to follow when subject is specificPerson (for example A or B). Empty otherwise.")
    var person: String
    @Guide(description: "The number of the object to film when subject is object (1, 2 or 3, from the object list). Empty otherwise.")
    var object: String
    @Guide(description: "How tight the shot is. Ignored when subject is everyone.")
    var shot: DirShot
    @Guide(description: "Where the subject sits in the frame: centered, headroom (a little space above), leftThird or rightThird.")
    var framing: DirFraming
    @Guide(description: "Why, in at most 8 words.")
    var reason: String
    @Guide(description: "How worth keeping this moment is in a short highlight reel, 0 (dull) to 10 (a great moment: action, something new happening, a close detail).", .range(0...10))
    var highlight: Int
    @Guide(description: "Letters of any 'people' that are not real people in the room — reflections, faces on a screen or TV, posters, photos, statues. Empty if everyone is real.")
    var notReal: String
}

@Generable
enum PointKind { case person, object, spot, nothing }

@Generable
struct PointChoice {
    @Guide(description: "What the red arrow (from the user's fingertip) points at: a person, a labelled object, some other spot, or nothing worth filming.")
    var kind: PointKind
    @Guide(description: "The person's letter when kind is person. Empty otherwise.")
    var letter: String
    @Guide(description: "The object's number when kind is object. Empty otherwise.")
    var number: String
    @Guide(description: "What it is, in 1-4 words (for example: the red car, the dog, a coffee cup).")
    var what: String
    @Guide(description: "How worth filming it is, 0 (nothing / boring wall) to 10.", .range(0...10))
    var worth: Int
}

/// An AI camera operator driven by Apple Intelligence (the on-device model).
///
/// The model makes the calls — who to follow, how wide, how to frame. It is given steady facts (people keep the
/// same letter for as long as they are tracked, how long each has been in view, how big and where they are, whether
/// they move) and the choice it made last. It never steers: the fast Vision tracker does that, so the shot stays
/// smooth even though a language model answers only every couple of seconds.
///
/// To stay decisive instead of dithering, a different plan is only acted on after the model has proposed it twice
/// in a row and the current plan has run for at least 5 s. If Apple Intelligence is off, simple rules decide
/// instead (and the status says so).
@MainActor
public final class ShotDirector: ObservableObject {
    @Published public var isEnabled: Bool = UserDefaults.standard.bool(forKey: "ai.shotdirector") {
        didSet {
            UserDefaults.standard.set(isEnabled, forKey: "ai.shotdirector")
            isEnabled ? start() : stop()
        }
    }
    @Published public private(set) var statusText: String = ""
    @Published public private(set) var usingModel: Bool = false

    private weak var tracker: VisionTracker?
    private weak var camera: CameraRecordService?
    private var timer: Timer?

    // What has been seen
    private struct Memory { var first: Date; var last: Date; var x: CGFloat; var size: CGFloat; var vx: CGFloat; var dsize: CGFloat; var at: Date }
    private var memory: [Int: Memory] = [:]
    private var letters: [Int: String] = [:]
    private var nextLetter = 0

    // What was decided
    private struct Plan: Equatable {
        var subject: String      // everyone | main | person
        var personID: Int?
        var object: String? = nil   // label of the object being filmed, when subject == "object"
        var objectBox: CGRect? = nil
        var shot: String         // wide | medium | closeUp
        var framing: String      // centered | headroom | leftThird | rightThird
    }
    private var current: Plan?
    private var currentSince = Date.distantPast
    private var currentReason = ""
    private var proposal: Plan?
    private var proposalCount = 0

    private var asking = false
    private var lastAsk = Date.distantPast
    private var lastScene = Date.distantPast
    private var lastPointCheck = Date.distantPast
    private var lastPointHandled = Date.distantPast
    private var pendingPoint: (g: PointingGesture, since: Date)?
    private var spotCounter = 0
    private var lastSnapRequest = Date.distantPast
    private var ignoredIDs: Set<Int> = []
    private var gazeSince: Date?
    private var gazeSide: CGFloat = 0
    private var lastGazeSwitch = Date.distantPast
    /// The on-device model can look at pictures (iOS 27).
    private lazy var canSee: Bool = {
        if #available(iOS 27.0, *) { return SystemLanguageModel.default.capabilities.contains(.vision) }
        return false
    }()
    private var lastAskedIDs: Set<Int> = []
    /// When person detection was last switched (back) on. Objects may only be chosen once it has had a fair look.
    private var peopleModeSince = Date()
    private var lastFront: Bool?

    /// Person detection is off while an object is locked; put the tracker back on people.
    private func trackPeopleAgain(_ t: VisionTracker) {
        peopleModeSince = Date()
        guard t.targetMode == .tapObject else { return }
        t.directorDriving = true
        t.backToAuto()
        t.directorDriving = false
    }

    public func attach(tracker: VisionTracker, camera: CameraRecordService) {
        self.tracker = tracker
        self.camera = camera
        tracker.onManualChoice = { [weak self] in
            guard let self, self.isEnabled, !(self.tracker?.directorDriving ?? false) else { return }
            self.isEnabled = false          // the user took over
        }
        if isEnabled { start() }
    }

    private func start() {
        stop()
        memory = [:]; letters = [:]; nextLetter = 0
        current = nil; proposal = nil; proposalCount = 0; asking = false; lastAsk = .distantPast
        pointedAt = nil
        if let t = tracker { trackPeopleAgain(t) }   // never inherit an object lock from before
        lastFront = camera?.isUsingFrontCamera
        if case .available = SystemLanguageModel.default.availability { usingModel = true } else { usingModel = false }
        statusText = usingModel ? "Starting…" : "Apple Intelligence is off — using simple rules"
        NSLog("DIRECTOR started, brain=%@", usingModel ? "Apple Intelligence" : "rules")
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.tick() }
        }
    }

    private func stop() {
        timer?.invalidate(); timer = nil
        statusText = ""
        // Leaving an object locked would keep person detection off with nobody to undo it.
        if let c = current, c.subject == "object" || c.subject == "scene", let t = tracker { trackPeopleAgain(t) }
        current = nil
    }

    // MARK: Watching

    private func letter(for id: Int) -> String {
        if let l = letters[id] { return l }
        let l = String(UnicodeScalar(UInt8(65 + nextLetter % 26)))
        nextLetter += 1
        letters[id] = l
        return l
    }

    private func observe(_ t: VisionTracker, now: Date) {
        for p in t.people {
            let b = t.toPreview(p.boxUI)
            if var m = memory[p.id] {
                let dt = max(0.05, now.timeIntervalSince(m.at))
                m.vx = m.vx * 0.7 + ((b.midX - m.x) / dt) * 0.3
                m.dsize = m.dsize * 0.7 + ((b.height - m.size) / dt) * 0.3
                m.x = b.midX; m.size = b.height; m.last = now; m.at = now
                memory[p.id] = m
            } else {
                memory[p.id] = Memory(first: now, last: now, x: b.midX, size: b.height, vx: 0, dsize: 0, at: now)
                _ = letter(for: p.id)
            }
        }
        memory = memory.filter { now.timeIntervalSince($0.value.last) < 3 }
    }

    private func tick() {
        guard isEnabled, let t = tracker else { return }
        let now = Date()
        // Flipped camera: everything seen before is meaningless — start over on people.
        if let front = camera?.isUsingFrontCamera, front != lastFront {
            let first = lastFront == nil
            lastFront = front
            if !first {
                NSLog("DIRECTOR camera flipped → looking for people")
                memory = [:]; pointedAt = nil; proposal = nil; proposalCount = 0; lastAsk = now
                if current != nil { commit(Plan(subject: "main", personID: nil, shot: "medium", framing: "centered"), reason: "camera flipped", now: now) }
                trackPeopleAgain(t)
            }
        }
        observe(t, now: now)
        if now.timeIntervalSince(lastSnapRequest) > (hot ? 6.0 : 2.5) { lastSnapRequest = now; t.snapshotRequestPending = true }
        handlePointing(t, now: now)
        handleGaze(t, now: now)
        if pointedAt == nil { holdIsGaze = false }
        // A look is a glance: after 8 s go back to the user, so the next look can be seen.
        if holdIsGaze, pointedAt != nil, now.timeIntervalSince(pointedSince) > 8 { holdIsGaze = false; comeBack(reason: "back to you after the look") }
        // Following someone you pointed/looked at who has left: come back.
        if pointedAt != nil, let c = current, c.subject == "person", let id = c.personID, memory[id] == nil { comeBack(reason: "they left") }
        // Filming an object switches person detection off, so never stay on one for long: come back and look for people.
        if pointedAt == nil, let c = current, c.subject == "object", now.timeIntervalSince(currentSince) > 6 {
            commit(Plan(subject: "main", personID: nil, shot: "medium", framing: "centered"), reason: "back to people", now: now)
        }
        // Only people who have been in view for a full second count — passers-by don't change the plan.
        let stable = t.people.filter { !ignoredIDs.contains($0.id) && now.timeIntervalSince(memory[$0.id]?.first ?? now) >= 1.0 }
        if stable.isEmpty || pointedAt != nil, now.timeIntervalSince(lastScene) > (hot ? 20.0 : 10.0) { lastScene = now; t.sceneRequestPending = true }
        guard !stable.isEmpty || t.sceneReport != nil else { statusText = "Looking at the scene…"; return }

        if usingModel {
            let ids = Set(stable.map { $0.id })
            let due = now.timeIntervalSince(lastAsk) >= (current != nil ? (hot ? 30.0 : 15.0) : (hot ? 8.0 : 4.0))
            let changed = ids != lastAskedIDs && now.timeIntervalSince(lastAsk) >= 0.8
            // Don't make Apple Intelligence think while the subject is on the move: that's when tracking needs every frame.
            let moving = t.people.first(where: { $0.isTarget }).flatMap { memory[$0.id] }.map { abs($0.vx) > 0.06 } ?? false
            if moving, current != nil, !changed { lastAsk = max(lastAsk, now.addingTimeInterval(-8)) }   // try again ~2 s later
            else if !asking, due || changed {
                ask(stable: stable, tracker: t, now: now)
            }
        } else {
            if !stable.isEmpty { consider(rules(stable: stable, tracker: t), reason: "simple rules", stable: stable, now: now) }
        }
    }

    // MARK: Pointing — "film that"

    /// What the user pointed at, held until they say/show "come back" or Apple Intelligence finds it dull.
    private(set) var pointedAt: String? {
        didSet {   // starting to film something else: remember where the subject was, to come back to
            if oldValue == nil, let p = pointedAt, p != "x" { CommandBus.shared.coordinator?.markHome() }
        }
    }
    private var pointedSince = Date.distantPast
    private var dullCount = 0
    private var samples: [PointingGesture] = []

    /// "No thanks": shake the gimbal's head, then come back to the user.
    func refuse(_ reason: String) {
        guard pointedAt != nil else { return }
        NSLOG_DIR("refuse: \(reason)")
        statusText = "No — \(reason)"
        pointedAt = nil
        Task { @MainActor in
            await CommandBus.shared.coordinator?.shakeHead()
            self.pointedAt = "x"           // comeBack() needs a hold to release
            self.comeBack(reason: reason)
        }
    }

    /// "Come back" — by voice, typing, or an open hand.
    @discardableResult
    func comeBack(reason: String = "back to you") -> Bool {
        guard pointedAt != nil else { return false }
        pointedAt = nil; dullCount = 0
        commit(Plan(subject: "main", personID: nil, shot: "medium", framing: "centered"), reason: reason, now: Date())
        // Turn back to where the subject was (and look around once if they're not there).
        Task { await CommandBus.shared.coordinator?.returnHome() }
        return true
    }

    private func handlePointing(_ t: VisionTracker, now: Date) {
        if now.timeIntervalSince(lastPointCheck) > (hot ? 0.8 : 0.35) { lastPointCheck = now; t.pointRequestPending = true }
        if let g = t.pointing, samples.last?.at != g.at, now.timeIntervalSince(lastHandLog) > 1 {
            lastHandLog = now
            NSLOG_DIR(String(format: "hand seen: %@ at x=%.2f y=%.2f", g.openPalm ? "open palm" : "pointing", g.origin.x, g.origin.y))
        }
        if let g = t.pointing, !samples.contains(where: { $0.at == g.at }) { samples.append(g) }
        // The arm held straight out counts as pointing too (works at a distance, where fingers are too small).
        if let a = t.armPointing, now.timeIntervalSince(lastArmSample) > 0.1 {
            lastArmSample = now
            samples.append(PointingGesture(origin: a.origin, direction: a.direction, at: now))
            if now.timeIntervalSince(lastHandLog) > 1 {
                lastHandLog = now
                NSLOG_DIR(String(format: "arm pointing at x=%.2f y=%.2f dir=(%.2f, %.2f)", a.origin.x, a.origin.y, a.direction.dx, a.direction.dy))
            }
        }
        samples.removeAll { now.timeIntervalSince($0.at) > 1.5 }

        // Open hand for about a second → come back.
        if pointedAt != nil, samples.filter({ $0.openPalm }).count >= 3 {
            samples.removeAll(); NSLOG_DIR("open hand → come back"); comeBack(reason: "you showed an open hand")
            return
        }
        if pendingPoint == nil, now.timeIntervalSince(lastPointHandled) > 2.0 {
            // Two or more recent pointing frames that agree on where the finger is and which way it points.
            // A hand along the bottom edge is the one holding the phone/gimbal, not pointing.
            let pts = samples.filter { !$0.openPalm && $0.origin.y < 0.92 }
            if let last = pts.last {
                let agree = pts.filter { hypot($0.origin.x - last.origin.x, $0.origin.y - last.origin.y) < 0.15
                    && ($0.direction.dx * last.direction.dx + $0.direction.dy * last.direction.dy) > 0.7 }
                // Held for real: three matching looks over about a third of a second (checked ~7× a second).
                if agree.count >= 3, let first = agree.first, last.at.timeIntervalSince(first.at) >= 0.45 {
                    let n = CGFloat(agree.count)
                    let o = CGPoint(x: agree.map { $0.origin.x }.reduce(0, +) / n, y: agree.map { $0.origin.y }.reduce(0, +) / n)
                    var dx = agree.map { $0.direction.dx }.reduce(0, +), dy = agree.map { $0.direction.dy }.reduce(0, +)
                    let len = max(0.001, hypot(dx, dy)); dx /= len; dy /= len
                    pendingPoint = (PointingGesture(origin: o, direction: CGVector(dx: dx, dy: dy), at: now), now)
                    samples.removeAll()
                    t.sceneRequestPending = true           // look at what is there to be pointed at
                    statusText = "Pointing seen — looking…"
                    return
                }
            }
        }
        guard let pp = pendingPoint, now.timeIntervalSince(pp.since) > 0.6 else { return }
        pendingPoint = nil; lastPointHandled = now
        let o = t.toPreview(pp.g.origin), d = pp.g.direction
        NSLOG_DIR(String(format: "pointing geometry: finger at x=%.2f y=%.2f, pointing %@ (dx=%.2f dy=%.2f)", o.x, o.y, d.dx > 0.3 ? "right" : d.dx < -0.3 ? "left" : "up/down", d.dx, d.dy))
        struct Cand { var center: CGPoint; var kind: Int; var id: Int?; var label: String; var box: CGRect? }
        var cands: [Cand] = []
        for p in t.people {
            let b = t.toPreview(p.boxUI)
            if b.insetBy(dx: -0.12, dy: -0.25).contains(o) { continue }       // that's the person doing the pointing
            cands.append(Cand(center: CGPoint(x: b.midX, y: b.midY), kind: 0, id: p.id, label: "person \(letter(for: p.id))", box: nil))
        }
        for obj in t.sceneReport?.objects ?? [] {
            let b = t.toPreview(obj.box)
            if b.contains(o) && b.width * b.height > 0.25 { continue }          // huge region around the hand itself
            cands.append(Cand(center: CGPoint(x: b.midX, y: b.midY), kind: 1, id: nil, label: obj.label, box: obj.box))
        }
        // The thing nearest the line the finger draws (in front of the finger, within ~30°).
        var best: (Cand, CGFloat)?
        for c in cands {
            let vx = c.center.x - o.x, vy = c.center.y - o.y
            let along = vx * d.dx + vy * d.dy
            guard along > 0.03 else { continue }
            let off = abs(vx * d.dy - vy * d.dx)
            // People get a wider cone and a head start: pointing toward someone means "film them".
            let isPerson = c.kind == 0
            guard off < along * (isPerson ? 0.8 : 0.6) + (isPerson ? 0.10 : 0.06) else { continue }
            let score = (off + along * 0.15) * (isPerson ? 0.6 : 1.0)
            if best == nil || score < best!.1 { best = (c, score) }
        }
        if best == nil {
            // Nothing on the line: the person standing closest to where the finger points, if anyone is near it.
            let spot = CGPoint(x: o.x + d.dx * 0.35, y: o.y + d.dy * 0.35)
            if let c = cands.filter({ $0.kind == 0 }).min(by: { hypot($0.center.x - spot.x, $0.center.y - spot.y) < hypot($1.center.x - spot.x, $1.center.y - spot.y) }),
               hypot(c.center.x - spot.x, c.center.y - spot.y) < 0.35 { best = (c, 0) }
        }
        let plan: Plan
        let what: String
        if let (c, _) = best {
            what = c.label
            if c.kind == 0, let id = c.id { plan = Plan(subject: "person", personID: id, shot: "medium", framing: "centered") }
            else { plan = Plan(subject: "object", object: c.label, objectBox: c.box, shot: "medium", framing: "centered") }
        } else {
            // Nothing there to name: go where the finger points.
            spotCounter += 1
            let target = CGPoint(x: min(max(o.x + d.dx * 0.35, 0.08), 0.92), y: min(max(o.y + d.dy * 0.35, 0.08), 0.92))
            let box = CGRect(x: target.x - 0.08, y: target.y - 0.08, width: 0.16, height: 0.16)
            what = "where you point"
            plan = Plan(subject: "object", object: "spot \(spotCounter)", objectBox: box, shot: "medium", framing: "centered")
        }
        // Move NOW on the geometry — waiting seconds for the model looked like "nothing happens".
        applyPoint(plan, what)
        let geometricSpot = best == nil
        let pointID = what
        // Then let Apple Intelligence look at the picture with the arrow drawn on it, and correct the choice if it disagrees.
        if usingModel, canSee, let snap = t.snapshot, now.timeIntervalSince(t.snapshotAt) < 2.5 {
            // Leave out the person doing the pointing — they aren't what they're pointing at.
            let people = t.people.filter { !ignoredIDs.contains($0.id) && !t.toPreview($0.boxUI).insetBy(dx: -0.12, dy: -0.25).contains(o) }
            let objs = t.sceneReport?.objects ?? []
            var marks = people.map { SceneSketch.Mark(box: $0.boxUI, tag: letter(for: $0.id), person: true) }
            marks += objs.enumerated().map { SceneSketch.Mark(box: $0.element.box, tag: "\($0.offset + 1)", person: false) }
            let img = SceneSketch.draw(snap, marks: marks, arrow: (pp.g.origin, pp.g.direction))
            let ids = Dictionary(uniqueKeysWithValues: people.map { (letter(for: $0.id), $0.id) })
            let names = people.map { "person \(letter(for: $0.id))" } + objs.enumerated().map { "object \($0.offset + 1): \($0.element.label)" }
            Task { @MainActor in
                guard let c = await Self.askPoint(img, names: names) else { return }      // keep the geometric choice
                NSLOG_DIR("pointing model → \(c.kind) \(c.letter)\(c.number) “\(c.what)” worth \(c.worth)")
                guard self.pointedAt == pointID else { return }    // user already moved on / came back
                if c.kind == .nothing || c.worth <= 1 {
                    // Only overrule the geometry when it had nothing named there either.
                    if geometricSpot { self.refuse("nothing worth filming there") }
                    return
                }
                switch c.kind {
                case .person:
                    if let id = ids[c.letter.trimmingCharacters(in: .whitespaces).uppercased()], plan.personID != id {
                        self.applyPoint(Plan(subject: "person", personID: id, shot: "medium", framing: "centered"), c.what.isEmpty ? "person \(c.letter)" : c.what)
                    }
                case .object:
                    if let n = Int(c.number.trimmingCharacters(in: .whitespaces)), objs.indices.contains(n - 1), plan.objectBox != objs[n - 1].box {
                        let o = objs[n - 1]
                        self.applyPoint(Plan(subject: "object", object: c.what.isEmpty ? o.label : c.what, objectBox: o.box, shot: "medium", framing: "centered"), c.what.isEmpty ? o.label : c.what)
                    }
                default: break
                }
            }
        }
    }

    private func applyPoint(_ plan: Plan, _ what: String) {
        let now = Date()
        NSLOG_DIR("pointing → \(what)")
        commit(plan, reason: "you pointed at \(what)", now: now)
        pointedAt = what; pointedSince = now; dullCount = 0; holdIsGaze = false
        ReelTimeline.shared.note(shot: "pointed", reason: "you pointed at \(what)", score: 0.9)
    }

    nonisolated private static func askPoint(_ image: CGImage, names: [String]) async -> PointChoice? {
        guard #available(iOS 27.0, *) else { return nil }
        let text = """
        The red arrow starts at the user's fingertip and shows where they are pointing. People have yellow boxes with \
        a letter; objects have blue boxes with a number. Labelled: \(names.isEmpty ? "nothing" : names.joined(separator: ", ")). \
        What are they pointing at? Prefer a person or a labelled object if the arrow passes close to it.
        """
        return await withTaskGroup(of: PointChoice?.self) { group in
            group.addTask {
                do {
                    let session = LanguageModelSession(instructions: "You help a camera gimbal understand what a person is pointing at in a photo.")
                    return try await session.respond(generating: PointChoice.self) {
                        text
                        Attachment(image)
                    }.content
                } catch { NSLog("DIRECTOR point model error: %@", String(describing: error)); return nil }
            }
            group.addTask { try? await Task.sleep(nanoseconds: 10_000_000_000); return nil }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    // MARK: Looking — "film who I'm looking at"

    private var lastGazeLog = Date.distantPast
    private var lastHandLog = Date.distantPast
    /// Phone is warm: think and look less often (the arm pointing from the body pose keeps working).
    private var hot: Bool { ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue }
    private var lastArmSample = Date.distantPast
    private func handleGaze(_ t: VisionTracker, now: Date) {
        guard pointedAt == nil, pendingPoint == nil, now.timeIntervalSince(lastGazeSwitch) > 6,
              let me = t.people.first(where: { $0.isTarget }), t.people.count >= 2 else { gazeSince = nil; return }
        let g = t.trackedGazeX
        if now.timeIntervalSince(lastGazeLog) > 1 { lastGazeLog = now; NSLOG_DIR(String(format: "gaze %.2f with %d people", g, t.people.count)) }
        guard abs(g) > 0.3 else { gazeSince = nil; return }
        let side: CGFloat = g > 0 ? 1 : -1
        if gazeSince == nil || gazeSide != side { gazeSince = now; gazeSide = side; return }
        guard now.timeIntervalSince(gazeSince!) > 1.0 else { return }
        let myX = t.toPreview(me.boxUI).midX
        let others = t.people.filter { $0.id != me.id && !ignoredIDs.contains($0.id) }
            .filter { (t.toPreview($0.boxUI).midX - myX) * side > 0.05 }
        guard let them = others.min(by: { abs(t.toPreview($0.boxUI).midX - myX) < abs(t.toPreview($1.boxUI).midX - myX) }) else { return }
        gazeSince = nil; lastGazeSwitch = now
        let who = "person \(letter(for: them.id))"
        NSLOG_DIR("looking → \(who)")
        commit(Plan(subject: "person", personID: them.id, shot: "medium", framing: "centered"), reason: "you looked at \(who)", now: now)
        pointedAt = who; pointedSince = now; dullCount = 0; holdIsGaze = true
    }
    /// The current hold came from a look (not a point): it's a glance, so it ends by itself.
    private var holdIsGaze = false

    // MARK: Asking Apple Intelligence

    private func describe(_ stable: [PersonInfo], tracker t: VisionTracker, now: Date) -> String {
        var lines: [String] = []
        lines.append("Frame: \(camera?.isLandscape == true ? "landscape" : "portrait"), \(camera?.isUsingFrontCamera == true ? "front" : "rear") camera, zoom \(String(format: "%.1f", Double(camera?.liveZoomFactor ?? 1)))x.")
        if let r = t.sceneReport {
            if !r.labels.isEmpty { lines.append("The scene looks like: \(r.labels.joined(separator: ", ")).") }
            if r.objects.isEmpty { lines.append("No distinct objects found.") }
            for (i, o) in r.objects.enumerated() {
                let b = t.toPreview(o.box)
                lines.append(String(format: "Object %d: %@ at x=%.2f y=%.2f, %.0f%% of the frame width", i + 1, o.label, b.midX, b.midY, b.width * 100))
            }
        }
        lines.append(stable.isEmpty ? "No people in view." : "People in view (x: 0 = left edge, 1 = right edge; face = face height as % of the frame height, bigger = closer):")
        for p in stable {
            let b = t.toPreview(p.boxUI)
            let m = memory[p.id]
            let inView = Int(now.timeIntervalSince(m?.first ?? now))
            var move = "standing still"
            if let m {
                if m.vx > 0.04 { move = "moving right" } else if m.vx < -0.04 { move = "moving left" }
                if m.dsize > 0.02 { move += ", getting closer" } else if m.dsize < -0.02 { move += ", moving away" }
            }
            lines.append(String(format: "%@: x=%.2f face=%.0f%%, in view %ds, %@%@", letter(for: p.id), b.midX, b.height * 100, inView, move,
                                p.isTarget ? ", currently the main target" : ""))
        }
        if let c = current {
            let who = c.subject == "object" ? "the \(c.object ?? "object")" : c.subject == "person" ? "person \(c.personID.flatMap { letters[$0] } ?? "?")" : (c.subject == "everyone" ? "everyone" : "the main person")
            lines.append("Current plan (held \(Int(now.timeIntervalSince(currentSince))) s): follow \(who), \(c.shot) shot, \(c.framing) framing.")
        } else {
            lines.append("No plan yet.")
        }
        if let p = pointedAt {
            lines.append("The user pointed the camera at \(p) \(Int(now.timeIntervalSince(pointedSince))) s ago. Keep filming it; only the highlight score matters now — give a low score (0-3) only if it has become dull or there is nothing worth watching there any more.")
        }
        return lines.joined(separator: "\n")
    }

    private static let instructions = """
    You are a professional camera operator directing an automatic tracking gimbal. Decide who the gimbal follows,
    how tight the shot is and how the subject is framed.

    Be decisive and steady. Repeat the current plan unless the scene has clearly changed — people arriving or
    leaving, one person becoming clearly the focus, or the group spreading out. Never change just to change.

    Who: use everyone when two or more people are together and none clearly matters more (they are similar in
    size, close in x, and have been there a while). Use mainPerson for one clear subject — the biggest, most
    central, or the only person. Use specificPerson only when one person is clearly the subject while others
    stay in the background (name their letter). Ignore people who just walked through.

    Beyond people: you also get what the scene looks like and the main objects in it. When there is no person (or
    the action is clearly on a thing — a car being washed, food, a pet, a product), use object to film the most
    interesting one, or wholeScene to hold a wide establishing view. Alternate: after a few seconds on a detail,
    show the wholeScene again. Compose like an editor — pick what is worth watching, not just what is biggest.

    When a picture is attached, it is the live camera view: people are yellow boxes with their letter, objects are
    blue boxes with their number. Trust the picture. Anything that is not a real person in the room — a reflection,
    a face on a screen or TV, a poster, a photo — goes in notReal and must never be followed. Score highlight from
    what you actually see.

    Shot: wide for three or more people or a moving subject, medium by default, closeUp only for one person
    who is standing still. Framing: centered by default; headroom for a single person standing still;
    leftThird or rightThird only when the subject faces into the empty side. Keep reasons very short.
    """

    private var lastPicture = Date.distantPast
    private var lastPictureIDs: Set<Int> = []
    private func ask(stable: [PersonInfo], tracker t: VisionTracker, now: Date) {
        asking = true
        lastAsk = now
        lastAskedIDs = Set(stable.map { $0.id })
        let scene = describe(stable, tracker: t, now: now)
        let idForLetter = Dictionary(uniqueKeysWithValues: stable.map { (letter(for: $0.id), $0.id) })
        var image: CGImage?
        // Looking at a picture is heavy (tracking drops to ~5 fps for several seconds), so only send one when it
        // matters: nobody in view, the people changed, holding a pointed target, or every 30 s at most.
        let needPicture = stable.isEmpty || lastAskedIDs != lastPictureIDs || pointedAt != nil || now.timeIntervalSince(lastPicture) > 30
        if canSee, needPicture, !hot, let snap = t.snapshot, now.timeIntervalSince(t.snapshotAt) < 3 {
            lastPicture = now; lastPictureIDs = lastAskedIDs
            var marks = stable.map { SceneSketch.Mark(box: $0.boxUI, tag: letter(for: $0.id), person: true) }
            marks += (t.sceneReport?.objects ?? []).enumerated().map { SceneSketch.Mark(box: $0.element.box, tag: "\($0.offset + 1)", person: false) }
            image = SceneSketch.draw(snap, marks: marks)
        }
        Task { @MainActor in
            defer { asking = false }
            guard let plan = await Self.askModel(scene, image: image) else { return }
            // Not real people (reflections, screens, posters): never follow them again.
            let fake = Set(plan.notReal.uppercased().compactMap { idForLetter[String($0)] })
            if !fake.isEmpty {
                self.ignoredIDs.formUnion(fake)
                t.setIgnoredPeople(self.ignoredIDs)
                NSLOG_DIR("not real: \(plan.notReal)")
                if let tgt = t.people.first(where: { $0.isTarget }), fake.contains(tgt.id) {
                    t.directorDriving = true; t.backToAuto(); t.directorDriving = false
                }
            }
            if self.pointedAt != nil {
                ReelTimeline.shared.note(shot: "pointed", reason: plan.reason, score: Double(plan.highlight) / 10)
                self.dullCount = plan.highlight <= 3 ? self.dullCount + 1 : 0
                let held = Date().timeIntervalSince(self.pointedSince)
                NSLOG_DIR("pointed hold: highlight \(plan.highlight) dull×\(self.dullCount) after \(Int(held))s")
                if held < 9, plan.highlight <= 1 { self.refuse("not worth filming") }           // first look: no thanks
                else if self.dullCount >= 2, held > 10 { self.refuse("nothing interesting there now") }
                return
            }
            var subject = "main"
            var pid: Int?
            var obj: SceneObject?
            switch plan.subject {
            case .everyone: subject = stable.count >= 2 ? "everyone" : "main"
            case .mainPerson: subject = "main"
            case .object, .wholeScene:
                subject = plan.subject == .object ? "object" : "scene"
                if subject == "object" {
                    let n = Int(plan.object.trimmingCharacters(in: .whitespaces)) ?? 1
                    let objs = t.sceneReport?.objects ?? []
                    if objs.indices.contains(n - 1) { obj = objs[n - 1] } else { subject = "scene" }
                }
            case .specificPerson:
                if let id = idForLetter[plan.person.trimmingCharacters(in: .whitespaces).uppercased()] { subject = "person"; pid = id }
            }
            // People always win: objects and the empty scene are only for when nobody is in view.
            if !stable.isEmpty, subject == "object" || subject == "scene" { subject = "main"; obj = nil }
            // Only once person detection has looked for 4 s and found nobody.
            if subject == "object" || subject == "scene",
               Date().timeIntervalSince(self.peopleModeSince) < 4 || !t.people.isEmpty { subject = "main"; obj = nil }
            let shot = ["wide", "medium", "closeUp"][[DirShot.wide, .medium, .closeUp].firstIndex(of: plan.shot) ?? 1]
            let framing = ["centered", "headroom", "leftThird", "rightThird"][[DirFraming.centered, .headroom, .leftThird, .rightThird].firstIndex(of: plan.framing) ?? 0]
            NSLOG_DIR("model → \(subject)\(pid.map { " \(self.letters[$0] ?? "?")" } ?? "") \(shot) \(framing) — \(plan.reason)")
            ReelTimeline.shared.note(shot: "\(subject) \(shot)", reason: plan.reason, score: Double(plan.highlight) / 10)
            consider(Plan(subject: subject, personID: pid, object: obj?.label, objectBox: obj?.box, shot: shot, framing: framing), reason: plan.reason, stable: stable, now: Date())
        }
    }

    nonisolated private static func askModel(_ scene: String, image: CGImage?) async -> ShotPlan? {
        await withTaskGroup(of: ShotPlan?.self) { group in
            group.addTask {
                do {
                    let session = LanguageModelSession(instructions: instructions)
                    if #available(iOS 27.0, *), let image {
                        return try await session.respond(generating: ShotPlan.self) {
                            scene
                            Attachment(image)
                        }.content
                    }
                    return try await session.respond(to: scene, generating: ShotPlan.self).content
                } catch {
                    NSLog("DIRECTOR model error: %@", String(describing: error))
                    return nil
                }
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: (image == nil ? 12 : 15) * 1_000_000_000)   // a slow answer must never stall anything
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    // MARK: Fallback when Apple Intelligence is off

    private func rules(stable: [PersonInfo], tracker t: VisionTracker) -> Plan {
        let boxes = stable.map { t.toPreview($0.boxUI) }
        let biggest = boxes.map { $0.height }.max() ?? 0
        let similar = boxes.filter { $0.height >= biggest * 0.45 }
        let spread = (similar.map { $0.midX }.max() ?? 0) - (similar.map { $0.midX }.min() ?? 0)
        let group = similar.count >= 2 && spread <= 0.8
        return Plan(subject: group ? "everyone" : "main", personID: nil, shot: stable.count >= 3 ? "wide" : "medium", framing: "centered")
    }

    // MARK: Being firm

    private func consider(_ plan: Plan, reason: String, stable: [PersonInfo], now: Date) {
        if pointedAt != nil { return }      // filming what the user pointed at
        guard let cur = current else { commit(plan, reason: reason, now: now); return }
        // The person we were following is gone: don't wait.
        if cur.subject == "person", let id = cur.personID, !stable.contains(where: { $0.id == id }) {
            commit(plan, reason: reason, now: now); return
        }
        if plan == cur {
            proposal = nil; proposalCount = 0
            currentReason = reason
            statusText = label(cur, stable.count, reason)
            return
        }
        if proposal == plan { proposalCount += 1 } else { proposal = plan; proposalCount = 1 }
        // A different plan must be proposed twice running, and the current plan must have run for 5 s.
        if proposalCount >= 2, now.timeIntervalSince(currentSince) > 5 { commit(plan, reason: reason, now: now) }
    }

    private func label(_ p: Plan, _ n: Int, _ reason: String) -> String {
        let what: String
        switch p.subject {
        case "everyone": what = "all \(n) in frame"
        case "object": what = "the \(p.object ?? "object")"
        case "scene": what = "the whole scene"
        case "person": what = "person \(p.personID.flatMap { letters[$0] } ?? "?")"
        default: what = "the main person"
        }
        return "\(what) · \(reason)"
    }

    private func commit(_ plan: Plan, reason: String, now: Date) {
        guard let t = tracker else { return }
        let old = current
        NSLog("DIRECTOR commit %@%@ %@ %@ — %@", plan.subject, plan.personID.map { " #\($0)" } ?? "", plan.shot, plan.framing, reason)
        current = plan; currentSince = now; currentReason = reason; proposal = nil; proposalCount = 0
        t.directorDriving = true
        defer { t.directorDriving = false }

        // Only touch what actually changed (switching the subject resets the tracker's state).
        if old?.subject != plan.subject || old?.personID != plan.personID || old?.object != plan.object {
            switch plan.subject {
            case "object":
                if let b = plan.objectBox {
                    t.lockOnPoint(t.toPreview(CGPoint(x: b.midX, y: b.midY)), boxSize: max(0.1, min(0.6, max(b.width, b.height))))
                }
            case "scene": t.clearLock()
            case "everyone": t.selectGroup()
            case "person": if let id = plan.personID { t.selectPerson(id: id) } else { t.backToAuto() }
            default: t.backToAuto()
            }
        }
        if plan.subject == "person" || plan.subject == "main", old?.subject == "object" || old?.subject == "scene" { t.isTrackingEnabled = true; peopleModeSince = now }
        if plan.subject != "everyone", plan.subject != "object", plan.subject != "scene", old?.shot != plan.shot || old?.subject == "everyone" {
            switch plan.shot {
            case "wide": t.autoZoomMode = .autoWideAction
            case "closeUp": t.autoZoomMode = .autoCloseUp
            default: t.autoZoomMode = .autoMediumVlog
            }
        }
        if old?.framing != plan.framing {
            switch plan.framing {
            case "headroom": t.compositionPreset = .upperThirdHeadroom
            case "leftThird": t.compositionPreset = .leftThird
            case "rightThird": t.compositionPreset = .rightThird
            default: t.compositionPreset = .deadCenter
            }
        }
        statusText = label(plan, t.people.count, reason)
    }
}

private func NSLOG_DIR(_ s: String) { NSLog("DIRECTOR %@", s) }
