import SwiftUI

/// Chores that ship with the app. Parents can hide any of them in Settings and add their own.
enum BuiltInChores {
    static let groups: [(name: String, chores: [String])] = [
        ("Bedroom", ["Make your bed", "Clean your room", "Put away clean laundry", "Put dirty clothes in the hamper"]),
        ("Kitchen", ["Unload the dishwasher", "Load the dishwasher", "Clear and wipe the table",
                     "Wipe the kitchen counters", "Help make dinner"]),
        ("House", ["Take out the trash", "Take out recycling", "Vacuum a room", "Sweep the floor",
                   "Clean the bathroom sink and mirror", "Pick up the living room", "Fold a load of laundry"]),
        ("Outside", ["Bring in the trash cans", "Rake leaves / pull weeds", "Shovel snow"]),
        ("School and self", ["Homework done", "Read for 20 minutes", "Practice an instrument",
                             "Pack your backpack for tomorrow", "Brush teeth and get ready for bed"]),
        ("Pets and family", ["Feed the pet", "Help with the baby"]),
    ]

    static var all: [String] { groups.flatMap(\.chores) }
}

extension Settings {
    /// The family's own chores that aren't already built in (case-insensitive).
    var customChores: [String] {
        let builtIn = Set(BuiltInChores.all.map { $0.lowercased() })
        return (standardChores ?? []).filter { !builtIn.contains($0.lowercased()) }
    }

    func isHidden(_ chore: String) -> Bool {
        (hiddenChores ?? []).contains { $0.caseInsensitiveCompare(chore) == .orderedSame }
    }

    /// Built-in plus custom chores, minus hidden ones: what the "Add chore" menu offers.
    var choresToPick: [String] {
        (BuiltInChores.all + customChores).filter { !isHidden($0) }
    }

    mutating func setHidden(_ chore: String, _ hidden: Bool) {
        var h = (hiddenChores ?? []).filter { $0.caseInsensitiveCompare(chore) != .orderedSame }
        if hidden { h.append(chore) }
        hiddenChores = h
    }
}

/// Settings → Chore list: show or hide each chore in the "Add chore" menu, and add or delete the family's own.
struct ChoreListSettingsView: View {
    @Binding var settings: Settings
    @State private var newChore = ""

    var body: some View {
        Form {
            Section {
                ForEach(settings.customChores, id: \.self) { chore in
                    Toggle(chore, isOn: shown(chore))
                }
                .onDelete { offsets in
                    let gone = offsets.map { settings.customChores[$0] }
                    settings.standardChores = (settings.standardChores ?? []).filter { !gone.contains($0) }
                    for g in gone { settings.setHidden(g, false) }
                }
                TextField("New chore (e.g. Water the plants)", text: $newChore)
                    .submitLabel(.done)
                    .onSubmit(add)
                Button("Add to list", action: add)
                    .disabled(newChore.trimmingCharacters(in: .whitespaces).isEmpty)
            } header: {
                Text("Your chores")
            } footer: {
                Text("Swipe left to delete one of your chores. Built-in chores below can be hidden but not deleted.")
            }

            ForEach(BuiltInChores.groups, id: \.name) { group in
                Section(group.name) {
                    ForEach(group.chores, id: \.self) { chore in
                        Toggle(chore, isOn: shown(chore))
                    }
                }
            }
        }
        .navigationTitle("Chore list")
        .safeAreaInset(edge: .bottom) {
            Text("Switched-off chores are hidden from the Add chore menu. Tap Save settings when done.")
                .font(.footnote).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity).padding(8).background(.bar)
        }
    }

    private func shown(_ chore: String) -> Binding<Bool> {
        Binding(get: { !settings.isHidden(chore) }, set: { settings.setHidden(chore, !$0) })
    }

    private func add() {
        let t = newChore.trimmingCharacters(in: .whitespaces)
        newChore = ""
        guard !t.isEmpty else { return }
        // Adding a chore that already exists (built in or custom) just shows it again.
        let exists = (BuiltInChores.all + settings.customChores).contains { $0.caseInsensitiveCompare(t) == .orderedSame }
        if !exists { settings.standardChores = (settings.standardChores ?? []) + [t] }
        settings.setHidden(t, false)
    }
}
