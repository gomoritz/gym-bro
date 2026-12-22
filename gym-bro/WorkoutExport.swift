//
//  WorkoutExport.swift
//  gym-bro
//
//  Writes the full workout history as JSON (gymbro-export.json) for external
//  analysis. The same encoder backs the automatic iCloud Drive export and the
//  share button in Settings. Read-only on the data model.
//

import CoreTransferable
import Foundation
import SwiftData
import UniformTypeIdentifiers
import os

private nonisolated let logger = Logger(subsystem: "com.gym-bro", category: "WorkoutExport")

enum WorkoutExport {
    nonisolated static let fileName = "gymbro-export.json"
    nonisolated static let ubiquityContainerIdentifier = "iCloud.me.goessl.gym-bro"
    static let schemaVersion = 1

    // MARK: - Encoding

    /// Encodes every workout session in the store, oldest first.
    static func encode(context: ModelContext, exportedAt: Date = .now, timeZone: TimeZone = .current,
                       assistanceBackup: AssistanceMigration.Backup? = nil) throws -> Data {
        let sessions = try context.fetch(FetchDescriptor<WorkoutSession>(sortBy: [SortDescriptor(\.startTime)]))
        return try encode(sessions: sessions, exportedAt: exportedAt, timeZone: timeZone, assistanceBackup: assistanceBackup)
    }

    static func encode(sessions: [WorkoutSession], exportedAt: Date, timeZone: TimeZone,
                       assistanceBackup: AssistanceMigration.Backup? = nil) throws -> Data {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = timeZone
        let iso: (Date) -> String = { formatter.string(from: $0) }

        let export = ExportFile(
            schemaVersion: schemaVersion,
            exportedAt: iso(exportedAt),
            timeZone: timeZone.identifier,
            units: Units(),
            assistanceBackup: assistanceBackup,
            workouts: sessions.sorted { $0.startTime < $1.startTime }.map { workout(from: $0, iso: iso) }
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(export)
    }

    private static func workout(from session: WorkoutSession, iso: (Date) -> String) -> Workout {
        // Group sets by exercise. Sets whose exercise is gone cannot be named and are dropped.
        var setsByExercise: [UUID: (exercise: Exercise, sets: [WorkoutSet])] = [:]
        for set in session.sets ?? [] {
            guard let exercise = set.exercise else { continue }
            setsByExercise[exercise.id, default: (exercise, [])].sets.append(set)
        }

        // Exercises follow actualExerciseOrder; anything not listed there (e.g. a
        // still-active session) follows by the time of its first set.
        let order = session.actualExerciseOrder ?? []
        let groups = setsByExercise.values
            .map { (exercise: $0.exercise, sets: $0.sets.sorted { $0.startTime < $1.startTime }) }
            .sorted { a, b in
                let ia = order.firstIndex(of: a.exercise.id) ?? Int.max
                let ib = order.firstIndex(of: b.exercise.id) ?? Int.max
                if ia != ib { return ia < ib }
                return a.sets[0].startTime < b.sets[0].startTime
            }

        let exercises = groups.enumerated().map { position, group in
            WorkoutExercise(
                exerciseId: group.exercise.id.uuidString,
                name: group.exercise.name,
                category: group.exercise.category?.name,
                order: position + 1,
                sets: group.sets.enumerated().map { index, set in
                    ExportSet(
                        index: index + 1,
                        loggedAt: iso(set.startTime),
                        weightKg: set.weight,
                        reps: set.reps,
                        durationSeconds: set.duration.map { $0 * 60 }, // stored in minutes
                        restAfterSeconds: set.restDuration.map { Int($0.rounded()) },
                        restTimerUsed: set.restTimerUsed,
                        rpe: set.rpe,
                        failure: set.wasFailure
                    )
                }
            )
        }

        return Workout(
            id: session.id.uuidString,
            startedAt: iso(session.startTime),
            endedAt: session.endTime.map(iso),
            durationSeconds: session.endTime.map { Int($0.timeIntervalSince(session.startTime).rounded()) },
            cardsReviewed: session.cardsReviewed,
            isReturn: session.isReturn,
            status: session.endTime == nil ? "active" : "completed",
            splitName: session.splitName,
            splitId: session.splitId?.uuidString,
            location: session.gymLocationName,
            locationId: session.gymLocationId?.uuidString,
            skippedExerciseIds: (session.skippedExerciseIds ?? []).map(\.uuidString),
            exercises: exercises
        )
    }

    // MARK: - Automatic export to iCloud Drive

    private static var pendingExport: Task<Void, Never>?

    /// Debounced: rapid triggers (end of workout + backgrounding) collapse into
    /// one write. Never throws; failures are only logged.
    static func scheduleExport(from context: ModelContext, backup: Bool = false) {
        #if DEBUG
        // Test launches run against seeded / in-memory data that must never
        // overwrite the real export.
        if DebugTestFlags.runLogicTests || DebugTestFlags.seedTestData || DebugTestFlags.resetStore { return }
        #endif

        if backup { saveVersion(from: context) }
        pendingExport?.cancel()
        pendingExport = Task { @MainActor in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }

            let data: Data
            do {
                // An empty store (e.g. fresh install before CloudKit has synced)
                // must not overwrite a good export.
                guard try context.fetchCount(FetchDescriptor<WorkoutSession>()) > 0 else { return }
                data = try encode(context: context)
            } catch {
                logger.error("Export encoding failed: \(error.localizedDescription)")
                return
            }
            await Task.detached(priority: .utility) { writeToICloud(data) }.value
        }
    }

