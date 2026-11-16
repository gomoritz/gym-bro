//
//  SessionManager.swift
//  gym-bro
//
//  Created by Moritz Goessl on 12.01.26.
//

import Foundation
import SwiftData
import UIKit

@Observable
class SessionManager: Identifiable, Hashable {
    let id = UUID()

    // MARK: - Dependencies

    let timerManager = TimerManager()
    private var settings: Settings?
    private var modelContext: ModelContext?

    // MARK: - Session State

    var currentSplit: Split?
    var pendingSplit: Split?

    /// Session-local, stably ordered exercise list for the running workout.
    ///
    /// Snapshotted from `split.orderedExercises` when the session starts, so it
    /// carries the user's planned order. The underlying `split.exercises` is a
    /// SwiftData many-to-many relationship with no ordering guarantee: it can be
    /// re-materialized (and reordered) on any `context.save()`, so indexing into it is
    /// unsafe for live session state. Everything in-session — current exercise,
    /// remaining exercises, the next/starting/replacement pickers — resolves against
    /// this array instead.
    ///
    /// `replaceCurrentExercise` mutates only this array; the persisted split is never
    /// touched, so a replacement applies to today's workout only.
    private(set) var sessionExercises: [Exercise] = []

    /// Index into `sessionExercises` — NOT into `currentSplit.exercises`.
    var currentExerciseIndex: Int = 0
    var transitionToExercise: Exercise?
    var activeSession: WorkoutSession?
    var currentLocation: GymLocation?

    var isChoosingNextExercise: Bool = false
    var isChoosingStartingExercise: Bool = false
    var isChoosingReplacement: Bool = false

    // MARK: - Timer Forwarding

    var isRestTimerActive: Bool { timerManager.isActive }
    var restTimerDuration: TimeInterval { timerManager.duration }
    var restTimeRemaining: TimeInterval { timerManager.timeRemaining }
    var timerEndDate: Date? { timerManager.projectedEndTime }
    var isTimerExpired: Bool {
        get { timerManager.isExpired }
        set { timerManager.isExpired = newValue }
    }

    // MARK: - Computed Properties

    var currentExercise: Exercise? {
        // `currentSplit` is only set once the session actually starts; without it
        // `sessionExercises` is merely the pending snapshot taken by `startSession`
        // (e.g. while the starting-exercise picker is up, or after it was cancelled).
        guard currentSplit != nil,
              currentExerciseIndex >= 0,
              currentExerciseIndex < sessionExercises.count else {
            return nil
        }
        return sessionExercises[currentExerciseIndex]
    }

    var currentSetNumber: Int {
        guard let session = activeSession,
              let currentEx = currentExercise,
              let sets = session.sets else {
            return 1
        }
        let setsForCurrentExercise = sets.filter { $0.exercise?.id == currentEx.id }
        return setsForCurrentExercise.count + 1
    }

    var hasReachedCurrentExerciseTarget: Bool {
        guard let targetSets = currentExercise?.targetSets else { return false }
        return currentSetNumber >= targetSets
    }

    var lastSet: WorkoutSet? {
        guard let session = activeSession,
              let sets = session.sets else {
            return nil
        }
        return sets
            .sorted { $0.startTime > $1.startTime }
            .first
    }

    var lastSetForCurrentExercise: WorkoutSet? {
        guard let session = activeSession,
              let currentEx = currentExercise,
              let sets = session.sets else {
            return nil
        }
        return sets
            .filter { $0.exercise?.id == currentEx.id }
            .sorted { $0.startTime > $1.startTime }
            .first
    }

    var isSessionActive: Bool {
        return activeSession != nil
    }

    var remainingExercisesInSplit: [Exercise] {
        guard let session = activeSession else {
            return []
        }
        let completedExerciseIds = Set((session.sets ?? []).compactMap { $0.exercise?.id })
        let currentExerciseId = currentExercise?.id
        return sessionExercises.filter { exercise in
            exercise.id != currentExerciseId && !completedExerciseIds.contains(exercise.id)
        }
    }

    var categoryAlternatives: [Exercise] {
        guard let exercise = currentExercise,
              let category = exercise.category,
              let exercises = category.exercises else {
            return []
        }
        // Exclude everything already planned for this session (including the
        // current exercise): replacing with an exercise that is still coming up
        // would otherwise duplicate it in the session list.
        let plannedIds = Set(sessionExercises.map { $0.id })
        return exercises.filter { !plannedIds.contains($0.id) }
    }

    // MARK: - Session Management

    func configure(settings: Settings) {
        self.settings = settings
        setupTimerCallbacks()
        WatchWorkoutBridge.shared.connect(to: self)
    }

