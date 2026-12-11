import SwiftUI

// Parent → Routines → Chore chart: every routine chore down the side in Morning, After school, and
// Evening sections, one column per kid. Tick a box to give that kid the chore. A chore nobody has
// stands out in orange. Ticks are a draft until Save, which sends every change in one call.

/// One chore chart change for a shared chore: who it takes turns between.
struct SharedRotation: Hashable {
    let id: String
    let kidIds: [String]
}

/// The chart as data: built from /api/family, edited as a draft, and turned into the changes to save.
struct ChoreChart: Equatable {
    struct Row: Identifiable, Equatable {
        var slot: String
        var title: String
        var sharedId: String?          // a shared chore that takes turns weekly
        var kids: Set<String>          // kid ids ticked
        var dayTypes: [String]         // which days it runs (all of them for most chores)

        var key: String { ChoreChart.key(slot, title) }
        var id: String { sharedId.map { "s:\($0)" } ?? key }
        var isShared: Bool { sharedId != nil }
    }

    var rows: [Row] = []

    static func key(_ slot: String, _ title: String) -> String {
        "\(slot)|\(title.trimmingCharacters(in: .whitespaces).lowercased())"
    }

    /// The chart as the server has it, plus each kid's chore rows (to remove them and copy their settings).
    static func build(_ family: FamilyResponse) -> (chart: ChoreChart, chores: [String: [ChoreDTO]]) {
        var rows: [String: Row] = [:]
        var order: [String] = []
        var chores: [String: [ChoreDTO]] = [:]

        func ensure(_ slot: String, _ title: String) -> String {
            let k = key(slot, title)
            if rows[k] == nil {
                rows[k] = Row(slot: slot, title: title.trimmingCharacters(in: .whitespaces), sharedId: nil, kids: [], dayTypes: [])
                order.append(k)
            }
            return k
        }

        for kid in family.kids {
            for c in kid.routineChores ?? [] {
                guard let slot = c.slot, Routine.slots.contains(slot) else { continue }
                let k = ensure(slot, c.title)
                rows[k]?.kids.insert(kid.id)
                let had = rows[k]?.dayTypes ?? []
                let days = c.dayTypes ?? Routine.dayTypes
                rows[k]?.dayTypes = Routine.dayTypes.filter { had.contains($0) || days.contains($0) }
                chores["\(kid.id)|\(k)", default: []].append(c)
            }
        }
        for r in family.settings.choreRows ?? [] where Routine.slots.contains(r.slot) {
            let k = ensure(r.slot, r.title)
            if rows[k]?.kids.isEmpty == true { rows[k]?.dayTypes = Routine.dayTypes }
        }
        var all = order.compactMap { rows[$0] }
        for s in family.routines?.shared ?? [] where Routine.slots.contains(s.slot) {
            all.append(Row(slot: s.slot, title: s.title, sharedId: s.id, kids: Set(s.kidIds), dayTypes: s.dayTypes))
        }
        all.sort { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
        return (ChoreChart(rows: all), chores)
    }

    func rows(_ slot: String) -> [Row] { rows.filter { $0.slot == slot } }

    /// Rows nobody has.
    var unassigned: [Row] { rows.filter { $0.kids.isEmpty } }

    /// The chart's own rows (not shared chores), kept on the server so an empty one still shows.
    var keptRows: [ChoreRowDTO] { rows.filter { !$0.isShared }.map { ChoreRowDTO(title: $0.title, slot: $0.slot) } }

    mutating func toggle(_ rowId: String, kid: String) {
        guard let i = rows.firstIndex(where: { $0.id == rowId }) else { return }
        if rows[i].kids.contains(kid) { rows[i].kids.remove(kid) } else { rows[i].kids.insert(kid) }
    }

    /// Adds an empty row. false when that chore is already in the section.
    mutating func addRow(slot: String, title: String) -> Bool {
        let t = title.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty, !rows.contains(where: { !$0.isShared && $0.key == ChoreChart.key(slot, t) }) else { return false }
        rows.append(Row(slot: slot, title: t, sharedId: nil, kids: [], dayTypes: Routine.dayTypes))
        rows.sort { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
        return true
    }

    mutating func deleteRow(_ rowId: String) { rows.removeAll { $0.id == rowId && !$0.isShared } }

    struct Changes {
        var add: [[String: Any]] = []
        var remove: [String] = []
        var shared: [SharedRotation] = []
        var isEmpty: Bool { add.isEmpty && remove.isEmpty && shared.isEmpty }
    }

    /// What it takes to go from `base` to this draft. A new tick copies how another kid's same chore
    /// is set up (checked by, carries forward, days); a brand-new chore is self-check, every day.
    func changes(from base: ChoreChart, chores: [String: [ChoreDTO]], kidOrder: [String]) -> Changes {
        var out = Changes()
        let before = Dictionary(base.rows.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        for row in rows {
            let was = before[row.id]?.kids ?? []
            if let sid = row.sharedId {
                if row.kids != was { out.shared.append(.init(id: sid, kidIds: kidOrder.filter { row.kids.contains($0) })) }
                continue
            }
            let template = kidOrder.lazy.compactMap { chores["\($0)|\(row.key)"]?.first }.first
            for kid in kidOrder where row.kids.contains(kid) && !was.contains(kid) {
                out.add.append(["kidId": kid, "title": row.title, "slot": row.slot,
                                "approval": template?.approval ?? "self", "carry": template?.carry ?? true,
                                "dayTypes": template?.dayTypes ?? Routine.dayTypes])
            }
            for kid in was where !row.kids.contains(kid) {
                out.remove += (chores["\(kid)|\(row.key)"] ?? []).map(\.id)
            }
        }
        // Rows deleted from the chart: take the chore off every kid who had it.
        let now = Set(rows.map(\.id))
        for row in base.rows where !row.isShared && !now.contains(row.id) {
            for kid in row.kids { out.remove += (chores["\(kid)|\(row.key)"] ?? []).map(\.id) }
        }
        return out
    }
}

private struct SlotPick: Identifiable { let slot: String; var id: String { slot } }

struct ChoreChartView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var base = ChoreChart()
    @State private var chores: [String: [ChoreDTO]] = [:]
    @State private var draft = ChoreChart()
    @State private var loaded = false
    @State private var adding: SlotPick?
    @State private var notice: String?

    private static let column: CGFloat = 54

    private var kids: [KidView] { model.family?.kids ?? [] }
    private var kidOrder: [String] { kids.map(\.id) }
    private var changes: ChoreChart.Changes { draft.changes(from: base, chores: chores, kidOrder: kidOrder) }
    private var dirty: Bool { draft != base }

    var body: some View {
        List {
            summary
            ForEach(Routine.slots, id: \.self) { slot in
                Section {
                    ForEach(draft.rows(slot)) { row in
                        ChoreChartRow(row: row, kids: kids, column: Self.column) { kid in tap(row, kid: kid) }
                            .deleteDisabled(row.isShared)
                    }
                    .onDelete { offsets in
                        let ids = offsets.map { draft.rows(slot)[$0].id }
                        for id in ids { draft.deleteRow(id) }
                    }
                    Button {
                        adding = SlotPick(slot: slot)
                    } label: {
                        Label("Add a chore", systemImage: "plus")
                    }
                } header: {
                    header(slot)
                } footer: {
                    if let note = routineOffNote(slot) { Text(note) }
                }
            }
        }
        .navigationTitle("Chore chart")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(dirty)
        .toolbar {
            if dirty {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Discard") { draft = base }
                }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button {
                    Task { await save() }
                } label: {
                    if model.busy { ProgressView() } else { Text("Save").bold() }
                }
                .disabled(!dirty || model.busy)
            }
        }
        .refreshable {
            guard !dirty else { return }
            await model.refresh()
            load()
        }
        .onAppear { if !loaded { load() } }
        .sheet(item: $adding) { pick in
            AddChartChoreSheet(slot: pick.slot, taken: Set(draft.rows(pick.slot).map { $0.title.lowercased() })) { title in
                if !draft.addRow(slot: pick.slot, title: title) { notice = "\(title) is already in \(Routine.slotTitle(pick.slot))." }
            }
        }
        .alert("Chore chart", isPresented: Binding(get: { notice != nil }, set: { if !$0 { notice = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(notice ?? "")
        }
    }

    // MARK: Parts

    @ViewBuilder private var summary: some View {
        let empty = draft.unassigned
        Section {
            if draft.rows.isEmpty {
                Label("No routine chores yet. Add one to a section below.", systemImage: "list.bullet.rectangle")
                    .foregroundStyle(.secondary)
            } else if empty.isEmpty {
                Label("All \(draft.rows.count) chores have someone.", systemImage: "checkmark.seal.fill")
                    .foregroundStyle(.green)
            } else {
                Label(empty.count == 1 ? "1 chore has nobody: \(empty[0].title)."
                                       : "\(empty.count) chores have nobody: \(empty.map(\.title).joined(separator: ", ")).",
                      systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
            }
            if dirty {
                let c = changes
                Text(pendingText(c)).font(.footnote).foregroundStyle(.blue)
            }
        } footer: {
            Text("Tick a box to give that kid the chore. Nothing changes until you tap Save. A new tick copies how another kid's same chore is checked; a brand-new chore starts as self-check, every day. Swipe left to take a chore off the chart.")
        }
    }

    private func header(_ slot: String) -> some View {
        HStack(spacing: 0) {
            Text(Routine.slotTitle(slot))
            Spacer(minLength: 4)
            ForEach(kids) { k in
                Text(k.kid.name)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .frame(width: Self.column)
            }
        }
        .textCase(nil)
    }

    /// Kids with that routine off on every day type don't see its chores, ticked or not.
    private func routineOffNote(_ slot: String) -> String? {
        let off = kids.filter { k in
            guard let r = k.routines else { return false }   // older server: unknown
            return !r.contains { $0.slot == slot && $0.enabled }
        }.map(\.kid.name)
        guard !off.isEmpty else { return nil }
        let names = ListFormatter.localizedString(byJoining: off)
        let routine = Routine.slotTitle(slot).lowercased()
        return off.count == 1
            ? "\(names) has no \(routine) routine turned on, so these chores won't show on \(names)'s devices yet."
            : "\(names) have no \(routine) routine turned on, so these chores won't show on their devices yet."
    }

    private func pendingText(_ c: ChoreChart.Changes) -> String {
        var parts: [String] = []
        if !c.add.isEmpty { parts.append("\(c.add.count) to add") }
        if !c.remove.isEmpty { parts.append("\(c.remove.count) to take off") }
        if !c.shared.isEmpty { parts.append("\(c.shared.count) shared \(c.shared.count == 1 ? "chore" : "chores") changed") }
        return parts.isEmpty ? "Chart rows changed. Tap Save to keep them." : "Not saved yet: \(parts.joined(separator: ", "))."
    }

    // MARK: Actions

    private func tap(_ row: ChoreChart.Row, kid: String) {
        if row.isShared && row.kids == [kid] {
            notice = "\(row.title) takes turns between kids, so it needs at least one. To stop it, delete it in Shared chores."
            return
        }
        draft.toggle(row.id, kid: kid)
    }

    private func load() {
        guard let family = model.family else { return }
        let built = ChoreChart.build(family)
        base = built.chart
        chores = built.chores
        draft = built.chart
        loaded = true
        // Keep every row the chart shows on the server, so a chore that later loses its last kid
        // (taken off in a kid's own routine page) still shows here, in orange.
        let saved = Set((family.settings.choreRows ?? []).map { ChoreChart.key($0.slot, $0.title) })
        let rows = base.keptRows
        if family.settings.choreRows != nil, rows.contains(where: { !saved.contains(ChoreChart.key($0.slot, $0.title)) }) {
            Task { await model.keepChoreRows(rows) }
        }
    }

    private func save() async {
        let c = changes
        if await model.saveChoreChart(add: c.add, remove: c.remove, shared: c.shared, rows: draft.keptRows) {
            load()
        } else {
            notice = model.lastError ?? "Couldn't save the chore chart."
        }
    }
}

private struct ChoreChartRow: View {
    let row: ChoreChart.Row
    let kids: [KidView]
    let column: CGFloat
    let onTap: (String) -> Void

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 2) {
                Text(row.title).lineLimit(2)
                if row.kids.isEmpty {
                    Text("Nobody").font(.caption.bold()).foregroundStyle(.orange)
                } else if row.isShared {
                    Label("Takes turns weekly", systemImage: "arrow.triangle.2.circlepath")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let days = Routine.onlyOn(row.dayTypes) {
                    Text(days).font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 4)
            ForEach(kids) { k in
                let on = row.kids.contains(k.id)
                Button {
                    onTap(k.id)
                } label: {
                    Image(systemName: on ? "checkmark.square.fill" : "square")
                        .font(.title2)
                        .foregroundStyle(on ? Color.accentColor : Color.secondary)
                        .frame(width: column, height: 40)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("\(row.title), \(k.kid.name)")
                .accessibilityValue(on ? "Ticked" : "Not ticked")
            }
        }
        .listRowBackground(row.kids.isEmpty ? Color.orange.opacity(0.15) : nil)
    }
}

/// Pick a chore from the family's list or type one. It joins the chart with nobody ticked.
private struct AddChartChoreSheet: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let slot: String
    let taken: Set<String>
    let onAdd: (String) -> Void
    @State private var title = ""

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    let picks = (model.family?.settings ?? Settings(photoProof: false, aiMode: "off", aiWaitMinutes: 15))
                        .choresToPick.filter { !taken.contains($0.lowercased()) }
                    if !picks.isEmpty {
                        Picker("Standard chore", selection: $title) {
                            Text("Choose…").tag("")
                            ForEach(picks, id: \.self) { Text($0).tag($0) }
                        }
                    }
                    TextField("Or type a chore", text: $title)
                } footer: {
                    Text("Then tick who does it, and tap Save.")
                }
            }
            .navigationTitle("\(Routine.slotTitle(slot)) chore")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") {
                        onAdd(title.trimmingCharacters(in: .whitespaces))
                        dismiss()
                    }
                    .disabled(title.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
        .presentationDetents([.medium])
    }
}

extension Routine {
    /// "School days only" style note, or nil when a chore runs on every day type.
    static func onlyOn(_ dayTypes: [String]) -> String? {
        let days = Routine.dayTypes.filter { dayTypes.contains($0) }
        guard !days.isEmpty, days.count < Routine.dayTypes.count else { return nil }
        let names = days.map { d -> String in
            switch d {
            case "school": return "school days"
            case "weekend": return "weekends"
            case "holiday": return "holidays"
            default: return d
            }
        }
        return "Only on \(ListFormatter.localizedString(byJoining: names))"
    }
}