    // Capture before the destructive edit. Debouncing the live export must never
    // cancel an older version or replace it with a post-edit snapshot.
    static func saveVersion(from context: ModelContext) {
        #if DEBUG
        if DebugTestFlags.runLogicTests || DebugTestFlags.seedTestData || DebugTestFlags.resetStore { return }
        #endif
        do {
            guard try context.fetchCount(FetchDescriptor<WorkoutSession>()) > 0 else { return }
            let data = try encode(context: context)
            let stamp = Date.now.ISO8601Format().replacingOccurrences(of: ":", with: "-")
            let name = "gymbro-\(stamp)-\(UUID().uuidString.prefix(8)).json"
            Task.detached(priority: .utility) {
                writeToICloud(data, version: name)
            }
        } catch {
            logger.error("Backup failed: \(error.localizedDescription)")
        }
    }

    private nonisolated static func writeToICloud(_ data: Data, version: String? = nil) {
        // Must run off the main thread: resolving the container can block.
        guard let container = FileManager.default.url(forUbiquityContainerIdentifier: ubiquityContainerIdentifier) else {
            logger.error("Export skipped: iCloud container unavailable")
            return
        }
        let documents = container.appendingPathComponent("Documents", isDirectory: true)
        let directory = version == nil ? documents : documents.appendingPathComponent("Backups", isDirectory: true)
        let url = directory.appendingPathComponent(version ?? fileName)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            logger.error("Backup folder unavailable: \(error.localizedDescription)")
            return
        }

        var coordinationError: NSError?
        var writeError: Error?
        NSFileCoordinator().coordinate(writingItemAt: url, options: .forReplacing, error: &coordinationError) { target in
            do {
                try data.write(to: target, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            } catch {
                writeError = error
            }
        }
        if let error = coordinationError ?? writeError {
            logger.error("Export write failed: \(error.localizedDescription)")
        } else {
            logger.info("Exported \(data.count) bytes to \(url.path)")
        }
    }
}

// MARK: - Share

/// Encodes lazily when the share sheet asks for the file.
struct WorkoutExportFile: Transferable {
    let container: ModelContainer

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .json) { file in
            let data = try await MainActor.run { try WorkoutExport.encode(context: file.container.mainContext) }
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(WorkoutExport.fileName)
            try data.write(to: url, options: .atomic)
            return SentTransferredFile(url)
        }
    }
}

// MARK: - Format (schemaVersion 1)

private struct ExportFile: Encodable {
    let schemaVersion: Int
    let exportedAt: String
    let timeZone: String
    let units: Units
    let assistanceBackup: AssistanceMigration.Backup?
    let workouts: [Workout]
}

private struct Units: Encodable {
    let weight = "kg"
    let weightConvention = "per_implement"
    let duration = "s"
    let restDuration = "s"
}

// Optionals are written as explicit `null` (custom encode) so every key is always present.

private struct Workout: Encodable {
    let id: String
    let startedAt: String
    let endedAt: String?
    let durationSeconds: Int?
    let cardsReviewed: Int
    let isReturn: Bool
    let status: String
    let splitName: String?
    let splitId: String?
    let location: String?
    let locationId: String?
    let skippedExerciseIds: [String]
    let exercises: [WorkoutExercise]

    enum CodingKeys: String, CodingKey {
        case id, startedAt, endedAt, durationSeconds, cardsReviewed, isReturn, status, splitName, splitId, location, locationId, skippedExerciseIds, exercises
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(startedAt, forKey: .startedAt)
        try c.encode(endedAt, forKey: .endedAt)
        try c.encode(durationSeconds, forKey: .durationSeconds)
        try c.encode(cardsReviewed, forKey: .cardsReviewed)
        try c.encode(isReturn, forKey: .isReturn)
        try c.encode(status, forKey: .status)
        try c.encode(splitName, forKey: .splitName)
        try c.encode(splitId, forKey: .splitId)
        try c.encode(location, forKey: .location)
        try c.encode(locationId, forKey: .locationId)
        try c.encode(skippedExerciseIds, forKey: .skippedExerciseIds)
        try c.encode(exercises, forKey: .exercises)
    }
}

private struct WorkoutExercise: Encodable {
    let exerciseId: String
    let name: String
    let category: String?
    let order: Int
    let sets: [ExportSet]

    enum CodingKeys: String, CodingKey { case exerciseId, name, category, order, sets }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(exerciseId, forKey: .exerciseId)
        try c.encode(name, forKey: .name)
        try c.encode(category, forKey: .category)
        try c.encode(order, forKey: .order)
        try c.encode(sets, forKey: .sets)
    }
}

private struct ExportSet: Encodable {
    let index: Int
    let loggedAt: String
    let weightKg: Double?
    let reps: Int?
    let durationSeconds: Int?
    let restAfterSeconds: Int?
    let restTimerUsed: Bool?
    let rpe: Int?
    let failure: Bool?

    enum CodingKeys: String, CodingKey {
        case index, loggedAt, weightKg, reps, durationSeconds, restAfterSeconds, restTimerUsed, rpe, failure
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(index, forKey: .index)
        try c.encode(loggedAt, forKey: .loggedAt)
        try c.encode(weightKg, forKey: .weightKg)
        try c.encode(reps, forKey: .reps)
        try c.encode(durationSeconds, forKey: .durationSeconds)
        try c.encode(restAfterSeconds, forKey: .restAfterSeconds)
        try c.encode(restTimerUsed, forKey: .restTimerUsed)
        try c.encode(rpe, forKey: .rpe)
        try c.encode(failure, forKey: .failure)
    }
}
