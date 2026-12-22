//
//  DebugTestSupport.swift
//  gym-bro
//
//  DEBUG-only support for automated testing of the workout-history-editing,
//  in-workout set-editing and progression-suggestion features.
//
//  Activated via launch arguments (see GymBroApp):
//    --run-logic-tests   Runs DebugLogicTests against the production
//                        persistence / engine functions and writes a
//                        PASS/FAIL report to Documents/logic-test-results.txt
//    --seed-test-data    Seeds the live model container with deterministic
//                        data (splits, exercises, historical sessions incl.
//                        one that fires the progression trigger) for manual /
//                        screenshot-driven UI testing.
//
//  Everything here is wrapped in #if DEBUG so it can safely stay in the repo
//  and is stripped from release builds.
//

#if DEBUG
import Foundation
import SwiftData

enum DebugTestFlags {
    static var runLogicTests: Bool { CommandLine.arguments.contains("--run-logic-tests") }
    static var seedTestData: Bool { CommandLine.arguments.contains("--seed-test-data") }
    /// Wipes the persistent store before seeding so automated UI tests get a
    /// deterministic starting point on every launch (the store is otherwise
    /// persisted between launches and mutated by the tests themselves).
    static var resetStore: Bool { CommandLine.arguments.contains("--uitest-reset") }
}

// MARK: - Logic Tests

@MainActor
enum DebugLogicTests {

    private static var report: [String] = []
    private static var passCount = 0
    private static var failCount = 0
    private static var knownIssueCount = 0

    private static func check(_ name: String, _ condition: Bool, _ detail: String = "") {
        if condition {
            passCount += 1
            log("PASS  \(name)\(detail.isEmpty ? "" : " — \(detail)")")
        } else {
            failCount += 1
            log("FAIL  \(name)\(detail.isEmpty ? "" : " — \(detail)")")
        }
    }

    /// Characterization assert: pins down *currently accepted but questionable*
    /// behaviour. A satisfied condition is reported as KNOWN-ISSUE (not PASS)
    /// and counted separately so the summary never claims this is desired.
    /// A violated condition is still a hard FAIL (the characterization drifted).
    private static func checkKnownIssue(_ name: String, _ condition: Bool, _ detail: String = "") {
        if condition {
            knownIssueCount += 1
            log("KNOWN-ISSUE (characterization)  \(name)\(detail.isEmpty ? "" : " — \(detail)")")
        } else {
            failCount += 1
            log("FAIL  \(name)\(detail.isEmpty ? "" : " — \(detail)")")
        }
    }

    private static func log(_ line: String) {
        report.append(line)
        print("LOGICTEST \(line)")
    }

    static func run(context: ModelContext) {
        report.removeAll(); passCount = 0; failCount = 0; knownIssueCount = 0
        log("==== gym-bro logic tests ====")

        testProgressionTrigger_C(context)
        testProgressionFiresDuringActiveSession_Suspicion1(context)
        testCurrentSetNumberAfterDelete_Suspicion2(context)
        testFinalTargetSetPromotesFinishExercise(context)
        testWeightRatioEmptySessions_Suspicion3(context)
        testIncreaseReminderUsesRealSessions_Fix1(context)
        testSetTimeReorderNoWrongSkip_Suspicion4(context)
        testOutOfRangeSetTime_Suspicion5(context)
        testPersonalRecordRecompute_Suspicion6(context)
        testAddEditDeleteRoundTrip_FlowA(context)
        testReplaceExerciseIsSessionScoped_R1(context)
        testReplaceWithExerciseAlreadyInSplit_R2(context)
        testNextExerciseAfterReplacement_R3(context)
        testSplitOrderPersistsAcrossSave_O1(context)
        testLegacySplitWithoutStoredOrder_O2(context)
        testExercisesMissingFromOrderGoLast_O3(context)
        testStartSessionUsesSplitOrder_O4(context)
        testWorkoutExportEncoder_E1(context)
        testTrainingFeatures(context)
        testAssistanceMigration(context)

        log("==== summary: \(passCount) passed, \(knownIssueCount) known-issue, \(failCount) failed ====")
        writeReport()
    }

