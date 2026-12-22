import Foundation

enum ExercisePriority: String, CaseIterable {
    case key = "Keep all sets"
    case normal = "Standard"
    case optional = "If time allows"
}

extension Split {
    func priority(of exercise: Exercise) -> ExercisePriority {
        if priorityExerciseIDs?.contains(exercise.id) == true { return .key }
        if optionalExerciseIDs?.contains(exercise.id) == true { return .optional }
        return .normal
    }

    func setPriority(_ priority: ExercisePriority, for exercise: Exercise) {
        priorityExerciseIDs = (priorityExerciseIDs ?? []).filter { $0 != exercise.id }
        optionalExerciseIDs = (optionalExerciseIDs ?? []).filter { $0 != exercise.id }
        if priority == .key { priorityExerciseIDs?.append(exercise.id) }
        if priority == .optional { optionalExerciseIDs?.append(exercise.id) }
    }
}

extension Exercise {
    func learnedIncrement(at location: GymLocation?) -> Double? {
        let weights = (history ?? []).filter {
            $0.session?.endTime != nil && (location == nil || $0.session?.gymLocationId == location?.id)
        }.sorted { $0.startTime > $1.startTime }.compactMap(\.weight).prefix(120)
        let levels = Set(weights.filter { $0 > 0 }.map { Int(($0 * 100).rounded()) }).sorted()
        guard levels.count >= 3 else { return nil }
        let gaps = zip(levels, levels.dropFirst()).map { $1 - $0 }
        let common = Dictionary(grouping: gaps, by: { $0 }).filter { $0.value.count >= 2 }
        return common.keys.sorted().max { common[$0]!.count < common[$1]!.count }.map { Double($0) / 100 }
    }

    func increment(at location: GymLocation?) -> Double? {
        location.flatMap { profile(for: $0)?.weightIncrement } ?? weightIncrement ?? learnedIncrement(at: location)
    }

    func isImprovement(_ weight: Double, over previous: Double) -> Bool {
        isAssisted ? weight < previous : weight > previous
    }
}

struct RepGoal {
    let last: [Int]
    let best: Int
    let goal: Int
    let completed: Int
    let matchingCount: Int

    static func make(for exercise: Exercise, session: WorkoutSession, weight: Double, count: Int) -> RepGoal? {
        guard count > 0, weight > 0 else { return nil }
        let prior = (exercise.history ?? []).filter {
            guard let workout = $0.session, workout.endTime != nil else { return false }
            return workout.startTime < session.startTime && workout.gymLocationId == session.gymLocationId
        }
        let matches = Dictionary(grouping: prior, by: { $0.session?.id }).values.compactMap { sets -> (Date, [Int])? in
            let ordered = sets.sorted { $0.startTime < $1.startTime }
            guard ordered.count >= count, ordered.count == count || session.isReturn,
                  ordered.prefix(count).allSatisfy({ abs(($0.weight ?? 0) - weight) < 0.001 && ($0.reps ?? 0) > 0 })
            else { return nil }
            return (ordered[0].startTime, ordered.prefix(count).compactMap(\.reps))
        }
        guard let last = matches.max(by: { $0.0 < $1.0 })?.1 else { return nil }
        let today = (session.sets ?? []).filter { $0.exercise?.id == exercise.id }
        guard today.count <= count, today.allSatisfy({ abs(($0.weight ?? 0) - weight) < 0.001 }) else { return nil }
        let total = last.reduce(0, +)
        let target = session.isReturn ? max(count, Int(Double(total) * 0.9)) : total + 1
        return RepGoal(last: last, best: matches.map { $0.1.reduce(0, +) }.max() ?? total,
                       goal: target, completed: today.compactMap(\.reps).reduce(0, +), matchingCount: count)
    }
}

enum TrainingHistory {
    static func completed(_ history: [WorkoutSession]) -> [WorkoutSession] {
        history.filter { $0.endTime != nil && $0.sets?.isEmpty == false }.sorted { $0.startTime > $1.startTime }
    }

