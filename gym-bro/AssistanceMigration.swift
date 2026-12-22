import Foundation
import SwiftData

/// Legacy entries stored 60 kg minus the machine's counterweight.
struct AssistanceMigration {
    static func matches(_ name: String) -> Bool {
        let key = name.lowercased().filter {
            !$0.isWhitespace && $0.unicodeScalars.first?.properties.generalCategory != .dashPunctuation
        }
        return key == "assisteddips" || key == "assistedpullups"
    }

    struct Profile: Codable, Equatable, Identifiable {
        let id: UUID
        let gym: String
        var target: Double?
        var previous: Double?
    }

    struct Entry: Codable, Equatable, Identifiable {
        let id: UUID
        let name: String
        var target: Double?
        var weights: [UUID: Double]
        var profiles: [Profile]

        init(_ exercise: Exercise) throws {
            id = exercise.id
            name = exercise.name
            target = exercise.targetWeight
            weights = [:]
            for set in Set(exercise.history ?? []) {
                guard let weight = set.weight else { continue }
                guard weights.updateValue(weight, forKey: set.id) == nil else { throw Failure.duplicate }
            }
            profiles = Set(exercise.locationProfiles ?? []).map {
                Profile(id: $0.id, gym: $0.location?.name ?? "Unknown gym",
                        target: $0.targetWeight, previous: $0.previousWeight)
            }.sorted { $0.id.uuidString < $1.id.uuidString }
            guard Set(profiles.map(\.id)).count == profiles.count else { throw Failure.duplicate }
        }

        var canConvert: Bool {
            let values = Array(weights.values) + [target].compactMap { $0 }
                + profiles.flatMap { [$0.target, $0.previous].compactMap { $0 } }
            return values.allSatisfy { (0..<60).contains($0) }
        }

        var converted: Entry {
            var copy = self
            copy.target = target.map { 60 - $0 }
            copy.weights = weights.mapValues { 60 - $0 }
            for i in profiles.indices {
                copy.profiles[i].target = profiles[i].target.map { 60 - $0 }
                copy.profiles[i].previous = profiles[i].previous.map { 60 - $0 }
            }
            return copy
        }

        // Call only after matching the complete snapshot by ID and value.
        func write(to exercise: Exercise, migrationID: UUID?) {
            exercise.isAssisted = migrationID != nil
            exercise.assistanceMigrationID = migrationID
            exercise.targetWeight = target
            for set in exercise.history ?? [] where set.weight != nil {
                set.weight = weights[set.id]
            }
            for profile in exercise.locationProfiles ?? [] {
                guard let saved = profiles.first(where: { $0.id == profile.id }) else { continue }
                profile.targetWeight = saved.target
                profile.previousWeight = saved.previous
            }
        }
    }

    struct Backup: Codable {
        let id: UUID
        let affected: [UUID]
        let exercises: [Entry]
    }

    enum Failure: LocalizedError {
        case duplicate, changed, invalid, cannotUndo, backup
        var errorDescription: String? {
            switch self {
            case .duplicate: "Duplicate records found. Check your synced data first."
            case .changed: "The data has changed. Check the updated preview and try again."
            case .invalid: "Legacy weights must be at least 0 and below 60 kg."
            case .cannotUndo: "These exercises have changed since conversion. Undo would overwrite newer data. Your backup is still available."
            case .backup: "Could not verify the local backup. No weights were changed."
            }
        }
    }

    var directory = URL.applicationSupportDirectory.appending(path: "AssistanceBackups")

    func file(for id: UUID) -> URL {
        directory.appending(path: "gymbro-before-conversion-\(id).json")
    }

    static func candidates(_ exercises: [Exercise]) -> [Exercise] {
        exercises.filter { matches($0.name) && !$0.isAssisted && $0.assistanceMigrationID == nil }
            .sorted { $0.id.uuidString < $1.id.uuidString }
    }

    static func preview(_ exercises: [Exercise]) throws -> [Entry] {
        try candidates(exercises).map { try Entry($0) }
    }

    @discardableResult
    func convert(_ preview: [Entry], in context: ModelContext) throws -> UUID {
        if context.hasChanges { try context.save() }
        let all = try context.fetch(FetchDescriptor<Exercise>())
        let exercises = Self.candidates(all)
        guard !preview.isEmpty, try exercises.map({ try Entry($0) }) == preview else { throw Failure.changed }
        guard preview.allSatisfy(\.canConvert) else { throw Failure.invalid }
        guard Set(all.map(\.id)).count == all.count else { throw Failure.duplicate }

        let backup = Backup(id: UUID(), affected: preview.map(\.id), exercises: try all.map { try Entry($0) })
        let data = try WorkoutExport.encode(context: context, assistanceBackup: backup)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = file(for: backup.id)
        try data.write(to: url, options: [.atomic, .completeFileProtection])
        guard try Data(contentsOf: url) == data else { throw Failure.backup }

        for (exercise, entry) in zip(exercises, preview) {
            entry.converted.write(to: exercise, migrationID: backup.id)
        }
        try save(context)
        return backup.id
    }

    func undo(_ id: UUID, in context: ModelContext) throws {
        struct Archive: Decodable { let assistanceBackup: Backup }
        let data = try Data(contentsOf: file(for: id))
        let backup = try JSONDecoder().decode(Archive.self, from: data).assistanceBackup
        guard backup.id == id, !backup.affected.isEmpty else { throw Failure.backup }
        if context.hasChanges { try context.save() }
        let all = try context.fetch(FetchDescriptor<Exercise>())
        let affected = all.filter { $0.assistanceMigrationID == id }
        guard affected.count == backup.affected.count,
              Set(affected.map(\.id)) == Set(backup.affected) else { throw Failure.cannotUndo }

        // Validate the entire batch before restoring anything, including after relaunch.
        let restores = try affected.map { exercise in
            guard exercise.isAssisted,
                  let original = backup.exercises.first(where: { $0.id == exercise.id }),
                  try Entry(exercise) == original.converted else { throw Failure.cannotUndo }
            return (exercise, original)
        }
        for (exercise, original) in restores {
            original.write(to: exercise, migrationID: nil)
        }
        try save(context)
    }

    private func save(_ context: ModelContext) throws {
        do {
            try context.save()
        } catch {
            context.rollback()
            throw error
        }
        WorkoutExport.scheduleExport(from: context)
    }
}
