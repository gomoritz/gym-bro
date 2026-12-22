import SwiftData
import SwiftUI

struct AssistanceMigrationView: View {
    @Environment(\.modelContext) private var context
    @Environment(SessionManager.self) private var session
    @Query private var exercises: [Exercise]
    @State private var confirmation: Action?
    @State private var errorMessage: String?

    private let migration = AssistanceMigration()
    private enum Action: Identifiable {
        case convert([AssistanceMigration.Entry])
        case undo(UUID)

        var id: String {
            switch self {
            case .convert: "Convert weights?"
            case .undo: "Restore original weights?"
            }
        }
    }

    var body: some View {
        let matches = exercises.filter { AssistanceMigration.matches($0.name) }
        let batches = Set(exercises.compactMap(\.assistanceMigrationID))
        Form {
            Section {
                Text("For Assisted Dips and Assisted Pull-Ups logged as 60 kg minus the machine’s counterweight. Wait for iCloud to finish syncing and check every value before converting.")
                Text("After conversion, enter the counterweight shown on the machine. Less assistance counts as progress.")
            }
            if session.isSessionActive {
                Text("Finish your workout before changing weights.").foregroundStyle(.orange)
            }
            ForEach(batches.sorted(by: { $0.uuidString < $1.uuidString }), id: \.self) { id in
                convertedSection(id)
            }
            ForEach(matches.filter { $0.isAssisted && $0.assistanceMigrationID == nil }) { exercise in
                LabeledContent(exercise.name, value: "Already assisted")
            }
            if matches.isEmpty && batches.isEmpty {
                Text("No matching exercises found.").foregroundStyle(.secondary)
            }
            switch Result(catching: { try AssistanceMigration.preview(exercises) }) {
            case .success(let entries):
                if !entries.isEmpty {
                    ForEach(entries) { entry in
                        preview(entry)
                    }
                    Section {
                        Button("Convert to Counterweights") { confirmation = .convert(entries) }
                            .disabled(session.isSessionActive || !entries.allSatisfy(\.canConvert))
                    } footer: {
                        Text("GymBro will save your workout history and targets on this iPhone first. You can undo here until the converted weights or targets change.")
                    }
                }
            case .failure(let error):
                Text(error.localizedDescription).foregroundStyle(.red)
            }
        }
        .navigationTitle("Assisted Exercises")
        .navigationBarTitleDisplayMode(.inline)
        .alert(item: $confirmation) { action in
            let undo = if case .undo = action { true } else { false }
            return Alert(
                title: Text(action.id),
                message: Text(undo
                    ? "This restores the original weights and turns off counterweight assistance."
                    : "Only continue if all previewed values use the old 60 kg formula. This changes every listed set and target and enables counterweight assistance."),
                primaryButton: .destructive(Text(undo ? "Restore" : "Convert")) { perform(action) },
                secondaryButton: .cancel()
            )
        }
        .alert("Couldn’t change weights", isPresented: Binding(
            get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
    }

    private func preview(_ entry: AssistanceMigration.Entry) -> some View {
        let counts = entry.weights.values.reduce(into: [Double: Int]()) { $0[$1, default: 0] += 1 }
        return Section {
            ForEach(counts.keys.sorted(), id: \.self) { weight in
                change("\(counts[weight] ?? 0) ×", weight)
            }
            if let target = entry.target { change("Default target", target) }
            ForEach(entry.profiles) { profile in
                if let target = profile.target { change(profile.gym, target) }
                if let previous = profile.previous { change("\(profile.gym) · previous", previous) }
            }
            if !entry.canConvert {
                Text(AssistanceMigration.Failure.invalid.localizedDescription).foregroundStyle(.red)
            }
        } header: {
            Text("\(entry.name) · \(entry.weights.count) weighted sets")
        }
    }

    private func change(_ title: String, _ old: Double) -> some View {
        LabeledContent(title) {
            Text("\(old.formatted()) → \((60 - old).formatted()) kg").monospacedDigit()
        }
    }

    private func convertedSection(_ id: UUID) -> some View {
        let url = migration.file(for: id)
        return Section("Converted") {
            ForEach(exercises.filter { $0.assistanceMigrationID == id }) { exercise in
                Label(exercise.name, systemImage: "checkmark.circle.fill")
                if !exercise.isAssisted {
                    Text("Assistance is turned off. Re-enable it in the exercise settings.").foregroundStyle(.orange)
                }
            }
            if FileManager.default.fileExists(atPath: url.path) {
                ShareLink(item: url) { Label("Share Original Backup", systemImage: "square.and.arrow.up") }
                Button("Undo Conversion", role: .destructive) { confirmation = .undo(id) }
                    .disabled(session.isSessionActive)
            } else {
                Text("Undo requires the original backup on the iPhone used for conversion.")
            }
        }
    }

    private func perform(_ action: Action) {
        guard !session.isSessionActive else { return }
        do {
            switch action {
            case .convert(let entries): try migration.convert(entries, in: context)
            case .undo(let id): try migration.undo(id, in: context)
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