    func startSession(for split: Split, location: GymLocation? = nil, context: ModelContext) {
        self.pendingSplit = split
        self.currentLocation = location
        self.modelContext = context
        // Snapshot the split's exercises once, up front, in the user's planned
        // order. From here on the session works exclusively against this stable copy.
        self.sessionExercises = split.orderedExercises

        if sessionExercises.count > 1 {
            self.isChoosingStartingExercise = true
        } else {
            startSessionWithExercise(at: 0)
        }
    }

    func startSessionWithExercise(at index: Int) {
        guard let split = pendingSplit, let context = modelContext else { return }

        self.currentSplit = split
        self.currentExerciseIndex = index
        self.transitionToExercise = nil

        let session = WorkoutPersistence.createSession(for: split, at: index, location: currentLocation, in: context)
        self.activeSession = session
        self.pendingSplit = nil

        let exerciseName = currentExercise?.name
        let setNum = currentSetNumber

        print("Starting session with \(sessionExercises.count) exercises")

        Task { @MainActor in
            if let name = exerciseName {
                WorkoutLiveActivityManager.shared.startWorkoutActivity(
                    exerciseName: name,
                    setNumber: setNum
                )
            }
            WatchWorkoutBridge.shared.startCompanionWorkout()
        }
    }

    func logSet(weight: Double, reps: Int) {
        guard let session = activeSession,
              let exercise = currentExercise,
              let context = modelContext else {
            return
        }
        let wasTimerActive = isRestTimerActive || isTimerExpired
        WorkoutPersistence.logWeightSet(
            weight: weight,
            reps: reps,
            exercise: exercise,
            session: session,
            previousSet: lastSet,
            wasTimerActive: wasTimerActive,
            in: context
        )
        WatchWorkoutBridge.shared.publishCurrentState()
    }

    func logDurationSet(minutes: Int) {
        guard let session = activeSession,
              let exercise = currentExercise,
              let context = modelContext else {
            return
        }
        let wasTimerActive = isRestTimerActive || isTimerExpired
        WorkoutPersistence.logDurationSet(
            minutes: minutes,
            exercise: exercise,
            session: session,
            previousSet: lastSet,
            wasTimerActive: wasTimerActive,
            in: context
        )
        WatchWorkoutBridge.shared.publishCurrentState()
    }

    func nextExercise() -> Bool {
        guard currentSplit != nil, !sessionExercises.isEmpty else {
            return false
        }

        if isRestTimerActive {
            toggleTimer()
        }

        let remaining = remainingExercisesInSplit

        if remaining.count > 1 {
            isChoosingNextExercise = true
            return true
        } else if let next = remaining.first {
            selectNextExercise(next)
            return true
        }

        return false
    }

    /// Swaps the current exercise for `replacement` **for this session only**.
    ///
    /// The persisted split is deliberately left untouched — the whole point of the
    /// feature is "do an alternative today" without editing the plan. Sets logged
    /// after the swap reference `replacement`, so its history/progression is correct.
    func replaceCurrentExercise(with replacement: Exercise) {
        guard currentExerciseIndex >= 0,
              currentExerciseIndex < sessionExercises.count,
              sessionExercises[currentExerciseIndex].id != replacement.id,
              !sessionExercises.contains(where: { $0.id == replacement.id }) else {
            return
        }

        sessionExercises[currentExerciseIndex] = replacement
        isChoosingReplacement = false

        Task { @MainActor in
            WorkoutLiveActivityManager.shared.startWorkoutActivity(
                exerciseName: replacement.name,
                setNumber: currentSetNumber
            )
            WatchWorkoutBridge.shared.publishCurrentState()
        }
    }

    func selectNextExercise(_ exercise: Exercise) {
        guard let index = sessionExercises.firstIndex(where: { $0.id == exercise.id }) else {
            return
        }

        let isStartingExercise = isChoosingStartingExercise
        isChoosingNextExercise = false
        isChoosingStartingExercise = false

        if isStartingExercise {
            startSessionWithExercise(at: index)
        } else {
            if isRestTimerActive {
                stopTimer()
            }
            currentExerciseIndex = index
            transitionToExercise = exercise
            startTimer()
        }
    }

    func endSession() {
        guard let session = activeSession,
              let context = modelContext else {
            return
        }

        WorkoutPersistence.endSession(session, split: currentSplit, in: context)
        WorkoutExport.scheduleExport(from: context)

        activeSession = nil
        currentSplit = nil
        sessionExercises = []
        currentExerciseIndex = 0
        transitionToExercise = nil
        currentLocation = nil

        if isRestTimerActive {
            toggleTimer()
        }

        Task { @MainActor in
            WorkoutLiveActivityManager.shared.endWorkoutActivity()
            WatchWorkoutBridge.shared.publishCurrentState()
        }
    }