    static func gap(_ history: [WorkoutSession], now: Date = .now) -> Int? {
        guard let previous = completed(history).first?.endTime else { return nil }
        return Calendar.current.dateComponents([.day], from: previous, to: now).day
    }

    static func suggestedSplit(_ splits: [Split], history: [WorkoutSession]) -> Split? {
        let available = splits.filter { !$0.orderedExercises.isEmpty }
        let recent = completed(history).prefix(50)
        guard let last = recent.first?.splitId else { return available.first }
        var scores: [UUID: Double] = [:]
        for (index, pair) in zip(recent, recent.dropFirst()).enumerated() {
            if pair.1.splitId == last, let next = pair.0.splitId {
                scores[next, default: 0] += pow(0.94, Double(index))
            }
        }
        if let next = available.filter({ scores[$0.id] != nil }).max(by: { scores[$0.id, default: 0] < scores[$1.id, default: 0] }) {
            return next
        }
        return available.first { $0.id != last } ?? available.first
    }

    static func median(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        return (sorted[values.count / 2] + sorted[(values.count - 1) / 2]) / 2
    }
}

struct TrainingPlan {
    let exercises: [Exercise]
    let counts: [Int]  // zero keeps the exercise available as an optional extra
    let finishBy: Date?
    let isReturn: Bool
    let seconds: Double
    let overBudget: Bool

    init(split: Split, history: [WorkoutSession], finishBy: Date? = nil, isReturn: Bool = false,
         fewerSets: Bool = false, now: Date = .now, defaultRest: Double = Constants.Timer.defaultRestDuration) {
        let items = split.orderedExercises
        self.exercises = items
        self.finishBy = finishBy
        self.isReturn = isReturn
        let recent = TrainingHistory.completed(history).filter { $0.splitId == split.id }.prefix(10)
        let durations = recent.compactMap { workout -> Double? in
            guard let end = workout.endTime, let n = workout.sets?.count, n > 0 else { return nil }
            let seconds = end.timeIntervalSince(workout.startTime) / Double(n)
            return (30...900).contains(seconds) ? seconds : nil
        }
        // Per-set cost includes equipment changes and logging time.
        let typical = TrainingHistory.median(durations)
        let costs = items.map { exercise in
            if !exercise.hasTarget {
                let minutes = (exercise.history ?? []).compactMap(\.duration).map(Double.init)
                return (TrainingHistory.median(minutes) ?? 5) * 60
            }
            return typical ?? ((exercise.restTimerDurationOverride ?? defaultRest) + 45)
        }
        var sets = items.map { max(1, ($0.targetSets ?? 1) - (isReturn && fewerSets ? 1 : 0)) }
        let budget = finishBy?.timeIntervalSince(now) ?? .infinity
        var total = zip(costs, sets).reduce(0.0) { $0 + $1.0 * Double($1.1) }
        if total > budget {
            let priority = items.map { split.priority(of: $0) }
            for i in items.indices.reversed() where priority[i] == .optional && total > budget {
                guard sets.filter({ $0 > 0 }).count > 1 else { break }
                total -= costs[i] * Double(sets[i])
                sets[i] = 0
            }
            while total > budget {
                var changed = false
                for i in items.indices.reversed() where priority[i] != .key && sets[i] > 1 && total > budget {
                    sets[i] -= 1
                    total -= costs[i]
                    changed = true
                }
                if !changed { break }
            }
        }
        counts = sets
        seconds = total
        overBudget = total > budget
    }
}

extension WorkoutSession {
    func plannedCount(for exercise: Exercise) -> Int? {
        guard let i = sessionExerciseIDs?.firstIndex(of: exercise.id),
              let counts = plannedSetCounts, counts.indices.contains(i) else { return nil }
        return counts[i]
    }

    func targetSets(for exercise: Exercise) -> Int? {
        guard let n = plannedCount(for: exercise), n > 0, exercise.hasTarget else { return exercise.targetSets }
        return n
    }

    func targetDescription(for exercise: Exercise) -> String? {
        exercise.targetString(for: gymLocation, sets: targetSets(for: exercise))
    }
}
