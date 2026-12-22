import SwiftUI
import SwiftData

struct WorkoutStartControls: View {
    @Environment(\.modelContext) private var context
    @Environment(SessionManager.self) private var manager
    @Environment(Settings.self) private var settings
    @Query(sort: \WorkoutSession.startTime, order: .reverse) private var history: [WorkoutSession]
    @Query(sort: \GymLocation.sortOrder) private var locations: [GymLocation]
    let split: Split
    var quick = false
    @State private var planning = false
    @State private var presenting = false
    @State private var chosenPlan: TrainingPlan?
    @State private var location: GymLocation?

    private var preferredGym: GymLocation? {
        let last = TrainingHistory.completed(history).first?.gymLocationId
        return locations.first { $0.id == last } ?? locations.first
    }

    var body: some View {
        let gap = TrainingHistory.gap(history)
        let suggestReturn = (gap ?? 0) >= 14
        VStack(alignment: .leading, spacing: 12) {
            if quick {
                let plan = TrainingPlan(split: split, history: history, defaultRest: settings.defaultRestTimerDuration)
                let increases = plan.exercises.filter { ProgressionEngine.evaluate(exercise: $0, at: preferredGym)?.suggestsIncrease == true }.count
                HStack {
                    Label("Today", systemImage: "calendar").font(.subheadline.bold()).foregroundStyle(.blue)
                    Spacer()
                    if let gym = preferredGym {
                        Text(gym.name).lineLimit(1).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Text(split.name).font(.system(.title, design: .rounded, weight: .bold))
                    .accessibilityIdentifier("suggestedSplit")
                if let previous = history.first(where: { $0.splitId == split.id && $0.endTime != nil }) {
                    Text("Last trained \(previous.startTime.formatted(.relative(presentation: .named)))")
                        .foregroundStyle(.secondary).font(.subheadline)
                }
                HStack(spacing: 12) {
                    Label("~\(Int((plan.seconds / 60).rounded())) min", systemImage: "clock")
                    if suggestReturn {
                        Text("\(gap ?? 0) days off")
                    } else if increases > 0 {
                        Text("\(increases) ready to progress")
                    }
                }
                .font(.subheadline).foregroundStyle(.secondary)
            }
            HStack(spacing: 10) {
                Button {
                    if suggestReturn || (!quick && locations.count > 1) {
                        planning = true
                    } else {
                        launch(plan: nil, at: preferredGym)
                    }
                } label: {
                    Label(suggestReturn ? "Review comeback" : "Start Workout", systemImage: "play.fill")
                        .font(.headline).frame(maxWidth: .infinity, minHeight: 34)
                }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier(quick ? "startSuggested" : "startSplit")
                Button {
                    planning = true
                } label: {
                    Label("Plan", systemImage: "slider.horizontal.3").frame(minHeight: 34)
                }
                .buttonStyle(.bordered)
                .accessibilityIdentifier(quick ? "planSuggested" : "planSplit")
            }
        }
        .padding(.vertical, 6)
        .sheet(isPresented: $planning, onDismiss: {
            if let plan = chosenPlan {
                launch(plan: plan, at: location)
                chosenPlan = nil
            }
        }) {
            PlanWorkoutView(split: split, history: history, locations: locations,
                            gym: preferredGym, gap: gap) { plan, gym in
                chosenPlan = plan
                location = gym
                planning = false
            }
        }
        .fullScreenCover(isPresented: $presenting) { WorkoutCover() }
    }

    private func launch(plan: TrainingPlan?, at gym: GymLocation?) {
        manager.startSession(for: split, location: gym, context: context, plan: plan, quickStart: quick)
        presenting = true
    }
}

private struct PlanWorkoutView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(Settings.self) private var settings
    let split: Split
    let history: [WorkoutSession]
    let locations: [GymLocation]
    let gap: Int?
    let start: (TrainingPlan, GymLocation?) -> Void

    @State private var gym: GymLocation?
    @State private var limited = false
    @State private var deadline = Date.now.addingTimeInterval(3600)
    @State private var comeback: Bool
    @State private var fewerSets = false

    init(split: Split, history: [WorkoutSession], locations: [GymLocation], gym: GymLocation?,
         gap: Int?, start: @escaping (TrainingPlan, GymLocation?) -> Void) {
        self.split = split
        self.history = history
        self.locations = locations
        self.gap = gap
        self.start = start
        _gym = State(initialValue: gym)
        _comeback = State(initialValue: (gap ?? 0) >= 14)
    }

    var body: some View {
        let plan = TrainingPlan(split: split, history: history, finishBy: limited ? deadline : nil,
                                isReturn: comeback, fewerSets: fewerSets, defaultRest: settings.defaultRestTimerDuration)
        NavigationStack {
            Form {
                Section {
                    if !locations.isEmpty {
                        Picker("Gym", selection: $gym) {
                            ForEach(locations) { place in Text(place.name).tag(Optional(place)) }
                        }
                    }
                    Toggle("Finish by", isOn: $limited)
                    if limited {
                        DatePicker("Leave at", selection: $deadline, in: Date.now..., displayedComponents: [.date, .hourAndMinute])
                    }
                }
                Section {
                    Toggle("Comeback workout", isOn: $comeback)
                    if comeback { Toggle("One fewer set per exercise", isOn: $fewerSets) }
                } footer: {
                    if comeback {
                        Text("Aim for 90% of your last comparable reps. Weight increases are paused for this workout. Your normal targets stay unchanged.")
                    } else if let gap, gap >= 14 {
                        Text("You last trained \(gap) days ago.")
                    }
                }
                Section {
                    ForEach(Array(plan.exercises.enumerated()), id: \.element.id) { i, exercise in
                        HStack {
                            VStack(alignment: .leading) {
                                Text(exercise.name)
                                if split.priority(of: exercise) != .normal {
                                    Text(split.priority(of: exercise).rawValue).foregroundStyle(.secondary).font(.caption)
                                }
                            }
                            Spacer()
                            if plan.counts[i] == 0 {
                                Text("Optional").foregroundStyle(.secondary)
                            } else if exercise.hasTarget {
                                Text("\(plan.counts[i]) sets").monospacedDigit()
                            }
                        }
                    }
                } header: {
                    Text("Today · ~\(Int(ceil(plan.seconds / 60))) min")
                } footer: {
                    if plan.overBudget {
                        Text("The shortest plan still runs past your deadline. Adjust priorities in the split or allow more time.").foregroundStyle(.orange)
                    } else {
                        Text("Set priorities in the split. Optional exercises stay available if you finish early.")
                    }
                }
            }
            .navigationTitle(split.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Start") { start(plan, gym) }.disabled(limited && deadline <= Date.now)
                }
            }
        }
    }
}

struct WorkoutCover: View {
    @Environment(SessionManager.self) private var manager
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        if let finished = manager.finishedSession {
            VStack(spacing: 18) {
                Image(systemName: "checkmark.circle.fill").font(.system(size: 60)).foregroundStyle(.green)
                Text("Workout complete").font(.title.bold())
                let elapsed = (finished.endTime ?? .now).timeIntervalSince(finished.startTime)
                Text("\(finished.displaySplitName) · \(finished.sets?.count ?? 0) sets · \(Int(elapsed / 60)) min")
                if finished.cardsReviewed > 0 {
                    Label("\(finished.cardsReviewed) flashcards reviewed", systemImage: "rectangle.stack.fill")
                }
                Button("Done") { dismiss() }.buttonStyle(.borderedProminent).controlSize(.large)
            }.padding()
        } else {
            NavigationStack { ActiveSessionView(sessionManager: manager) }
        }
    }
}