    private static func writeReport() {
        let text = report.joined(separator: "\n") + "\n"
        if let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
            let url = dir.appendingPathComponent("logic-test-results.txt")
            try? text.write(to: url, atomically: true, encoding: .utf8)
        }
    }

    // MARK: helpers

    private static func day(_ offset: Int) -> Date {
        Calendar.current.date(byAdding: .day, value: offset, to: Date())!
    }

    // MARK: - Suspicion C / progression trigger

    private static func testProgressionTrigger_C(_ context: ModelContext) {
        let ctx = context
        let location = GymLocation(name: "Test Gym", sortOrder: 0)
        let exercise = Exercise(name: "Chest Press", targetWeight: 30, targetSets: 4, minReps: 8, maxReps: 12)
        ctx.insert(location); ctx.insert(exercise)

        let plan: [(Int, Int)] = [(-21, 10), (-14, 13), (-7, 14), (-1, 12)]
        for (days, reps) in plan {
            let base = day(days)
            let session = WorkoutSession(startTime: base, endTime: base.addingTimeInterval(3600), gymLocation: location)
            ctx.insert(session)
            for i in 0..<4 {
                let s = WorkoutSet(startTime: base.addingTimeInterval(Double(i) * 300), weight: 30, reps: reps,
                                   exercise: exercise, session: session)
                ctx.insert(s)
            }
        }

        guard let suggestion = ProgressionEngine.evaluate(exercise: exercise, at: location) else {
            check("C.progression evaluate returns a suggestion", false); return
        }
        check("C.progression suggestsIncrease", suggestion.suggestsIncrease,
              "triggers=\(suggestion.triggers.map { $0.title })")
        check("C.progression suggestedWeight > target (30)", suggestion.suggestedWeight > 30,
              "suggested=\(suggestion.suggestedWeight)")
        // weightStep = 1.0 -> must be integral
        check("C.progression suggestedWeight rounded to 1kg",
              suggestion.suggestedWeight.truncatingRemainder(dividingBy: 1) == 0,
              "suggested=\(suggestion.suggestedWeight)")
        check("C.progression suggestedWeight == 35", suggestion.suggestedWeight == 35,
              "suggested=\(suggestion.suggestedWeight)")
    }

    // MARK: - Suspicion 1: banner fires during the very session that satisfies it

    private static func testProgressionFiresDuringActiveSession_Suspicion1(_ context: ModelContext) {
        let ctx = context
        let location = GymLocation(name: "Test Gym", sortOrder: 0)
        // Exercise whose only history is the CURRENTLY ACTIVE (unfinished) session.
        let exercise = Exercise(name: "Row", targetWeight: 40, targetSets: 3, minReps: 6, maxReps: 10)
        ctx.insert(location); ctx.insert(exercise)

        // Active session: endTime == nil, all target sets at max reps >= target.
        let active = WorkoutSession(startTime: Date(), endTime: nil, gymLocation: location)
        ctx.insert(active)
        for i in 0..<3 {
            let s = WorkoutSet(startTime: Date().addingTimeInterval(Double(i) * 120), weight: 40, reps: 10,
                               exercise: exercise, session: active)
            ctx.insert(s)
        }

        let suggestion = ProgressionEngine.evaluate(exercise: exercise, at: location)
        let fires = suggestion?.suggestsIncrease ?? false
        check("1.progression excludes unfinished sessions", !fires,
                        "fires=\(fires); detail=\(suggestion?.triggers.first?.detail ?? "nil")")
    }

    // MARK: - Suspicion 2: currentSetNumber desync after deleting a set mid-workout

    private static func testCurrentSetNumberAfterDelete_Suspicion2(_ context: ModelContext) {
        let ctx = context
        let exercise = Exercise(name: "Squat", targetWeight: 60, targetSets: 3, minReps: 5, maxReps: 8)
        let split = Split(name: "Legs")
        split.setExercises([exercise])
        ctx.insert(exercise); ctx.insert(split)

        let session = WorkoutSession(startTime: Date(), split: split)
        ctx.insert(session)
        var sets: [WorkoutSet] = []
        for i in 0..<3 {
            let s = WorkoutSet(startTime: Date().addingTimeInterval(Double(i) * 120), weight: 60, reps: 6,
                               exercise: exercise, session: session)
            ctx.insert(s); sets.append(s)
            session.sets = (session.sets ?? []) + [s]
        }

        let sm = SessionManager()
        sm.configureForTesting(split: split, session: session, context: ctx)

        check("2.currentSetNumber == 4 after 3 logged sets", sm.currentSetNumber == 4,
              "value=\(sm.currentSetNumber)")

        // Delete one set via production API (context menu path).
        WorkoutPersistence.deleteSet(sets[2], in: ctx)
        check("2.currentSetNumber == 3 after deleting one set", sm.currentSetNumber == 3,
              "value=\(sm.currentSetNumber)")

        WorkoutPersistence.deleteSet(sets[1], in: ctx)
        check("2.currentSetNumber == 2 after deleting two sets", sm.currentSetNumber == 2,
              "value=\(sm.currentSetNumber)")
        // No stored counter -> derived value tracks deletions, no off-by-one desync.
    }

    // MARK: - Final target set button priority

    private static func testFinalTargetSetPromotesFinishExercise(_ context: ModelContext) {
        let exercise = Exercise(name: "Button Priority", targetWeight: 20, targetSets: 2, minReps: 8, maxReps: 12)
        let split = Split(name: "Button Priority")
        split.setExercises([exercise])
        context.insert(exercise); context.insert(split)

        let session = WorkoutSession(startTime: Date(), split: split)
        context.insert(session)

        let manager = SessionManager()
        manager.configureForTesting(split: split, session: session, context: context)

        check("2b.Log Set remains primary before the final target set",
              !manager.hasReachedCurrentExerciseTarget,
              "set=\(manager.currentSetNumber), target=\(exercise.targetSets ?? 0)")

        let firstSet = WorkoutSet(startTime: Date(), weight: 20, reps: 10,
                                  exercise: exercise, session: session)
        context.insert(firstSet)
        session.sets = [firstSet]

        check("2b.Finish Exercise is primary on the final target set",
              manager.currentSetNumber == exercise.targetSets && manager.hasReachedCurrentExerciseTarget,
              "set=\(manager.currentSetNumber), target=\(exercise.targetSets ?? 0)")
    }

    // MARK: - Suspicion 3: WeightRatioEngine called with allSessions: []

    private static func testWeightRatioEmptySessions_Suspicion3(_ context: ModelContext) {
        let ctx = context
        let source = GymLocation(name: "Home", sortOrder: 0)
        let target = GymLocation(name: "Studio", sortOrder: 1)
        let exercise = Exercise(name: "Bench", targetWeight: 50, targetSets: 3, minReps: 6, maxReps: 10)
        ctx.insert(source); ctx.insert(target); ctx.insert(exercise)

        // Characterizes the degenerate empty-input path. This is the behaviour
        // increaseReminderBanner USED to hit when it passed `allSessions: []`
        // (now fixed — see Fix 1 / testIncreaseReminderUsesRealSessions_Fix1):
        // with no history the engine can only return the 1:1 "No data" fallback.
        let empty = WeightRatioEngine.suggestWeight(for: exercise, from: source, to: target,
                                                    newSourceWeight: 32, allSessions: [])
        checkKnownIssue("3.empty allSessions -> confidence .none (degenerate call, fixed in view)",
                        empty.confidence == .none,
                        "confidence=\(empty.confidence.label), dataPoints=\(empty.dataPoints)")
        checkKnownIssue("3.empty allSessions -> 1:1 fallback (ratio nil)", empty.ratio == nil,
                        "suggested=\(empty.suggestedWeight)")

        // Prove the engine COULD compute a real ratio if it were given the sessions.
        let sSess = WorkoutSession(startTime: day(-2), gymLocation: source)
        sSess.gymLocationId = source.id
        let sSet = WorkoutSet(startTime: day(-2), weight: 40, reps: 8, exercise: exercise, session: sSess)
        let tSess = WorkoutSession(startTime: day(-1), gymLocation: target)
        tSess.gymLocationId = target.id
        let tSet = WorkoutSet(startTime: day(-1), weight: 30, reps: 8, exercise: exercise, session: tSess)
        ctx.insert(sSess); ctx.insert(tSess); ctx.insert(sSet); ctx.insert(tSet)
        sSess.sets = [sSet]; tSess.sets = [tSet]

        let real = WeightRatioEngine.suggestWeight(for: exercise, from: source, to: target,
                                                   newSourceWeight: 40, allSessions: [sSess, tSess])
        check("3.with sessions -> ratio computed (~0.75)", real.ratio != nil && abs((real.ratio ?? 0) - 0.75) < 0.05,
              "ratio=\(String(describing: real.ratio)), suggested=\(real.suggestedWeight), conf=\(real.confidence.label)")
        // Conclusion: passing real sessions yields a location ratio; the old
        // `allSessions: []` call site was the bug, now fixed in ActiveSessionView.
    }

    // MARK: - Fix 1: increaseReminderBanner now feeds real sessions to the engine

    /// Verifies the wiring behind Fix 1: given the same source/target history,
    /// the engine returns a location-ratio suggestion when handed the real
    /// session list (as the banner now does) but degrades to the 1:1 "No data"
    /// fallback when handed `[]` (the old call site). This is the assertion that
    /// the banner's suggestion is genuinely ratio-based, not a passthrough.
    private static func testIncreaseReminderUsesRealSessions_Fix1(_ context: ModelContext) {
        let ctx = context
        let source = GymLocation(name: "Fix1 Home", sortOrder: 0)
        let target = GymLocation(name: "Fix1 Studio", sortOrder: 1)
        let exercise = Exercise(name: "Fix1 Bench", targetWeight: 50, targetSets: 3, minReps: 6, maxReps: 10)
        ctx.insert(source); ctx.insert(target); ctx.insert(exercise)

        // Time-close pair at the two locations: source 40kg, target 30kg -> 0.75.
        let sSess = WorkoutSession(startTime: day(-2), gymLocation: source)
        sSess.gymLocationId = source.id
        let sSet = WorkoutSet(startTime: day(-2), weight: 40, reps: 8, exercise: exercise, session: sSess)
        let tSess = WorkoutSession(startTime: day(-1), gymLocation: target)
        tSess.gymLocationId = target.id
        let tSet = WorkoutSet(startTime: day(-1), weight: 30, reps: 8, exercise: exercise, session: tSess)
        ctx.insert(sSess); ctx.insert(tSess); ctx.insert(sSet); ctx.insert(tSet)
        sSess.sets = [sSet]; tSess.sets = [tSet]

        // The @Query in ActiveSessionView returns all sessions; simulate that.
        let allSessions = (try? ctx.fetch(FetchDescriptor<WorkoutSession>())) ?? [sSess, tSess]

        let wired = WeightRatioEngine.suggestWeight(for: exercise, from: source, to: target,
                                                    newSourceWeight: 40, allSessions: allSessions)
        check("Fix1.banner suggestion is ratio-based (not nil)", wired.ratio != nil,
              "ratio=\(String(describing: wired.ratio)), conf=\(wired.confidence.label)")
        check("Fix1.banner ratio ~0.75 from cross-gym history",
              abs((wired.ratio ?? 0) - 0.75) < 0.05,
              "ratio=\(String(describing: wired.ratio))")
        check("Fix1.banner suggestion != source weight (adjusted down)",
              wired.suggestedWeight < 40,
              "suggested=\(wired.suggestedWeight)")
        check("Fix1.banner confidence not .none with real sessions",
              wired.confidence != .none, "conf=\(wired.confidence.label)")

        // Contrast: the pre-fix `[]` call site could only ever return the fallback.
        let fallback = WeightRatioEngine.suggestWeight(for: exercise, from: source, to: target,
                                                       newSourceWeight: 40, allSessions: [])
        check("Fix1.empty call site degrades to fallback (proves the fix matters)",
              fallback.ratio == nil && fallback.suggestedWeight == 40,
              "suggested=\(fallback.suggestedWeight)")
    }

    // MARK: - Suspicion 4: editing a set's time must not wrongly mark exercise skipped

    private static func testSetTimeReorderNoWrongSkip_Suspicion4(_ context: ModelContext) {
        let ctx = context
        let a = Exercise(name: "A-lift", targetWeight: 20, targetSets: 2, minReps: 8, maxReps: 12)
        let b = Exercise(name: "B-lift", targetWeight: 20, targetSets: 2, minReps: 8, maxReps: 12)
        let split = Split(name: "Full")
        split.setExercises([a, b])
        ctx.insert(a); ctx.insert(b); ctx.insert(split)

        let base = Date()
        let session = WorkoutSession(startTime: base, endTime: base.addingTimeInterval(3600), split: split)
        ctx.insert(session)
        // A performed first, then B.
        let a1 = WorkoutSet(startTime: base.addingTimeInterval(0), weight: 20, reps: 10, exercise: a, session: session)
        let a2 = WorkoutSet(startTime: base.addingTimeInterval(60), weight: 20, reps: 10, exercise: a, session: session)
        let b1 = WorkoutSet(startTime: base.addingTimeInterval(600), weight: 20, reps: 10, exercise: b, session: session)
        let b2 = WorkoutSet(startTime: base.addingTimeInterval(660), weight: 20, reps: 10, exercise: b, session: session)
        [a1, a2, b1, b2].forEach { ctx.insert($0) }
        session.sets = [a1, a2, b1, b2]
        WorkoutPersistence.recomputeDerivedState(for: session, split: split, in: ctx)

        check("4.initial order = [A,B]", session.actualExerciseOrder == [a.id, b.id],
              "order=\(session.actualExerciseOrder ?? [])")
        check("4.initial skipped nil", session.skippedExerciseIds == nil,
              "skipped=\(session.skippedExerciseIds ?? [])")

        // Move A's sets to AFTER B (out-of-order edit through production API).
        WorkoutPersistence.updateSet(a1, weight: 20, reps: 10, duration: nil,
                                     startTime: base.addingTimeInterval(1200), in: ctx)
        WorkoutPersistence.updateSet(a2, weight: 20, reps: 10, duration: nil,
                                     startTime: base.addingTimeInterval(1260), in: ctx)

        check("4.order becomes [B,A] after retiming", session.actualExerciseOrder == [b.id, a.id],
              "order=\(session.actualExerciseOrder ?? [])")
        check("4.neither exercise wrongly skipped", session.skippedExerciseIds == nil,
              "skipped=\(session.skippedExerciseIds ?? [])")
    }

    // MARK: - Suspicion 5: out-of-range set time saved anyway

    private static func testOutOfRangeSetTime_Suspicion5(_ context: ModelContext) {
        let ctx = context
        let ex = Exercise(name: "OOR", targetWeight: 20, targetSets: 3, minReps: 8, maxReps: 12)
        let split = Split(name: "S"); split.setExercises([ex])
        ctx.insert(ex); ctx.insert(split)

        let base = Date()
        let session = WorkoutSession(startTime: base, endTime: base.addingTimeInterval(3600), split: split)
        ctx.insert(session)
        let s1 = WorkoutSet(startTime: base.addingTimeInterval(60), weight: 20, reps: 10, exercise: ex, session: session)
        ctx.insert(s1); session.sets = [s1]
        WorkoutPersistence.recomputeDerivedState(for: session, split: split, in: ctx)

        let endBefore = session.endTime

        // Add a set with a time BEFORE the session start (out of range, only a warning in UI).
        let added = WorkoutPersistence.addSet(exercise: ex, session: session, weight: 25, reps: 9, duration: nil,
                                              startTime: base.addingTimeInterval(-1800), in: ctx)
        // KNOWN ISSUE: an out-of-range set time (before session start) is only
        // soft-warned in the UI and still persists here. Pinned, not endorsed.
        checkKnownIssue("5.out-of-range set is persisted (only a UI warning, not blocked)",
                        session.sets?.contains(where: { $0 === added }) ?? false)
        check("5.session.endTime unchanged by set edit", session.endTime == endBefore)
        check("5.exercise still performed (not skipped)", session.skippedExerciseIds == nil,
              "skipped=\(session.skippedExerciseIds ?? [])")
        // Ordering: earliest startTime should come first via getOrdered-style sort.
        let ordered = (session.sets ?? []).sorted { $0.startTime < $1.startTime }
        check("5.out-of-range set sorts first (cosmetic ordering only)", ordered.first?.id == added.id)
    }

    // MARK: - Suspicion 6: PR recompute after add/edit (no false positive)

    private static func testPersonalRecordRecompute_Suspicion6(_ context: ModelContext) {
        let ctx = context
        let ex = Exercise(name: "PR-lift", targetWeight: 50, targetSets: 3, minReps: 6, maxReps: 10)
        ctx.insert(ex)

        // Historical session with volume 500 (50 x 10).
        let hist = WorkoutSession(startTime: day(-7))
        ctx.insert(hist)
        let hSet = WorkoutSet(startTime: day(-7), weight: 50, reps: 10, exercise: ex, session: hist)
        ctx.insert(hSet); hist.sets = [hSet]

        // Current session with volume 400 (40 x 10) -> NOT a PR.
        let cur = WorkoutSession(startTime: day(0))
        ctx.insert(cur)
        let cSet = WorkoutSet(startTime: day(0), weight: 40, reps: 10, exercise: ex, session: cur)
        ctx.insert(cSet); cur.sets = [cSet]

        func isPR(session: WorkoutSession, allSessions: [WorkoutSession]) -> Bool {
            // Mirrors WorkoutHistoryDetailView.personalRecords algorithm.
            let sessionMax = (session.sets ?? []).compactMap { s -> Double? in
                guard let w = s.weight, let r = s.reps else { return nil }
                return w * Double(r)
            }.max() ?? 0
            let hMax = allSessions.filter { $0.id != session.id }
                .flatMap { $0.sets ?? [] }
                .filter { $0.exercise?.id == ex.id }
                .compactMap { s -> Double? in
                    guard let w = s.weight, let r = s.reps else { return nil }
                    return w * Double(r)
                }.max() ?? 0
            return sessionMax > hMax
        }

        let all = [hist, cur]
        check("6.no false-positive PR before edit (400 < 500)", isPR(session: cur, allSessions: all) == false)

        // Edit current set up to 60 x 10 (volume 600) -> should become a PR after recompute.
        WorkoutPersistence.updateSet(cSet, weight: 60, reps: 10, duration: nil, startTime: day(0), in: ctx)
        check("6.PR recomputed true after edit (600 > 500)", isPR(session: cur, allSessions: all) == true)
    }

    // MARK: - Flow A: add / edit / delete / removeExercise round trip

    private static func testAddEditDeleteRoundTrip_FlowA(_ context: ModelContext) {
        let ctx = context
        let ex = Exercise(name: "Flow", targetWeight: 20, targetSets: 3, minReps: 8, maxReps: 12)
        let split = Split(name: "S"); split.setExercises([ex])
        ctx.insert(ex); ctx.insert(split)
        let base = Date()
        let session = WorkoutSession(startTime: base, endTime: base.addingTimeInterval(3600), split: split)
        ctx.insert(session)

        let added = WorkoutPersistence.addSet(exercise: ex, session: session, weight: 20, reps: 10, duration: nil,
                                              startTime: base.addingTimeInterval(60), in: ctx)
        check("A.addSet -> 1 set, exercise performed", (session.sets?.count == 1) && session.skippedExerciseIds == nil)
        check("A.addSet -> appended to exercise.history", ex.history?.contains(where: { $0.id == added.id }) ?? false)

        WorkoutPersistence.updateSet(added, weight: 22.5, reps: 11, duration: nil,
                                     startTime: base.addingTimeInterval(120), in: ctx)
        check("A.updateSet -> values persisted", added.weight == 22.5 && added.reps == 11)

        // Deleting the only set of the exercise -> exercise becomes skipped
        // AND is dropped from actualExerciseOrder (regression: stale session.sets).
        WorkoutPersistence.deleteSet(added, in: ctx)
        check("A.deleteSet last set -> exercise counted as skipped",
              session.skippedExerciseIds == [ex.id],
              "skipped=\(session.skippedExerciseIds ?? [])")
        check("A.deleteSet last set -> exercise dropped from order",
              (session.actualExerciseOrder ?? []).isEmpty,
              "order=\(session.actualExerciseOrder ?? [])")

        // Re-add then removeExercise.
        let s2 = WorkoutPersistence.addSet(exercise: ex, session: session, weight: 20, reps: 10, duration: nil,
                                           startTime: base.addingTimeInterval(60), in: ctx)
        _ = s2
        WorkoutPersistence.removeExercise(ex, from: session, in: ctx)
        check("A.removeExercise -> all sets gone & skipped",
              (session.sets?.isEmpty ?? true) && session.skippedExerciseIds == [ex.id],
              "sets=\(session.sets?.count ?? 0), skipped=\(session.skippedExerciseIds ?? [])")
    }

    // MARK: - Replacement fixture

    /// Split [A, C] (same category), category additionally contains B.
    private struct ReplacementFixture {
        let a: Exercise
        let b: Exercise
        let c: Exercise
        let split: Split
        let session: WorkoutSession
        let manager: SessionManager
    }

    private static func makeReplacementFixture(_ ctx: ModelContext, tag: String) -> ReplacementFixture {
        let category = ExerciseCategory(name: "\(tag)-Chest")
        let a = Exercise(name: "\(tag)-A", targetWeight: 20, targetSets: 3, minReps: 8, maxReps: 12)
        let b = Exercise(name: "\(tag)-B", targetWeight: 25, targetSets: 3, minReps: 8, maxReps: 12)
        let c = Exercise(name: "\(tag)-C", targetWeight: 30, targetSets: 3, minReps: 8, maxReps: 12)
        [a, b, c].forEach { $0.category = category }
        category.exercises = [a, b, c]

        let split = Split(name: "\(tag)-Split")
        split.setExercises([a, c])

        ctx.insert(category); ctx.insert(a); ctx.insert(b); ctx.insert(c); ctx.insert(split)

        let session = WorkoutSession(startTime: Date(), split: split)
        ctx.insert(session)
        try? ctx.save()

        let manager = SessionManager()
        // Start on A. Resolved by identity: `split.exercises` has no stable order,
        // so A is not guaranteed to sit at index 0 after the save above.
        manager.configureForTesting(split: split, session: session, context: ctx, startingAt: a)

        return ReplacementFixture(a: a, b: b, c: c, split: split, session: session, manager: manager)
    }

    // MARK: - R1: replacing is session-scoped and survives the save triggered by logging

    private static func testReplaceExerciseIsSessionScoped_R1(_ context: ModelContext) {
        let f = makeReplacementFixture(context, tag: "R1")
        let m = f.manager

        check("R1.starts on A", m.currentExercise?.id == f.a.id,
              "current=\(m.currentExercise?.name ?? "nil")")
        check("R1.B is offered as an alternative",
              m.categoryAlternatives.contains { $0.id == f.b.id },
              "alternatives=\(m.categoryAlternatives.map { $0.name })")

        m.replaceCurrentExercise(with: f.b)
        check("R1.currentExercise is B right after replacing", m.currentExercise?.id == f.b.id,
              "current=\(m.currentExercise?.name ?? "nil")")

        // Logging a set triggers context.save() — the point where the old
        // index-into-split-relationship implementation jumped to another exercise.
        m.logSet(weight: 25, reps: 10)

        check("R1.currentExercise is still B after logging a set", m.currentExercise?.id == f.b.id,
              "current=\(m.currentExercise?.name ?? "nil")")
        check("R1.currentSetNumber == 2 after logging one set", m.currentSetNumber == 2,
              "value=\(m.currentSetNumber)")

        let loggedSets = f.session.sets ?? []
        check("R1.exactly one set logged", loggedSets.count == 1, "count=\(loggedSets.count)")
        check("R1.logged set references B", loggedSets.first?.exercise?.id == f.b.id,
              "exercise=\(loggedSets.first?.exercise?.name ?? "nil")")
        check("R1.B's history contains the set",
              f.b.history?.contains(where: { $0.id == loggedSets.first?.id }) ?? false)
        check("R1.A's history untouched", (f.a.history ?? []).isEmpty,
              "count=\(f.a.history?.count ?? 0)")

        // The persisted split must be completely untouched.
        let splitExercises = f.split.exercises ?? []
        check("R1.split still has 2 exercises", splitExercises.count == 2,
              "count=\(splitExercises.count)")
        check("R1.split still contains exactly A and C",
              Set(splitExercises.map { $0.id }) == Set([f.a.id, f.c.id]),
              "split=\(splitExercises.map { $0.name })")
        check("R1.split does NOT contain B",
              !splitExercises.contains { $0.id == f.b.id },
              "split=\(splitExercises.map { $0.name })")
        check("R1.B is not linked to the split", !(f.b.splits ?? []).contains { $0.id == f.split.id },
              "splits=\(f.b.splits?.map { $0.name } ?? [])")
    }

    // MARK: - R2: replacing with an exercise that is already in the split

    private static func testReplaceWithExerciseAlreadyInSplit_R2(_ context: ModelContext) {
        let f = makeReplacementFixture(context, tag: "R2")
        let m = f.manager

        check("R2.C is NOT offered as an alternative (already in the session)",
              !m.categoryAlternatives.contains { $0.id == f.c.id },
              "alternatives=\(m.categoryAlternatives.map { $0.name })")
        check("R2.A (current) is not offered either",
              !m.categoryAlternatives.contains { $0.id == f.a.id },
              "alternatives=\(m.categoryAlternatives.map { $0.name })")
        check("R2.only B is offered",
              m.categoryAlternatives.map { $0.id } == [f.b.id],
              "alternatives=\(m.categoryAlternatives.map { $0.name })")

        // Defense in depth: even if a stale picker asked for C, nothing may break.
        m.replaceCurrentExercise(with: f.c)
        check("R2.replacing with an already-planned exercise is a no-op",
              m.currentExercise?.id == f.a.id,
              "current=\(m.currentExercise?.name ?? "nil")")
        check("R2.session list has no duplicates",
              Set(m.sessionExercises.map { $0.id }).count == m.sessionExercises.count,
              "session=\(m.sessionExercises.map { $0.name })")

        m.logSet(weight: 20, reps: 10)
        check("R2.currentExercise stable after logging", m.currentExercise?.id == f.a.id,
              "current=\(m.currentExercise?.name ?? "nil")")
        check("R2.currentSetNumber == 2", m.currentSetNumber == 2, "value=\(m.currentSetNumber)")

        let splitExercises = f.split.exercises ?? []
        check("R2.split unchanged ([A, C], count 2)",
              splitExercises.count == 2 && Set(splitExercises.map { $0.id }) == Set([f.a.id, f.c.id]),
              "split=\(splitExercises.map { $0.name })")
    }

    // MARK: - R3: advancing after a replacement goes to C, not A and not B again

    private static func testNextExerciseAfterReplacement_R3(_ context: ModelContext) {
        let f = makeReplacementFixture(context, tag: "R3")
        let m = f.manager

        m.replaceCurrentExercise(with: f.b)
        m.logSet(weight: 25, reps: 10)

        check("R3.remaining is exactly [C]",
              m.remainingExercisesInSplit.map { $0.id } == [f.c.id],
              "remaining=\(m.remainingExercisesInSplit.map { $0.name })")

        let advanced = m.nextExercise()
        check("R3.nextExercise() succeeded", advanced)
        check("R3.no picker needed (only one candidate)", !m.isChoosingNextExercise)
        check("R3.currentExercise is C", m.currentExercise?.id == f.c.id,
              "current=\(m.currentExercise?.name ?? "nil")")
        check("R3.currentExercise is not A", m.currentExercise?.id != f.a.id)
        check("R3.currentExercise is not B again", m.currentExercise?.id != f.b.id)
        check("R3.transition (exercise change), not a rest timer",
              m.transitionToExercise?.id == f.c.id,
              "transition=\(m.transitionToExercise?.name ?? "nil")")
        check("R3.currentSetNumber resets to 1 on C", m.currentSetNumber == 1,
              "value=\(m.currentSetNumber)")

        let splitExercises = f.split.exercises ?? []
        check("R3.split unchanged ([A, C], count 2)",
              splitExercises.count == 2 && Set(splitExercises.map { $0.id }) == Set([f.a.id, f.c.id]),
              "split=\(splitExercises.map { $0.name })")
    }

    // MARK: - O1-O4: explicit split ordering (Split.exerciseOrder / orderedExercises)

    private struct OrderFixture {
        let exercises: [Exercise]
        let split: Split
    }

    /// Builds `count` exercises named "<tag>-1" ... and a split containing them in
    /// exactly that order, then saves.
    private static func makeOrderFixture(_ ctx: ModelContext, tag: String, count: Int) -> OrderFixture {
        let exercises = (1...count).map { Exercise(name: "\(tag)-\($0)", targetWeight: 20, targetSets: 3, minReps: 8, maxReps: 12) }
        exercises.forEach { ctx.insert($0) }

        let split = Split(name: "\(tag)-Split")
        split.setExercises(exercises)
        ctx.insert(split)
        try? ctx.save()

        return OrderFixture(exercises: exercises, split: split)
    }

    /// Mirrors SwiftUI's `move(fromOffsets:toOffset:)` for a single source index —
    /// the operation `SplitDetailView.moveExercise` performs. SwiftUI is deliberately
    /// not imported into this file: the extra overloads push one of the older test
    /// expressions past the type-checker's time limit.
    private static func moved<T>(_ items: [T], from source: Int, to destination: Int) -> [T] {
        var result = items
        let item = result.remove(at: source)
        result.insert(item, at: destination > source ? destination - 1 : destination)
        return result
    }

    private static func refetchSplit(_ ctx: ModelContext, id: UUID) -> Split? {
        let all = (try? ctx.fetch(FetchDescriptor<Split>())) ?? []
        return all.first { $0.id == id }
    }

    /// O1: a user reorder survives `context.save()` and a refetch.
    private static func testSplitOrderPersistsAcrossSave_O1(_ ctx: ModelContext) {
        let f = makeOrderFixture(ctx, tag: "O1", count: 3)
        let (a, b, c) = (f.exercises[0], f.exercises[1], f.exercises[2])

        check("O1.initial order is A, B, C",
              f.split.orderedExercises.map { $0.id } == [a.id, b.id, c.id],
              "order=\(f.split.orderedExercises.map { $0.name })")

        // Same move SplitDetailView performs: drag C to the front -> C, A, B.
        f.split.reorderExercises(moved(f.split.orderedExercises, from: 2, to: 0))
        try? ctx.save()

        guard let fetched = refetchSplit(ctx, id: f.split.id) else {
            check("O1.split refetched after save", false); return
        }
        check("O1.split refetched after save", true)

        check("O1.order after save+refetch is C, A, B",
              fetched.orderedExercises.map { $0.id } == [c.id, a.id, b.id],
              "order=\(fetched.orderedExercises.map { $0.name })")
        check("O1.stored exerciseOrder is C, A, B",
              fetched.exerciseOrder == [c.id, a.id, b.id],
              "stored=\(fetched.exerciseOrder?.count ?? -1) ids")
        check("O1.no exercise lost by reordering",
              Set(fetched.orderedExercises.map { $0.id }) == Set([a.id, b.id, c.id]),
              "count=\(fetched.orderedExercises.count)")

        // A second save must not shuffle anything back.
        try? ctx.save()
        check("O1.order stable across a second save",
              fetched.orderedExercises.map { $0.id } == [c.id, a.id, b.id],
              "order=\(fetched.orderedExercises.map { $0.name })")
    }

    /// O2: legacy splits (stored before `exerciseOrder` existed) still list every
    /// exercise, in a deterministic fallback order.
    private static func testLegacySplitWithoutStoredOrder_O2(_ ctx: ModelContext) {
        let f = makeOrderFixture(ctx, tag: "O2", count: 3)

        // Simulate pre-migration data: relationship populated, no stored order.
        f.split.exerciseOrder = nil
        try? ctx.save()

        guard let fetched = refetchSplit(ctx, id: f.split.id) else {
            check("O2.split refetched", false); return
        }

        let ordered = fetched.orderedExercises
        check("O2.legacy split still lists all 3 exercises", ordered.count == 3,
              "count=\(ordered.count)")
        check("O2.legacy split contains exactly the right exercises",
              Set(ordered.map { $0.id }) == Set(f.exercises.map { $0.id }))
        check("O2.fallback order is by name",
              ordered.map { $0.name } == f.exercises.map { $0.name }.sorted(),
              "order=\(ordered.map { $0.name })")
        check("O2.fallback order is deterministic across reads",
              fetched.orderedExercises.map { $0.id } == ordered.map { $0.id })

        // Adding an exercise to a legacy split pins the implicit order down first,
        // so the existing entries keep their positions.
        let extra = Exercise(name: "O2-0-added-later")
        ctx.insert(extra)
        fetched.addExercise(extra)
        try? ctx.save()
        check("O2.newly added exercise goes last despite sorting first by name",
              fetched.orderedExercises.map { $0.id } == ordered.map { $0.id } + [extra.id],
              "order=\(fetched.orderedExercises.map { $0.name })")
    }

    /// O3: exercises that reached the relationship without an entry in
    /// `exerciseOrder` (e.g. a CloudKit merge from an older build) go last, and
    /// stale IDs in `exerciseOrder` are ignored.
    private static func testExercisesMissingFromOrderGoLast_O3(_ ctx: ModelContext) {
        let f = makeOrderFixture(ctx, tag: "O3", count: 2)
        let (a, b) = (f.exercises[0], f.exercises[1])

        // Bypass addExercise on purpose: this is what a sync merge looks like.
        let zeta = Exercise(name: "O3-zeta")
        let alpha = Exercise(name: "O3-alpha")
        ctx.insert(zeta); ctx.insert(alpha)
        f.split.exercises?.append(zeta)
        f.split.exercises?.append(alpha)
        try? ctx.save()

        guard let fetched = refetchSplit(ctx, id: f.split.id) else {
            check("O3.split refetched", false); return
        }

        check("O3.ordered exercises come first, unordered ones last (by name)",
              fetched.orderedExercises.map { $0.id } == [a.id, b.id, alpha.id, zeta.id],
              "order=\(fetched.orderedExercises.map { $0.name })")
        check("O3.nothing dropped", fetched.orderedExercises.count == 4,
              "count=\(fetched.orderedExercises.count)")

        // A stale ID (exercise removed elsewhere) must be skipped, not crash.
        fetched.exerciseOrder = [a.id, UUID(), b.id]
        try? ctx.save()
        check("O3.stale IDs in exerciseOrder are ignored",
              fetched.orderedExercises.map { $0.id } == [a.id, b.id, alpha.id, zeta.id],
              "order=\(fetched.orderedExercises.map { $0.name })")

        // Removing keeps both sides in sync.
        fetched.removeExercise(b)
        try? ctx.save()
        check("O3.removed exercise is gone from the order",
              fetched.orderedExercises.map { $0.id } == [a.id, alpha.id, zeta.id],
              "order=\(fetched.orderedExercises.map { $0.name })")
        check("O3.removed exercise is gone from exerciseOrder",
              !(fetched.exerciseOrder ?? []).contains(b.id))
        check("O3.removed exercise is gone from the relationship",
              !fetched.containsExercise(b))
    }

    /// O4: the running session inherits the planned order, and the skipped-exercise
    /// list derived at the end of a session uses it too.
    private static func testStartSessionUsesSplitOrder_O4(_ ctx: ModelContext) {
        let f = makeOrderFixture(ctx, tag: "O4", count: 3)
        let (a, b, c) = (f.exercises[0], f.exercises[1], f.exercises[2])

        // C, A, B
        f.split.reorderExercises(moved(f.split.orderedExercises, from: 2, to: 0))
        try? ctx.save()

        let starting = SessionManager()
        starting.startSession(for: f.split, context: ctx)
        check("O4.startSession snapshots the planned order",
              starting.sessionExercises.map { $0.id } == [c.id, a.id, b.id],
              "session=\(starting.sessionExercises.map { $0.name })")
        check("O4.starting-exercise picker is offered for a 3-exercise split",
              starting.isChoosingStartingExercise)

        // Same order via the harness entry point, plus the derived skipped list.
        let session = WorkoutSession(startTime: Date(), split: f.split)
        ctx.insert(session)
        try? ctx.save()

        let m = SessionManager()
        m.configureForTesting(split: f.split, session: session, context: ctx)
        check("O4.session list is C, A, B",
              m.sessionExercises.map { $0.id } == [c.id, a.id, b.id],
              "session=\(m.sessionExercises.map { $0.name })")
        check("O4.first exercise is C", m.currentExercise?.id == c.id,
              "current=\(m.currentExercise?.name ?? "nil")")
        check("O4.remaining is A, then B",
              m.remainingExercisesInSplit.map { $0.id } == [a.id, b.id],
              "remaining=\(m.remainingExercisesInSplit.map { $0.name })")

        m.logSet(weight: 20, reps: 10)
        WorkoutPersistence.recomputeDerivedState(for: session, split: f.split, in: ctx)
        check("O4.skipped IDs follow the planned order (A before B)",
              session.skippedExerciseIds == [a.id, b.id],
              "skipped=\(session.skippedExerciseIds?.count ?? -1) ids")
    }

    private static func testAssistanceMigration(_ context: ModelContext) {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let migration = AssistanceMigration(directory: directory)
        let dips = Exercise(name: "Assisted Dips", targetWeight: 36)
        let pulls = Exercise(name: " ASSISTED Pull‑Ups ", targetWeight: 38.5)
        let manual = Exercise(name: "Assisted Pull Ups", targetWeight: 25)
        manual.isAssisted = true
        let unrelated = Exercise(name: "Unassisted Dips", targetWeight: 30)
        let exercises = [dips, pulls, manual, unrelated]
        for exercise in exercises { context.insert(exercise) }
        let gym = GymLocation(name: "Migration Gym")
        context.insert(gym)
        let profile = ExerciseLocationProfile(targetWeight: 31.5, previousWeight: 27, exercise: dips, location: gym)
        profile.weightIncrement = 4.5
        context.insert(profile)
        let session = WorkoutSession(startTime: day(-1), endTime: day(0))
        context.insert(session)
        let set = WorkoutSet(weight: 27, reps: 8, exercise: dips, session: session)
        let empty = WorkoutSet(exercise: dips, session: session)
        let pullSet = WorkoutSet(weight: 31.5, reps: 10, exercise: pulls, session: session)
        for item in [set, empty, pullSet] { context.insert(item) }

        do {
            try context.save()
            let preview = try AssistanceMigration.preview(exercises)
            check("Migration previews only legacy exercises", preview.count == 2 && !dips.isAssisted && set.weight == 27)
            dips.targetWeight = 61
            let stale = try? migration.convert(preview, in: context)
            check("Migration rejects stale preview", stale == nil && !dips.isAssisted)
            let invalid = try AssistanceMigration.preview(exercises)
            check("Migration rejects invalid target", (try? migration.convert(invalid, in: context)) == nil && set.weight == 27)
            dips.targetWeight = 36
            try Data().write(to: directory)
            check("Migration requires writable backup", (try? migration.convert(preview, in: context)) == nil && !dips.isAssisted && set.weight == 27)
            try FileManager.default.removeItem(at: directory)

            let id = try migration.convert(preview, in: context)
            let data = try Data(contentsOf: migration.file(for: id))
            let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            let workouts = json?["workouts"] as? [[String: Any]]
            check("Migration backs up history and targets", workouts?.contains { $0["id"] as? String == session.id.uuidString } == true && json?["assistanceBackup"] != nil)
            check("Migration converts weighted sets only", set.weight == 33 && set.reps == 8 && pullSet.weight == 28.5 && empty.weight == nil)
            check("Migration converts targets and enables assistance", dips.targetWeight == 24 && pulls.targetWeight == 21.5 && dips.isAssisted && pulls.isAssisted)
            check("Migration preserves increments", profile.targetWeight == 28.5 && profile.previousWeight == 33 && profile.weightIncrement == 4.5)
            check("Migration skips other exercises", manual.targetWeight == 25 && manual.assistanceMigrationID == nil && unrelated.targetWeight == 30 && !unrelated.isAssisted)
            dips.isAssisted = false
            check("Migration receipt prevents double conversion", AssistanceMigration.candidates(exercises).isEmpty && (try? migration.convert(preview, in: context)) == nil)
            dips.isAssisted = true
            let newer = WorkoutSet(weight: 20, exercise: pulls, session: session)
            context.insert(newer)
            check("Undo protects new sets across the batch", (try? migration.undo(id, in: context)) == nil && set.weight == 33 && newer.weight == 20)
            context.delete(newer)
            try context.save()
            try AssistanceMigration(directory: directory).undo(id, in: context)
            let restored = try AssistanceMigration.preview(exercises)
            check("Undo restores all originals from disk", restored == preview && !pulls.isAssisted && !dips.isAssisted && profile.previousWeight == 27)
        } catch {
            check("Migration round trip", false, error.localizedDescription)
        }
    }

    private static func testTrainingFeatures(_ ctx: ModelContext) {
        check("T1.quick options", QuickReps.options(after: 10) == [8, 9, 10, 11])
        check("T1.no zero reps", QuickReps.options(after: 1) == [1, 2, 3, 4])
        let f = makeReplacementFixture(ctx, tag: "T2")
        f.split.setPriority(.key, for: f.a)
        f.split.setPriority(.optional, for: f.c)
        let plan = TrainingPlan(split: f.split, history: [], finishBy: Date.now.addingTimeInterval(520))
        check("T2.deadline protects key sets and drops optional", plan.counts == [3, 0] && !plan.overBudget)
        let short = TrainingPlan(split: f.split, history: [], finishBy: Date.now.addingTimeInterval(30))
        check("T2.impossible deadline flagged", short.overBudget)
        let comeback = TrainingPlan(split: f.split, history: [], isReturn: true, fewerSets: true)
        check("T2.return keeps permanent targets", comeback.counts == [2, 2] && f.a.targetSets == 3)
        f.manager.replaceCurrentExercise(with: f.b)
        f.manager.logSet(weight: 25, reps: 10)
        WorkoutPersistence.recomputeDerivedState(for: f.session, in: ctx)
        check("T3.swap fulfills original slot", f.session.skippedExerciseIds == [f.c.id])
        let second = SessionManager()
        check("T3.resume same session", second.resume(f.session, context: ctx) &&
              second.currentExercise?.id == f.b.id && second.currentSetNumber == 2)
        second.startTimer()
        let previous = second.lastSet
        f.session.pauseBegan = .now.addingTimeInterval(-30)
        second.stopTimerFromCompanion()
        second.logSet(weight: 25, reps: 8)
        check("T4.measured rest survives next log", previous?.restTimerUsed == true &&
              abs((previous?.restDuration ?? 0) - 30) < 2)
        let token = UUID()
        f.session.studyToken = token
        let result = URL(string: "gymbro://study?token=\(token)&count=7")!
        second.receiveStudyResult(result, context: ctx)
        second.receiveStudyResult(result, context: ctx)
        check("T4.count once per break", f.session.cardsReviewed == 7)
        check("T4.reject unknown callback", StudyBreak.result(URL(string: "gymbro://other?token=\(token)&count=7")!) == nil)
        let latest = second.lastSet!.startTime
        f.session.startTime = latest.addingTimeInterval(-0.5)
        SessionManager().closeInterrupted(f.session, context: ctx)
        check("T5.close interrupted at last set", f.session.endTime == latest)
        f.b.archivedAt = .now
        check("T5.archive keeps history", f.b.history?.count == 2 && !f.manager.categoryAlternatives.contains(where: { $0.id == f.b.id }))
        f.c.archivedAt = .now
        check("T5.archive hides exercise from plans", f.split.orderedExercises.map(\.id) == [f.a.id])
        f.c.archivedAt = nil
        check("T5.restore recovers position", f.split.orderedExercises.map(\.id) == [f.a.id, f.c.id])

        let exercise = Exercise(name: "T6", targetWeight: 30, targetSets: 3, minReps: 8, maxReps: 10)
        let split = Split(name: "T6", exercises: [exercise])
        ctx.insert(exercise)
        ctx.insert(split)
        var history: [WorkoutSession] = []
        for (i, weight) in [25.0, 27.5, 30].enumerated() {
            let start = day(i - 4)
            let workout = WorkoutSession(startTime: start, endTime: start.addingTimeInterval(600), split: split)
            ctx.insert(workout)
            for n in 0..<3 {
                ctx.insert(WorkoutSet(startTime: start.addingTimeInterval(Double(n) * 200),
                                      weight: weight, reps: 10, exercise: exercise, session: workout))
            }
            history.append(workout)
        }
        try? ctx.save()
        check("T6.learn weight step", exercise.learnedIncrement(at: nil) == 2.5)
        check("T6.next real pin", ProgressionEngine.evaluate(exercise: exercise, at: nil)?.suggestedWeight == 32.5)
        exercise.isAssisted = true
        check("T6.less assistance", ProgressionEngine.evaluate(exercise: exercise, at: nil)?.suggestedWeight == 27.5)
        let current = WorkoutSession(startTime: .now, split: split)
        ctx.insert(current)
        let goal = RepGoal.make(for: exercise, session: current, weight: 30, count: 3)
        check("T7.rep goal matches load and count", goal?.goal == 31 && goal?.best == 30)
        current.isReturn = true
        check("T7.comeback goal", RepGoal.make(for: exercise, session: current, weight: 30, count: 3)?.goal == 27)
        let prediction = WorkoutPredictor(currentSession: current, split: split, allSessions: history,
                                          completedExercises: [], currentExercise: exercise, remainingExercises: [])
            .generatePrediction()
        check("T8.constant durations stay constant", abs((prediction.timeRemaining ?? 0) - 400) < 0.1)
        history[1].splitId = f.split.id
        check("T9.next split follows history", TrainingHistory.suggestedSplit([split, f.split], history: history)?.id == f.split.id)
    }

    // MARK: - E1: JSON export encoder (structure, offset, minutes -> seconds, ordering)

    private static func testWorkoutExportEncoder_E1(_ ctx: ModelContext) {
        let berlin = TimeZone(identifier: "Europe/Berlin")!
        let start = Date(timeIntervalSince1970: 1_768_471_200) // 2026-01-15T10:00:00Z (winter, +01:00)
        let exportedAt = Date(timeIntervalSince1970: 1_783_850_400) // 2026-07-12T10:00:00Z (summer, +02:00)

        let chest = ExerciseCategory(name: "Brust")
        let bench = Exercise(name: "Bankdrücken")
        bench.category = chest
        let row = Exercise(name: "Rudern")
        ctx.insert(chest); ctx.insert(bench); ctx.insert(row)

        let done = WorkoutSession(startTime: start, endTime: start.addingTimeInterval(4020),
                                  actualExerciseOrder: [row.id, bench.id], splitName: "Push", splitId: UUID())
        let active = WorkoutSession(startTime: start.addingTimeInterval(86_400))
        ctx.insert(done); ctx.insert(active)

        // Inserted out of order on purpose: bench set 2 before set 1.
        let bench2 = WorkoutSet(startTime: start.addingTimeInterval(600), weight: 62.5, reps: 6, exercise: bench, session: done)
        let bench1 = WorkoutSet(startTime: start.addingTimeInterval(300), weight: 60, reps: 8, exercise: bench, session: done,
                                restDuration: 135.4, restTimerUsed: true)
        let rowSet = WorkoutSet(startTime: start.addingTimeInterval(100), duration: 3, exercise: row, session: done)
        for set in [bench2, bench1, rowSet] { ctx.insert(set) }
        done.sets = [bench2, bench1, rowSet]

        guard let data = try? WorkoutExport.encode(sessions: [active, done], exportedAt: exportedAt, timeZone: berlin),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let workouts = root["workouts"] as? [[String: Any]], workouts.count == 2,
              let exercises = workouts[0]["exercises"] as? [[String: Any]], exercises.count == 2,
              let rowSets = exercises[0]["sets"] as? [[String: Any]],
              let benchSets = exercises[1]["sets"] as? [[String: Any]], benchSets.count == 2,
              let units = root["units"] as? [String: Any] else {
            check("E1.export decodes into the expected shape", false); return
        }

        check("E1.export header", root["schemaVersion"] as? Int == 1 && root["timeZone"] as? String == "Europe/Berlin"
              && units["weight"] as? String == "kg" && units["weightConvention"] as? String == "per_implement"
              && units["duration"] as? String == "s" && units["restDuration"] as? String == "s")
        check("E1.export exportedAt carries the summer offset", root["exportedAt"] as? String == "2026-07-12T12:00:00+02:00",
              "\(root["exportedAt"] ?? "nil")")
        check("E1.export startedAt/endedAt carry the winter offset",
              workouts[0]["startedAt"] as? String == "2026-01-15T11:00:00+01:00"
              && workouts[0]["endedAt"] as? String == "2026-01-15T12:07:00+01:00",
              "\(workouts[0]["startedAt"] ?? "nil") / \(workouts[0]["endedAt"] ?? "nil")")
        check("E1.export completed workout", workouts[0]["status"] as? String == "completed"
              && workouts[0]["durationSeconds"] as? Int == 4020 && workouts[0]["splitName"] as? String == "Push")
        check("E1.export workouts sorted by start, active session has null end",
              workouts[1]["status"] as? String == "active" && workouts[1]["endedAt"] is NSNull
              && workouts[1]["durationSeconds"] is NSNull)
        check("E1.export exercises follow actualExerciseOrder",
              exercises[0]["name"] as? String == "Rudern" && exercises[0]["order"] as? Int == 1
              && exercises[1]["name"] as? String == "Bankdrücken" && exercises[1]["order"] as? Int == 2
              && exercises[1]["category"] as? String == "Brust" && exercises[0]["category"] is NSNull)
        check("E1.export duration minutes -> seconds", rowSets.first?["durationSeconds"] as? Int == 180,
              "\(rowSets.first?["durationSeconds"] ?? "nil")")
        check("E1.export sets sorted by startTime",
              benchSets[0]["index"] as? Int == 1 && benchSets[0]["weightKg"] as? Double == 60
              && benchSets[0]["loggedAt"] as? String == "2026-01-15T11:05:00+01:00"
              && benchSets[1]["index"] as? Int == 2 && benchSets[1]["weightKg"] as? Double == 62.5)
        check("E1.export set fields incl. explicit nulls",
              benchSets[0]["reps"] as? Int == 8 && benchSets[0]["restAfterSeconds"] as? Int == 135
              && benchSets[0]["restTimerUsed"] as? Bool == true && benchSets[0]["durationSeconds"] is NSNull
              && benchSets[0]["rpe"] is NSNull && benchSets[0]["failure"] is NSNull)
    }
}

