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
    @Environment(SessionManager.self) private var sessionManager
    @Query(sort: \GymLocation.sortOrder) private var locations: [GymLocation]

    @Bindable var split: Split

    @State private var isPresentingExercisePicker = false
    @State private var isWorkoutActive = false
    @State private var workoutStarted = false
    @State private var showLocationPicker = false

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

                                if let target = exercise.targetString {
                                    Text(target)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }

                            Spacer()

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
                    Button {
                        startWorkout()
                    } label: {
                        HStack {
                            Spacer()
                            Label("Start Workout", systemImage: "play.fill")
                                .font(.system(.title3, design: .rounded, weight: .bold))
                            Spacer()
                        }
                        .foregroundStyle(.white)
                        .frame(minHeight: Theme.TouchTarget.comfortable)
                        .listRowBackground(
                        LinearGradient(colors: [.blue, .blue.opacity(0.8)], startPoint: .leading, endPoint: .trailing)
                    )
                    }
                    .sensoryFeedback(.impact(weight: .heavy), trigger: workoutStarted)
                    .listRowBackground(
                        LinearGradient(colors: [.blue, .blue.opacity(0.8)], startPoint: .leading, endPoint: .trailing)
                    )
                }
            }
        }
        .navigationTitle(split.name)
        .fullScreenCover(isPresented: $isWorkoutActive) {
            NavigationStack {
                ActiveSessionView(sessionManager: sessionManager)
            }
        }
        .toolbar {
            EditButton()
        }
        .sheet(isPresented: $isPresentingExercisePicker) {
            ExercisePickerView(split: split)
        }
        .sheet(isPresented: $showLocationPicker) {
            LocationPickerSheet(locations: locations) { location in
                workoutStarted.toggle()
                sessionManager.startSession(for: split, location: location, context: modelContext)
                isWorkoutActive = true
            }
        }
        .onDisappear {
            do {
                try modelContext.save()
            } catch {
                logger.error("Failed to save split changes: \(error.localizedDescription)")
            }
        }
    }

    private func startWorkout() {
        switch locations.count {
        case 0:
            workoutStarted.toggle()
            sessionManager.startSession(for: split, context: modelContext)
            isWorkoutActive = true
        case 1:
            workoutStarted.toggle()
            sessionManager.startSession(for: split, location: locations[0], context: modelContext)
            isWorkoutActive = true
        default:
            showLocationPicker = true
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

struct LocationPickerSheet: View {
    let locations: [GymLocation]
    let onSelect: (GymLocation) -> Void
    @Environment(\.dismiss) var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(locations) { location in
                        Button {
                            dismiss()
                            onSelect(location)
                        } label: {
                            HStack {
                                Label(location.name, systemImage: "building.2")
                                    .font(.headline)
                                    .foregroundStyle(.primary)
                                Spacer()
                            }
                            .padding(.vertical, Theme.Spacing.xs)
                            .frame(minHeight: Theme.TouchTarget.minimum)
                        }
                    }
                } header: {
                    Text("Select your gym location")
                }
            }
            .navigationTitle("Location")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                    }
                }
            }
        }
        .presentationDetents([.medium])
    }
}

struct ExercisePickerView: View {
    @Environment(\.dismiss) var dismiss
    @Query(sort: \Exercise.name) var allExercises: [Exercise]
    var split: Split

    var body: some View {
        NavigationStack {
            List {
                ForEach(allExercises) { exercise in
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