    // MARK: - Timer Management

    func toggleTimer() {
        if isRestTimerActive {
            stopTimer()
        } else {
            startTimer()
        }
    }

    func startTimer() {
        Task { @MainActor in
            WorkoutLiveActivityManager.shared.requestNotificationAuthorization()
        }

        let duration: TimeInterval
        if transitionToExercise != nil {
            duration = settings?.defaultTransitionTimerDuration ?? Constants.Timer.defaultTransitionDuration
        } else {
            if let exercise = currentExercise,
               let override = exercise.restTimerDurationOverride {
                duration = override
            } else {
                duration = settings?.defaultRestTimerDuration ?? Constants.Timer.defaultRestDuration
            }
        }

        timerManager.start(duration: duration)
        WatchWorkoutBridge.shared.publishCurrentState()

        // Update live activity
        if let transition = transitionToExercise {
            let target = transition.targetString(for: currentLocation)
            let notes = transition.effectiveNotes(for: currentLocation)
            Task { @MainActor in
                WorkoutLiveActivityManager.shared.startTransitionTimer(
                    nextExerciseName: transition.name,
                    target: target,
                    notes: notes,
                    duration: duration
                )
            }
        } else if let exercise = currentExercise {
            Task { @MainActor in
                WorkoutLiveActivityManager.shared.startRestTimer(
                    currentExerciseName: exercise.name,
                    currentSetNumber: currentSetNumber,
                    duration: duration
                )
                openFlashcardsIfEnabled()
            }
        }
    }

    /// Switches to the study app's flashcard session during rest, if enabled in Settings.
    /// Only while GymBro is on screen, so a set logged on the Watch never pulls the phone away.
    @MainActor
    private func openFlashcardsIfEnabled() {
        guard settings?.openFlashcardsOnRest == true,
              UIApplication.shared.applicationState == .active
        else {
            return
        }
        UIApplication.shared.open(Constants.StudyApp.flashcardSessionURL)
    }

    private func stopTimer() {
        timerManager.stop()

        if transitionToExercise != nil {
            transitionToExercise = nil
        }

        if let exercise = currentExercise {
            Task { @MainActor in
                WorkoutLiveActivityManager.shared.updateToIdle(
                    exerciseName: exercise.name,
                    setNumber: currentSetNumber
                )
            }
        }
        WatchWorkoutBridge.shared.publishCurrentState()
    }

    func stopTimerFromCompanion() {
        stopTimer()
    }

    func acknowledgeTimerExpiry() {
        if isTimerExpired {
            if let exercise = currentExercise {
                Task { @MainActor in
                    WorkoutLiveActivityManager.shared.acknowledgeExpiredTimer(
                        exerciseName: exercise.name,
                        setNumber: currentSetNumber
                    )
                }
            }
            timerManager.acknowledgeExpiry()
            WatchWorkoutBridge.shared.publishCurrentState()
        }
    }

    // MARK: - Private

    private func setupTimerCallbacks() {
        timerManager.onTimerExpired = { [weak self] in
            guard let self = self else { return }
            Task { @MainActor in
                if let transition = self.transitionToExercise {
                    WorkoutLiveActivityManager.shared.setTransitionTimerExpired(
                        nextExerciseName: transition.name,
                        target: transition.targetString(for: self.currentLocation),
                        notes: transition.effectiveNotes(for: self.currentLocation)
                    )
                } else if let exercise = self.currentExercise {
                    WorkoutLiveActivityManager.shared.setRestTimerExpired(
                        currentExerciseName: exercise.name,
                        currentSetNumber: self.currentSetNumber
                    )
                }
                WatchWorkoutBridge.shared.publishCurrentState()
            }
        }
    }

    // MARK: - Hashable Conformance

    static func == (lhs: SessionManager, rhs: SessionManager) -> Bool {
        lhs.id == rhs.id
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
}

#if DEBUG
extension SessionManager {
    /// Test-only wiring for the DEBUG logic harness: puts the manager into the same
    /// state `startSessionWithExercise` would produce, without the picker flow.
    ///
    /// `startingAt` is resolved by identity, never by position: the caller should
    /// not have to know which slot an exercise ends up in.
    func configureForTesting(
        split: Split,
        session: WorkoutSession,
        context: ModelContext,
        startingAt exercise: Exercise? = nil
    ) {
        self.currentSplit = split
        self.activeSession = session
        self.sessionExercises = split.orderedExercises
        self.currentExerciseIndex = exercise
            .flatMap { target in sessionExercises.firstIndex { $0.id == target.id } } ?? 0
        self.modelContext = context
    }
}
#endif