// MARK: - Seed data for manual / screenshot UI testing

@MainActor
enum DebugSeed {
    /// Deletes every persisted object so a subsequent seed starts from scratch.
    /// Used by the UI-test harness via the `--uitest-reset` launch argument.
    static func reset(_ context: ModelContext) {
        try? context.delete(model: WorkoutSet.self)
        try? context.delete(model: WorkoutSession.self)
        try? context.delete(model: ExerciseLocationProfile.self)
        try? context.delete(model: Exercise.self)
        try? context.delete(model: Split.self)
        try? context.delete(model: ExerciseCategory.self)
        try? context.delete(model: GymLocation.self)
        try? context.save()
    }

    static func seed(into context: ModelContext) {
        // Avoid double-seeding.
        let existing = try? context.fetch(FetchDescriptor<Split>())
        if let existing, !existing.isEmpty { return }

        let location = GymLocation(name: "Downtown Gym", sortOrder: 0)
        context.insert(location)

        let chest = Exercise(name: "Chest Press", notes: "Squeeze chest",
                             targetWeight: 30, targetSets: 4, minReps: 8, maxReps: 12)
        let row = Exercise(name: "Seated Row", targetWeight: 45, targetSets: 3, minReps: 8, maxReps: 12)
        let curl = Exercise(name: "Bicep Curl", targetWeight: 15, targetSets: 3, minReps: 10, maxReps: 15)
        let plank = Exercise(name: "Plank") // duration based, no target
        [chest, row, curl, plank].forEach { context.insert($0) }

        let split = Split(name: "Upper Body")
        split.setExercises([chest, row, curl, plank])
        context.insert(split)

        // Historical sessions. Chest Press progresses so the newest session fires
        // the progression trigger (all 4 sets at 30 kg x 12 = top of range).
        let plan: [(days: Int, chestReps: Int)] = [(-21, 10), (-14, 13), (-7, 14), (-2, 12)]
        for entry in plan {
            let baseDate = Calendar.current.date(byAdding: .day, value: entry.days, to: Date())!
            let session = WorkoutSession(startTime: baseDate,
                                         endTime: baseDate.addingTimeInterval(3300),
                                         split: split,
                                         gymLocation: location)
            context.insert(session)
            var sets: [WorkoutSet] = []

            for i in 0..<4 {
                let s = WorkoutSet(startTime: baseDate.addingTimeInterval(Double(i) * 300),
                                   weight: 30, reps: entry.chestReps, exercise: chest, session: session,
                                   endTime: baseDate.addingTimeInterval(Double(i) * 300 + 45),
                                   restDuration: 120, restTimerUsed: true)
                context.insert(s); sets.append(s)
            }
            for i in 0..<3 {
                let s = WorkoutSet(startTime: baseDate.addingTimeInterval(1800 + Double(i) * 300),
                                   weight: 45, reps: 10, exercise: row, session: session,
                                   endTime: baseDate.addingTimeInterval(1800 + Double(i) * 300 + 45),
                                   restDuration: 90, restTimerUsed: true)
                context.insert(s); sets.append(s)
            }
            for i in 0..<3 {
                let s = WorkoutSet(startTime: baseDate.addingTimeInterval(2700 + Double(i) * 200),
                                   weight: 15, reps: 12, exercise: curl, session: session,
                                   endTime: baseDate.addingTimeInterval(2700 + Double(i) * 200 + 30),
                                   restDuration: 60, restTimerUsed: false)
                context.insert(s); sets.append(s)
            }
            session.sets = sets
            WorkoutPersistence.recomputeDerivedState(for: session, split: split, in: context)
        }

        try? context.save()
    }
}
#endif
