//
//  SplitListView.swift
//  gym-bro
//
//  Created by Moritz Goessl on 08.01.26.
//

import SwiftData
import SwiftUI

struct SplitListView: View {
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \Split.name) private var splits: [Split]

    @Environment(SessionManager.self) private var manager
    @Query(sort: \WorkoutSession.startTime, order: .reverse) private var history: [WorkoutSession]
    @State private var presenting = false
    @State private var cannotResume = false
    @State private var closing: WorkoutSession?
    @State private var isPresentingAddAlert = false
    @State private var newSplitName = ""

    var body: some View {
        NavigationStack {
            Group {
                if splits.isEmpty && !history.contains(where: { $0.endTime == nil }) {
                    emptyStateView
                } else {
                    splitList
                }
            }
            .navigationTitle("Splits")
            .fullScreenCover(isPresented: $presenting) { WorkoutCover() }
            .alert("Plan unavailable", isPresented: $cannotResume) {
                Button("OK") {}
            } message: { Text("Wait for iCloud to sync the split and exercises, or finish at the last saved set.") }
            .confirmationDialog("Finish at the last saved set?", isPresented: Binding(
                get: { closing != nil }, set: { if !$0 { closing = nil } }
            ), titleVisibility: .visible, presenting: closing) { session in
                Button("Finish workout") { manager.closeInterrupted(session, context: modelContext) }
            }
            .toolbar {
                Button("Add", systemImage: "plus") {
                    isPresentingAddAlert = true
                }
            }
            .alert("Create a new split", isPresented: $isPresentingAddAlert) {
                TextField("Name", text: $newSplitName)
                Button("Add") {
                    let newSplit = Split(name: newSplitName)
                    modelContext.insert(newSplit)
                    newSplitName = ""
                }
                Button("Cancel", role: .cancel) {
                    newSplitName = ""
                }
            }
        }
    }

    private var emptyStateView: some View {
        VStack(spacing: Theme.Spacing.xl) {
            Image(systemName: "list.bullet.clipboard")
                .font(.system(size: 70))
                .foregroundStyle(.tertiary)

            Text("No Splits Yet")
                .font(.system(.title2, design: .rounded, weight: .semibold))

            Text("Create a split to organize your workouts")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .padding()
    }

    private var splitList: some View {
        List {
            let open = history.filter { $0.endTime == nil && $0.id != manager.activeSession?.id }
            if !open.isEmpty {
                Section("Unfinished") {
                    ForEach(open) { session in
                        VStack(alignment: .leading, spacing: 8) {
                            Text(session.displaySplitName).font(.headline)
                            Text("\(session.startTime.formatted(date: .abbreviated, time: .shortened)) · \(session.sets?.count ?? 0) \(session.sets?.count == 1 ? "set" : "sets")")
                                .font(.caption).foregroundStyle(.secondary)
                            HStack {
                                Button("Resume") {
                                    if manager.resume(session, context: modelContext) { presenting = true }
                                    else { cannotResume = true }
                                }.buttonStyle(.borderedProminent)
                                Button("Finish at last set") { closing = session }.buttonStyle(.bordered)
                            }
                        }
                    }
                }
            }
            if let next = TrainingHistory.suggestedSplit(splits, history: history) {
                Section { WorkoutStartControls(split: next, quick: true) }
            }
            Section("All splits") {
                ForEach(splits) { split in
                    NavigationLink {
                        SplitDetailView(split: split)
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                                Text(split.name)
                                    .font(.headline)

                                if let last = history.first(where: { $0.splitId == split.id && $0.endTime != nil }) {
                                    Text("Last trained \(last.startTime.formatted(.relative(presentation: .named)))")
                                        .font(.subheadline).foregroundStyle(.secondary)
                                } else {
                                    Text(split.orderedExercises.isEmpty ? "No exercises" : "Not trained yet")
                                        .font(.subheadline).foregroundStyle(.tertiary)
                                }
                            }

                            Spacer()

                            let count = split.orderedExercises.count
                            if count > 0 {
                                Text("\(count)")
                                    .font(.system(.subheadline, design: .rounded, weight: .semibold))
                                    .foregroundStyle(.blue)
                                    .padding(.horizontal, Theme.Spacing.sm)
                                    .padding(.vertical, Theme.Spacing.xs)
                                    .background(.blue.opacity(0.12), in: Capsule())
                            }
                        }
                        .padding(.vertical, Theme.Spacing.xs)
                    }
                    .accessibilityIdentifier("split_\(split.name)")
                    .deleteDisabled(history.contains { $0.splitId == split.id && $0.endTime == nil })
                }
                .onDelete(perform: deleteSplit)
            }
        }
    }

    private func deleteSplit(offsets: IndexSet) {
        for index in offsets {
            guard !history.contains(where: { $0.splitId == splits[index].id && $0.endTime == nil }) else { continue }
            modelContext.delete(splits[index])
        }
    }
}

#Preview(traits: .sampleData) {
    SplitListView()
}
