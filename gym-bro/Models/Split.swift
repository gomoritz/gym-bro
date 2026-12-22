//
//  Split.swift
//  gym-bro
//
//  Created by Moritz Gößl on 08.01.26.
//

import Foundation
import SwiftData

@Model
class Split: Identifiable {
    var id: UUID = UUID()

    var name: String = ""
    var priorityExerciseIDs: [UUID]?
    var optionalExerciseIDs: [UUID]?

    /// The user-defined order of `exercises`, stored explicitly as exercise IDs.
    ///
    /// `exercises` is a SwiftData many-to-many relationship and therefore has **no**
    /// persisted ordering: the array order is whatever the store hands back and can
    /// change on any `save()` or CloudKit merge. Reordering the relationship array
    /// itself (`move(fromOffsets:toOffset:)`) is not durable — the old order comes
    /// back a few seconds later once the relationship is re-materialised.
    ///
    /// Optional with no default so CloudKit stays happy and existing splits (which
    /// have no stored order) keep working; see `orderedExercises` for the fallback.
    var exerciseOrder: [UUID]?

    @Relationship(inverse: \Exercise.splits)
    var exercises: [Exercise]?

    @Relationship(deleteRule: .nullify, inverse: \WorkoutSession.split)
    var sessions: [WorkoutSession]?

    init(id: UUID = UUID(), name: String, exercises: [Exercise] = []) {
        self.id = id
        self.name = name
        self.exercises = exercises
        self.exerciseOrder = exercises.map(\.id)
    }

    // MARK: - Ordering

    /// The split's exercises in the order the user planned them.
    ///
    /// This is the only supported way to list, iterate or count a split's exercises.
    /// Reading `exercises` directly is fine for pure membership checks, never for
    /// anything positional.
    ///
    /// - Exercises listed in `exerciseOrder` come first, in that order.
    /// - Exercises in the relationship that `exerciseOrder` does not mention — e.g.
    ///   added by an older app build or by a CloudKit merge — are appended in a
    ///   deterministic fallback order (name, then ID) so two devices agree.
    /// - IDs in `exerciseOrder` without a matching exercise are ignored.
    /// - Splits with no stored order at all (pre-`exerciseOrder` data) fall back to
    ///   that same deterministic order instead of the store's arbitrary one.
    var orderedExercises: [Exercise] {
        storedExercises.filter { $0.archivedAt == nil }
    }

    // Archived members keep their positions even if the visible list is edited.
    private var storedExercises: [Exercise] {
        let all = exercises ?? []

        var byID: [UUID: Exercise] = [:]
        byID.reserveCapacity(all.count)
        for exercise in all where byID[exercise.id] == nil {
            byID[exercise.id] = exercise
        }

        var result: [Exercise] = []
        result.reserveCapacity(byID.count)

        for id in exerciseOrder ?? [] {
            if let exercise = byID.removeValue(forKey: id) {
                result.append(exercise)
            }
        }

        result.append(contentsOf: byID.values.sorted(by: Split.fallbackOrder))
        return result
    }

    /// Deterministic tie-breaker for exercises the stored order does not cover.
    /// Name first (stable and meaningful to the user), ID as the final tie-break so
    /// two exercises with the same name still sort identically on every device.
    static func fallbackOrder(_ lhs: Exercise, _ rhs: Exercise) -> Bool {
        if lhs.name != rhs.name { return lhs.name < rhs.name }
        return lhs.id.uuidString < rhs.id.uuidString
    }

    // MARK: - Mutation
    //
    // Every write path goes through these so `exerciseOrder` can never drift out of
    // sync with the relationship.

    /// Replaces the split's exercises and records exactly that order.
    func setExercises(_ ordered: [Exercise]) {
        exercises = ordered
        exerciseOrder = ordered.map(\.id)
    }

    /// Appends `exercise` to the end of the planned order. No-op if already present.
    func addExercise(_ exercise: Exercise) {
        guard !containsExercise(exercise) else { return }

        // Normalise first: a legacy split without a stored order gets its implicit
        // fallback order pinned down before we append, so adding one exercise does
        // not silently reshuffle the rest.
        var order = storedExercises.map(\.id)

        if exercises == nil { exercises = [] }
        exercises?.append(exercise)

        order.append(exercise.id)
        exerciseOrder = order
    }

    /// Removes `exercise` from the split and from the stored order.
    func removeExercise(_ exercise: Exercise) {
        var order = storedExercises.map(\.id)
        order.removeAll { $0 == exercise.id }

        exercises?.removeAll { $0.id == exercise.id }
        exerciseOrder = order
        priorityExerciseIDs?.removeAll { $0 == exercise.id }
        optionalExerciseIDs?.removeAll { $0 == exercise.id }
    }

    /// Persists `ordered` as the new planned order. The relationship itself is left
    /// alone — only `exerciseOrder` decides what the user sees.
    func reorderExercises(_ ordered: [Exercise]) {
        var visible = ordered.makeIterator()
        exerciseOrder = storedExercises.map { exercise in
            exercise.archivedAt == nil ? (visible.next()?.id ?? exercise.id) : exercise.id
        }
    }

    func containsExercise(_ exercise: Exercise) -> Bool {
        (exercises ?? []).contains { $0.id == exercise.id }
    }
}
