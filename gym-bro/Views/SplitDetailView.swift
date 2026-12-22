//
//  SplitDetailView.swift
//  gym-bro
//
//  Created by Moritz Goessl on 08.01.26.
//

import SwiftData
import SwiftUI
import os

private let logger = Logger(subsystem: "com.gym-bro", category: "SplitDetailView")

struct SplitDetailView: View {
    @Environment(\.modelContext) private var modelContext
    @Bindable var split: Split

    @State private var isPresentingExercisePicker = false

    var body: some View {
        List {
            Section("Exercises") {
                let exercises = split.orderedExercises
                if !exercises.isEmpty {
                    ForEach(exercises) { exercise in
                        HStack {
                            VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                                Text(exercise.name)
                                    .font(.headline)

                                let alternatives = (exercise.category?.exercises ?? []).filter {
                                    $0.archivedAt == nil && !split.containsExercise($0)
                                }.map(\.name).sorted()
                                if !alternatives.isEmpty {
                                    Text("Or \(alternatives.joined(separator: ", "))")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                if let target = exercise.targetString {
                                    Text(target)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }

                            Spacer()

                            Menu {
                                ForEach(ExercisePriority.allCases, id: \.self) { priority in
                                    Button {
                                        split.setPriority(priority, for: exercise)
                                        persist()
                                    } label: {
                                        if split.priority(of: exercise) == priority {
                                            Label(priority.rawValue, systemImage: "checkmark")
                                        } else { Text(priority.rawValue) }
                                    }
                                }
                            } label: {
                                Image(systemName: split.priority(of: exercise) == .key ? "star.fill" :
                                      split.priority(of: exercise) == .optional ? "clock.badge.questionmark" : "star")
                                    .frame(width: 40, height: 44)
                            }
                            .accessibilityLabel("Priority for \(exercise.name): \(split.priority(of: exercise).rawValue)")
                            if let category = exercise.category {
                                Text(category.name)
                                    .font(.caption)
                                    .foregroundStyle(.blue)
                                    .padding(.horizontal, Theme.Spacing.sm)
                                    .padding(.vertical, Theme.Spacing.xs)
                                    .background(.blue.opacity(0.12), in: Capsule())
                            }
                        }
                        .padding(.vertical, Theme.Spacing.xs)
                    }
                    .onDelete(perform: removeExerciseFromSplit)
                    .onMove(perform: moveExercise)
                } else {
                    Text("No exercises yet")
                        .foregroundStyle(.secondary)
                }
            }

            Section {
                Button {
                    isPresentingExercisePicker = true
                } label: {
                    Label("Add Exercise", systemImage: "plus.circle.fill")
                        .font(.headline)
                        .foregroundStyle(.blue)
                }
            }

            if !split.orderedExercises.isEmpty {
                Section {
                    WorkoutStartControls(split: split)
                } footer: {
                    Text("Tap a star to choose which exercises to keep when time is short. Exercises in the same category can be swapped during a workout.")
                }
            }
        }
        .navigationTitle(split.name)
        .toolbar {
            EditButton()
        }
        .sheet(isPresented: $isPresentingExercisePicker) {
            ExercisePickerView(split: split)
        }
        .onDisappear {
            do {
                try modelContext.save()
            } catch {
                logger.error("Failed to save split changes: \(error.localizedDescription)")
            }
        }
    }

    private func removeExerciseFromSplit(offsets: IndexSet) {
        // Offsets index into the list the user sees, i.e. `orderedExercises`.
        let ordered = split.orderedExercises
        for index in offsets where ordered.indices.contains(index) {
            split.removeExercise(ordered[index])
        }
        persist()
    }

    private func moveExercise(from source: IndexSet, to destination: Int) {
        // Reorder a local copy and persist the result as the explicit order.
        // The relationship array is never reordered: SwiftData does not preserve
        // its order, so a sync merge would undo the move a moment later.
        var ordered = split.orderedExercises
        ordered.move(fromOffsets: source, toOffset: destination)
        split.reorderExercises(ordered)
        persist()
    }

    private func persist() {
        do {
            try modelContext.save()
        } catch {
            logger.error("Failed to save split changes: \(error.localizedDescription)")
        }
    }
}

struct ExercisePickerView: View {
    @Environment(\.dismiss) var dismiss
    @Query(sort: \Exercise.name) var allExercises: [Exercise]
    var split: Split

    var body: some View {
        NavigationStack {
            List {
                ForEach(allExercises.filter { $0.archivedAt == nil }) { exercise in
                    HStack {
                        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                            Text(exercise.name)
                                .font(.headline)

                            if let target = exercise.targetString {
                                Text(target)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }

                        Spacer()

                        if split.containsExercise(exercise) {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                                .font(.title2)
                        } else {
                            Image(systemName: "circle")
                                .foregroundStyle(.tertiary)
                                .font(.title2)
                        }
                    }
                    .frame(minHeight: Theme.TouchTarget.minimum)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        withAnimation(.spring(response: 0.2)) {
                            toggleExercise(exercise)
                        }
                    }
                }
            }
            .navigationTitle("Select exercises")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
        }
    }

    func toggleExercise(_ exercise: Exercise) {
        // Both paths keep `split.exerciseOrder` in sync; newly selected exercises
        // land at the end of the planned order, in selection order.
        if split.containsExercise(exercise) {
            split.removeExercise(exercise)
        } else {
            split.addExercise(exercise)
        }
    }
}

#Preview(traits: .sampleData) {
    @Previewable @Query(sort: \Split.name) var splits: [Split]
    SplitDetailView(split: splits[0])
}
