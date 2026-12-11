import SwiftUI

// Parent → Chore chart: every chore down the side in Morning, After school, Evening, and Daily list
// sections, one column per kid, plus each kid's bedtime reminders. Tick a box to give that kid the
// chore. A chore nobody has stands out in orange. Tap a chore's name to rename it, turn photo required
// on or off, or change how it's checked, its routine, its days and weekdays, its "done right" photo,
// or whether it carries forward. Each routine has a
// Times page. Everything is a draft until Save, which sends every change in one call.

/// One chore chart change for a shared chore: who it takes turns between.
struct SharedRotation: Hashable {
    let id: String
    let kidIds: [String]
}

/// The chart as data: built from /api/family, edited as a draft, and turned into the changes to save.
struct ChoreChart: Equatable {
    /// The daily list's section (chores outside the routines).
    static let daily = "daily"
    static let sections = Routine.slots + [daily]

    static func sectionTitle(_ s: String) -> String { s == daily ? "Daily list" : Routine.slotTitle(s) }

    struct Row: Identifiable, Equatable {
        let uid: String                // stable through renames: the loaded key, "s:<shared id>", or "new:…"
        var baseKey: String?           // the key as loaded, to find each kid's chore (nil for a new row)
        var slot: String               // a routine slot or "daily"
        var title: String
        var sharedId: String?          // a shared chore that takes turns weekly
        var kids: Set<String>          // kid ids ticked
        var dayTypes: [String]
        var approval: String           // self | photo | parent
        var carry: Bool
        var weekdays: [Int]? = nil     // 0 = Sunday; nil = every day
        var refPhoto: String? = nil    // the "done right" photo
        var showRef = false            // the kid can see it
        var mixed = false              // kids had it set up differently when loaded
        var edited = false             // settings changed here: every ticked kid gets these settings

        var id: String { uid }
        var key: String { ChoreChart.key(slot, title) }
        var isShared: Bool { sharedId != nil }
        var isDaily: Bool { slot == ChoreChart.daily }
        var needsPhoto: Bool { approval == "photo" }

        /// The same chore in another section. The daily list only has photo or parent approval.
        func moved(to section: String) -> Row {
            var r = self
            guard section != slot else { return r }
            r.slot = section
            if section == ChoreChart.daily {
                if r.approval != "photo" { r.approval = "parent" }
                r.carry = false
            } else if slot == ChoreChart.daily {
                r.carry = true
            }
            return r
        }
    }

    struct ReminderRow: Identifiable, Equatable {
        let uid: String
        var baseText: String?
        var text: String
        var kids: Set<String>
        var id: String { uid }
    }

    var rows: [Row] = []
    var reminders: [ReminderRow] = []

    static func key(_ slot: String, _ title: String) -> String {
        "\(slot)|\(title.trimmingCharacters(in: .whitespaces).lowercased())"
    }

    static func reminderKey(_ text: String) -> String {
        "r:\(text.trimmingCharacters(in: .whitespaces).lowercased())"
    }

    /// The chart as the server has it, plus each kid's chore rows (to change or remove them).
    static func build(_ family: FamilyResponse) -> (chart: ChoreChart, chores: [String: [ChoreDTO]]) {
        var rows: [String: Row] = [:]
        var order: [String] = []
        var chores: [String: [ChoreDTO]] = [:]

        func note(_ kidId: String, slot: String, _ c: ChoreDTO, approval: String, carry: Bool, days given: [String]) {
            let k = key(slot, c.title)
            let days = Routine.dayTypes.filter { given.contains($0) }
            let weekdays = Weekdays.normalized(c.weekdays)
            if var r = rows[k] {
                if r.approval != approval || r.carry != carry || r.dayTypes != days || r.weekdays != weekdays
                    || r.refPhoto != c.refPhoto || r.showRef != (c.showRef ?? false) { r.mixed = true }
                r.kids.insert(kidId)
                rows[k] = r
            } else {
                rows[k] = Row(uid: k, baseKey: k, slot: slot, title: c.title.trimmingCharacters(in: .whitespaces),
                              sharedId: nil, kids: [kidId], dayTypes: days, approval: approval, carry: carry,
                              weekdays: weekdays, refPhoto: c.refPhoto, showRef: c.showRef ?? false)
                order.append(k)
            }
            chores["\(kidId)|\(k)", default: []].append(c)
        }

        for kid in family.kids {
            for c in kid.routineChores ?? [] {
                guard let slot = c.slot, Routine.slots.contains(slot) else { continue }
                note(kid.id, slot: slot, c, approval: c.approval ?? (c.needsPhoto ? "photo" : "self"),
                     carry: c.carry ?? true, days: c.dayTypes ?? Routine.dayTypes)
            }
            for c in kid.dailyChores ?? kid.chores where c.slot == nil {
                note(kid.id, slot: daily, c, approval: c.needsPhoto ? "photo" : "parent", carry: false, days: Routine.dayTypes)
            }
        }
        for r in family.settings.choreRows ?? [] where sections.contains(r.slot) {
            let k = key(r.slot, r.title)
            guard rows[k] == nil else { continue }
            rows[k] = Row(uid: k, baseKey: k, slot: r.slot, title: r.title, sharedId: nil, kids: [],
                          dayTypes: Routine.dayTypes, approval: r.slot == daily ? "parent" : "self", carry: r.slot != daily)
            order.append(k)
        }
        var all = order.compactMap { rows[$0] }
        all += sharedRows(family)

        var reminders: [ReminderRow] = []
        for kid in family.kids {
            for text in kid.kid.reminders ?? [] {
                let k = reminderKey(text)
                if let i = reminders.firstIndex(where: { $0.uid == k }) {
                    reminders[i].kids.insert(kid.id)
                } else {
                    reminders.append(ReminderRow(uid: k, baseText: text, text: text, kids: [kid.id]))
                }
            }
        }
        var chart = ChoreChart(rows: all, reminders: reminders)
        chart.sortRows()
        return (chart, chores)
    }

    static func sharedRows(_ family: FamilyResponse) -> [Row] {
        (family.routines?.shared ?? []).filter { Routine.slots.contains($0.slot) }.map { s in
            Row(uid: "s:\(s.id)", baseKey: nil, slot: s.slot, title: s.title, sharedId: s.id, kids: Set(s.kidIds),
                dayTypes: s.dayTypes, approval: s.approval, carry: s.carry, weekdays: Weekdays.normalized(s.weekdays))
        }
    }

    mutating func sortRows() {
        rows.sort { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
    }

    func rows(_ slot: String) -> [Row] { rows.filter { $0.slot == slot } }

    /// Rows nobody has.
    var unassigned: [Row] { rows.filter { $0.kids.isEmpty } }

    /// The chart's own rows (not shared chores), kept on the server so an empty one still shows.
    var keptRows: [ChoreRowDTO] { rows.filter { !$0.isShared }.map { ChoreRowDTO(title: $0.title, slot: $0.slot) } }

    mutating func toggle(_ uid: String, kid: String) {
        guard let i = rows.firstIndex(where: { $0.uid == uid }) else { return }
        if rows[i].kids.contains(kid) { rows[i].kids.remove(kid) } else { rows[i].kids.insert(kid) }
    }

    /// Adds an empty row. false when that chore is already in the section.
    mutating func addRow(slot: String, title: String) -> Bool {
        let t = title.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty, !rows.contains(where: { !$0.isShared && $0.key == ChoreChart.key(slot, t) }) else { return false }
        rows.append(Row(uid: "new:\(UUID().uuidString)", baseKey: nil, slot: slot, title: t, sharedId: nil, kids: [],
                        dayTypes: Routine.dayTypes, approval: slot == ChoreChart.daily ? "parent" : "self",
                        carry: slot != ChoreChart.daily))
        sortRows()
        return true
    }

    mutating func replace(_ row: Row) {
        guard let i = rows.firstIndex(where: { $0.uid == row.uid }) else { return }
        rows[i] = row
        sortRows()
    }

    mutating func deleteRow(_ uid: String) { rows.removeAll { $0.uid == uid && !$0.isShared } }

    // MARK: Reminders

    mutating func toggleReminder(_ uid: String, kid: String) {
        guard let i = reminders.firstIndex(where: { $0.uid == uid }) else { return }
        if reminders[i].kids.contains(kid) { reminders[i].kids.remove(kid) } else { reminders[i].kids.insert(kid) }
    }

    /// false when that reminder is already on the chart.
    mutating func addReminder(_ text: String) -> Bool {
        let t = String(text.trimmingCharacters(in: .whitespaces).prefix(80))
        guard !t.isEmpty, !reminders.contains(where: { $0.text.lowercased() == t.lowercased() }) else { return false }
        reminders.append(ReminderRow(uid: "new:\(UUID().uuidString)", baseText: nil, text: t, kids: []))
        return true
    }

    mutating func renameReminder(_ uid: String, to text: String) {
        let t = String(text.trimmingCharacters(in: .whitespaces).prefix(80))
        guard !t.isEmpty, let i = reminders.firstIndex(where: { $0.uid == uid }) else { return }
        reminders[i].text = t
    }

    mutating func deleteReminder(_ uid: String) { reminders.removeAll { $0.uid == uid } }

    // MARK: Saving

    struct Changes {
        var add: [[String: Any]] = []
        var update: [[String: Any]] = []
        var remove: [String] = []
        var shared: [SharedRotation] = []
        var reminders: [(kidId: String, list: [String])] = []
        var isEmpty: Bool { add.isEmpty && update.isEmpty && remove.isEmpty && shared.isEmpty && reminders.isEmpty }
    }

    /// What it takes to go from `base` to this draft. A new tick gets the row's settings (how the first
    /// kid's chore is set up, or what you set here); a brand-new chore is self-check, every day.
    func changes(from base: ChoreChart, chores: [String: [ChoreDTO]], kids: [KidView]) -> Changes {
        var out = Changes()
        let kidOrder = kids.map(\.id)
        let before = Dictionary(base.rows.map { ($0.uid, $0) }, uniquingKeysWith: { a, _ in a })
        for row in rows {
            let was = before[row.uid]?.kids ?? []
            if let sid = row.sharedId {
                if row.kids != was { out.shared.append(.init(id: sid, kidIds: kidOrder.filter { row.kids.contains($0) })) }
                continue
            }
            let mine = { (kid: String) -> [ChoreDTO] in row.baseKey.flatMap { chores["\(kid)|\($0)"] } ?? [] }
            for kid in kidOrder where row.kids.contains(kid) && !was.contains(kid) {
                var a: [String: Any] = ["kidId": kid, "title": row.title, "slot": row.slot, "approval": row.approval,
                                        "carry": row.carry, "dayTypes": row.dayTypes, "showRef": row.showRef]
                if let w = row.weekdays { a["weekdays"] = w }
                if let p = row.refPhoto { a["refPhoto"] = p }
                out.add.append(a)
            }
            for kid in was where !row.kids.contains(kid) {
                out.remove += mine(kid).map(\.id)
            }
            guard row.edited else { continue }
            for kid in kidOrder where row.kids.contains(kid) && was.contains(kid) {
                for c in mine(kid) {
                    var u: [String: Any] = [:]
                    if c.title != row.title { u["title"] = row.title }
                    if (c.slot ?? ChoreChart.daily) != row.slot { u["slot"] = row.slot }
                    if Weekdays.normalized(c.weekdays) != row.weekdays { u["weekdays"] = row.weekdays.map { $0 as Any } ?? NSNull() }
                    if c.refPhoto != row.refPhoto { u["refPhoto"] = row.refPhoto.map { $0 as Any } ?? NSNull() }
                    if (c.showRef ?? false) != row.showRef { u["showRef"] = row.showRef }
                    if row.isDaily {
                        if c.needsPhoto != row.needsPhoto { u["approval"] = row.approval }
                    } else {
                        if (c.approval ?? (c.needsPhoto ? "photo" : "self")) != row.approval { u["approval"] = row.approval }
                        if (c.carry ?? true) != row.carry { u["carry"] = row.carry }
                        if Set(c.dayTypes ?? Routine.dayTypes) != Set(row.dayTypes) { u["dayTypes"] = row.dayTypes }
                    }
                    if !u.isEmpty {
                        u["id"] = c.id
                        out.update.append(u)
                    }
                }
            }
        }
        // Rows deleted from the chart: take the chore off every kid who had it.
        let now = Set(rows.map(\.uid))
        for row in base.rows where !row.isShared && !now.contains(row.uid) {
            for kid in row.kids { out.remove += row.baseKey.flatMap { chores["\(kid)|\($0)"] }?.map(\.id) ?? [] }
        }

        // Bedtime reminders: each kid's list keeps its order, with renames, removals, and new ticks at the end.
        let draftR = Dictionary(reminders.map { ($0.uid, $0) }, uniquingKeysWith: { a, _ in a })
        let baseR = Dictionary(base.reminders.map { ($0.uid, $0) }, uniquingKeysWith: { a, _ in a })
        for k in kids {
            let old = k.kid.reminders ?? []
            var new: [String] = []
            func put(_ t: String) { if !new.contains(where: { $0.lowercased() == t.lowercased() }) { new.append(t) } }
            for text in old {
                guard let r = draftR[ChoreChart.reminderKey(text)], r.kids.contains(k.id) else { continue }
                put(r.text)
            }
            for r in reminders where r.kids.contains(k.id) && !(baseR[r.uid]?.kids.contains(k.id) ?? false) {
                put(r.text)
            }
            if new != old { out.reminders.append((kidId: k.id, list: new)) }
        }
        return out
    }
}

private struct SlotPick: Identifiable { let slot: String; var id: String { slot } }
private struct ReminderEdit: Identifiable { let uid: String?; var id: String { uid ?? "new" } }

struct ChoreChartView: View {
    @EnvironmentObject var model: AppModel
    @State private var base = ChoreChart()
    @State private var chores: [String: [ChoreDTO]] = [:]
    @State private var draft = ChoreChart()
    @State private var loaded = false
    @State private var adding: SlotPick?
    @State private var editing: ChoreChart.Row?
    @State private var editingShared: SharedChoreDTO?
    @State private var reminderEdit: ReminderEdit?
    @State private var reminderText = ""
    @State private var notice: String?

    private static let column: CGFloat = 54

    private var kids: [KidView] { model.family?.kids ?? [] }
    private var changes: ChoreChart.Changes { draft.changes(from: base, chores: chores, kids: kids) }
    private var dirty: Bool { draft != base }

    var body: some View {
        List {
            summary
            ForEach(ChoreChart.sections, id: \.self) { slot in
                choreSection(slot)
            }
            reminderSection
            moreSection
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
        .onAppear {
            // Back from Times, Penalties, or Shared chores: pick up what changed there.
            if !loaded || !dirty { load() } else { mergeShared() }
        }
        .sheet(item: $adding) { pick in
            AddChartChoreSheet(slot: pick.slot, taken: Set(draft.rows(pick.slot).map { $0.title.lowercased() })) { title in
                if !draft.addRow(slot: pick.slot, title: title) {
                    notice = "\(title) is already in \(ChoreChart.sectionTitle(pick.slot))."
                }
            }
        }
        .sheet(item: $editing) { row in
            ChoreSettingsSheet(row: row,
                               taken: { slot in Set(draft.rows(slot).filter { $0.uid != row.uid }.map { $0.title.lowercased() }) },
                               onSave: commit,
                               onDelete: { draft.deleteRow(row.uid) })
        }
        .sheet(item: $editingShared, onDismiss: mergeShared) { c in
            SharedChoreEditor(chore: c, isNew: false)
        }
        .alert("Chore chart", isPresented: Binding(get: { notice != nil }, set: { if !$0 { notice = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(notice ?? "")
        }
    }

    // MARK: Sections

    @ViewBuilder private var summary: some View {
        let empty = draft.unassigned
        Section {
            if draft.rows.isEmpty {
                Label("No chores yet. Add one to a section below.", systemImage: "list.bullet.rectangle")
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
                Text(pendingText(changes)).font(.footnote).foregroundStyle(.blue)
            }
        } footer: {
            Text("Tick a box to give that kid the chore. Tap a chore's name to rename it or change photo required, how it's checked, its routine, its days, its done-right photo, or carrying forward. Touch and hold a chore to move it to another routine. Swipe right to turn photo required on or off, left to delete. Nothing changes until you tap Save.")
        }
    }

    private func choreSection(_ slot: String) -> some View {
        Section {
            ForEach(draft.rows(slot)) { row in
                ChoreChartRow(row: row, kids: kids, column: Self.column,
                              onOpen: { open(row) },
                              onTap: { kid in tap(row, kid: kid) })
                    .swipeActions(edge: .leading) {
                        if !row.isShared {
                            Button {
                                photoSwipe(row)
                            } label: {
                                Label(row.needsPhoto ? "No photo" : "Photo",
                                      systemImage: row.needsPhoto ? "camera.badge.ellipsis" : "camera.fill")
                            }
                            .tint(.indigo)
                        }
                    }
                    .contextMenu {
                        if !row.isShared {
                            Menu("Move to") {
                                ForEach(ChoreChart.sections.filter { $0 != row.slot }, id: \.self) { s in
                                    Button(ChoreChart.sectionTitle(s)) { move(row, to: s) }
                                }
                            }
                        }
                    }
                    .swipeActions(edge: .trailing) {
                        if !row.isShared {
                            Button(role: .destructive) {
                                draft.deleteRow(row.uid)
                            } label: {
                                Label("Delete", systemImage: "trash")
                            }
                        }
                    }
            }
            Button {
                adding = SlotPick(slot: slot)
            } label: {
                Label("Add a chore", systemImage: "plus")
            }
            if slot != ChoreChart.daily {
                NavigationLink {
                    SlotTimesView(slot: slot)
                } label: {
                    Label("\(Routine.slotTitle(slot)) times", systemImage: "clock")
                }
            }
        } header: {
            header(ChoreChart.sectionTitle(slot))
        } footer: {
            if slot == ChoreChart.daily {
                Text("The daily list is for chores outside the morning, after school, and evening routines.")
            } else if let note = routineOffNote(slot) {
                Text(note)
            }
        }
    }

    private var reminderSection: some View {
        Section {
            ForEach(draft.reminders) { r in
                HStack(spacing: 0) {
                    Button {
                        reminderText = r.text
                        reminderEdit = ReminderEdit(uid: r.uid)
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(r.text).lineLimit(2).foregroundStyle(.primary)
                            if r.kids.isEmpty {
                                Text("Nobody").font(.caption.bold()).foregroundStyle(.orange)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    ForEach(kids) { k in
                        TickBox(on: r.kids.contains(k.id), column: Self.column, label: "\(r.text), \(k.kid.name)") {
                            draft.toggleReminder(r.uid, kid: k.id)
                        }
                    }
                }
                .swipeActions(edge: .trailing) {
                    Button(role: .destructive) {
                        draft.deleteReminder(r.uid)
                    } label: {
                        Label("Delete", systemImage: "trash")
                    }
                }
            }
            Button {
                reminderText = ""
                reminderEdit = ReminderEdit(uid: nil)
            } label: {
                Label("Add a reminder", systemImage: "plus")
            }
        } header: {
            header("Bedtime reminders")
        } footer: {
            Text("Shown on the kid's lock screen as bedtime gets close. Up to 12 per kid.")
        }
        .alert(reminderEdit?.uid == nil ? "New bedtime reminder" : "Edit reminder",
               isPresented: Binding(get: { reminderEdit != nil }, set: { if !$0 { reminderEdit = nil } })) {
            TextField("Brush teeth", text: $reminderText)
            Button("Cancel", role: .cancel) {}
            Button(reminderEdit?.uid == nil ? "Add" : "Done") {
                if let uid = reminderEdit?.uid {
                    draft.renameReminder(uid, to: reminderText)
                } else if !draft.addReminder(reminderText), !reminderText.trimmingCharacters(in: .whitespaces).isEmpty {
                    notice = "That reminder is already on the chart."
                }
            }
        } message: {
            Text(reminderEdit?.uid == nil ? "Then tick who gets it." : "Changes it for every kid ticked.")
        }
    }

    @ViewBuilder private var moreSection: some View {
        Section {
            if let r = model.family?.routines {
                Menu {
                    Button("Automatic") { Task { await model.setDayType(nil) } }
                    ForEach(Routine.dayTypes, id: \.self) { d in
                        Button(Routine.dayTypeTitle(d)) { Task { await model.setDayType(d) } }
                    }
                } label: {
                    LabeledContent("Today", value: "\(Routine.dayTypeTitle(r.dayType))\(r.dayTypeSource == "override" ? " (set by you)" : "")")
                }
            }
            NavigationLink {
                SharedChoresView()
            } label: {
                Label("Shared chores", systemImage: "arrow.triangle.2.circlepath")
            }
            NavigationLink {
                ChorePenaltiesView()
            } label: {
                Label("Penalties for each kid", systemImage: "minus.circle")
            }
        } header: {
            Text("Routines")
        } footer: {
            Text("Today's day type changes right away. Shared chores take turns weekly and also show in the sections above.")
        }
    }

    private func header(_ title: String) -> some View {
        HStack(spacing: 0) {
            Text(title)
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
            ? "\(names) has no \(routine) routine turned on, so these chores won't show on \(names)'s devices yet. Turn it on in \(Routine.slotTitle(slot)) times."
            : "\(names) have no \(routine) routine turned on, so these chores won't show on their devices yet. Turn it on in \(Routine.slotTitle(slot)) times."
    }

    private func pendingText(_ c: ChoreChart.Changes) -> String {
        var parts: [String] = []
        if !c.add.isEmpty { parts.append("\(c.add.count) to add") }
        if !c.update.isEmpty { parts.append("\(c.update.count) to change") }
        if !c.remove.isEmpty { parts.append("\(c.remove.count) to take off") }
        if !c.shared.isEmpty { parts.append("\(c.shared.count) shared \(c.shared.count == 1 ? "chore" : "chores") changed") }
        if !c.reminders.isEmpty { parts.append("reminders for \(c.reminders.count) \(c.reminders.count == 1 ? "kid" : "kids")") }
        return parts.isEmpty ? "Chart rows changed. Tap Save to keep them." : "Not saved yet: \(parts.joined(separator: ", "))."
    }

    // MARK: Actions

    private func open(_ row: ChoreChart.Row) {
        if let sid = row.sharedId {
            guard let c = model.family?.routines?.shared.first(where: { $0.id == sid }) else { return }
            if row.kids != base.rows.first(where: { $0.uid == row.uid })?.kids {
                notice = "Save or discard your ticks for \(row.title) first, then edit it."
                return
            }
            editingShared = c
        } else {
            editing = row
        }
    }

    private func tap(_ row: ChoreChart.Row, kid: String) {
        if row.isShared && row.kids == [kid] {
            notice = "\(row.title) takes turns between kids, so it needs at least one. To stop it, tap its name and delete it."
            return
        }
        draft.toggle(row.uid, kid: kid)
    }

    /// Moves a chore to another routine or the daily list, unless that section has one by that name.
    private func move(_ row: ChoreChart.Row, to section: String) {
        if draft.rows(section).contains(where: { $0.uid != row.uid && $0.title.lowercased() == row.title.lowercased() }) {
            notice = "\(ChoreChart.sectionTitle(section)) already has \(row.title)."
            return
        }
        commit(row.moved(to: section))
    }

    private func photoSwipe(_ row: ChoreChart.Row) {
        var r = row
        r.approval = r.needsPhoto ? (r.isDaily ? "parent" : "self") : "photo"
        commit(r)
    }

    /// Puts an edited row in the draft. Back to how it was loaded = not edited.
    private func commit(_ row: ChoreChart.Row) {
        var r = row
        r.edited = true
        if var b = base.rows.first(where: { $0.uid == r.uid }) {
            b.edited = true
            if b == r { r.edited = false }
        }
        draft.replace(r)
    }

    private func load() {
        guard let family = model.family else { return }
        let built = ChoreChart.build(family)
        base = built.chart
        chores = built.chores
        draft = built.chart
        loaded = true
        // Keep every row the chart shows on the server, so a chore that later loses its last kid
        // still shows here, in orange.
        let saved = Set((family.settings.choreRows ?? []).map { ChoreChart.key($0.slot, $0.title) })
        let rows = base.keptRows
        if family.settings.choreRows != nil, rows.contains(where: { !saved.contains(ChoreChart.key($0.slot, $0.title)) }) {
            Task { await model.keepChoreRows(rows) }
        }
    }

    /// Shared chores changed elsewhere (their editor, or Shared chores): take the new ones, keep the draft's ticks.
    private func mergeShared() {
        guard let family = model.family else { return }
        let fresh = ChoreChart.sharedRows(family)
        let oldBase = Dictionary(base.rows.filter(\.isShared).map { ($0.uid, $0) }, uniquingKeysWith: { a, _ in a })
        let oldDraft = Dictionary(draft.rows.filter(\.isShared).map { ($0.uid, $0) }, uniquingKeysWith: { a, _ in a })
        base.rows = base.rows.filter { !$0.isShared } + fresh
        draft.rows = draft.rows.filter { !$0.isShared } + fresh.map { f in
            var f = f
            if let d = oldDraft[f.uid], let b = oldBase[f.uid], d.kids != b.kids, b.kids == f.kids { f.kids = d.kids }
            return f
        }
        base.sortRows()
        draft.sortRows()
    }

    private func save() async {
        let c = changes
        if await model.saveChoreChart(add: c.add, update: c.update, remove: c.remove, shared: c.shared,
                                      reminders: c.reminders, rows: draft.keptRows) {
            load()
        } else {
            notice = model.lastError ?? "Couldn't save the chore chart."
        }
    }
}

private struct TickBox: View {
    let on: Bool
    let column: CGFloat
    let label: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: on ? "checkmark.square.fill" : "square")
                .font(.title2)
                .foregroundStyle(on ? Color.accentColor : Color.secondary)
                .frame(width: column, height: 40)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(label)
        .accessibilityValue(on ? "Ticked" : "Not ticked")
    }
}

private struct ChoreChartRow: View {
    let row: ChoreChart.Row
    let kids: [KidView]
    let column: CGFloat
    let onOpen: () -> Void
    let onTap: (String) -> Void

    var body: some View {
        HStack(spacing: 0) {
            Button(action: onOpen) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Text(row.title).lineLimit(2).foregroundStyle(.primary)
                        if row.needsPhoto {
                            Image(systemName: "camera.fill").font(.caption).foregroundStyle(.indigo)
                                .accessibilityLabel("Photo required")
                        }
                        if row.refPhoto != nil {
                            Image(systemName: "photo").font(.caption).foregroundStyle(.indigo)
                                .accessibilityLabel("Has a done-right photo")
                        }
                    }
                    if row.kids.isEmpty {
                        Text("Nobody").font(.caption.bold()).foregroundStyle(.orange)
                    } else if row.isShared {
                        Label("Takes turns weekly", systemImage: "arrow.triangle.2.circlepath")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if row.approval == "parent" && !row.isDaily {
                        Text("Parent approves").font(.caption).foregroundStyle(.secondary)
                    }
                    if !row.isDaily, let days = Routine.onlyOn(row.dayTypes) {
                        Text(days).font(.caption).foregroundStyle(.secondary)
                    }
                    if let wd = Weekdays.note(row.weekdays) {
                        Label(wd, systemImage: "calendar").font(.caption).foregroundStyle(.secondary)
                    }
                    if row.edited {
                        Text("Changed").font(.caption.bold()).foregroundStyle(.blue)
                    } else if row.mixed {
                        Text("Set up differently per kid").font(.caption).foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityHint("Opens this chore's settings")
            ForEach(kids) { k in
                TickBox(on: row.kids.contains(k.id), column: column, label: "\(row.title), \(k.kid.name)") {
                    onTap(k.id)
                }
            }
        }
        .listRowBackground(row.kids.isEmpty ? Color.orange.opacity(0.15) : nil)
    }
}

/// One chore's settings for every kid ticked: name, routine, photo required, how it's checked, carry
/// forward, day types and weekdays, and the "done right" photo.
private struct ChoreSettingsSheet: View {
    @Environment(\.dismiss) private var dismiss
    let original: ChoreChart.Row
    let taken: (String) -> Set<String>   // titles already in a section, besides this chore
    let onSave: (ChoreChart.Row) -> Void
    let onDelete: () -> Void
    @State private var row: ChoreChart.Row

    init(row: ChoreChart.Row, taken: @escaping (String) -> Set<String>, onSave: @escaping (ChoreChart.Row) -> Void,
         onDelete: @escaping () -> Void) {
        original = row
        self.taken = taken
        self.onSave = onSave
        self.onDelete = onDelete
        _row = State(initialValue: row)
    }

    private var trimmed: String { row.title.trimmingCharacters(in: .whitespaces) }
    private var clash: Bool { taken(row.slot).contains(trimmed.lowercased()) }

    /// Moving keeps the settings that fit there (the daily list has photo or parent approval only).
    private var section: Binding<String> {
        Binding(get: { row.slot }, set: { row = row.moved(to: $0) })
    }

    /// A daily-list chore picked for certain weekdays goes in the evening routine, the usual time for
    /// a one-night chore like the trash bins. The Routine picker can move it back.
    private var weekdays: Binding<[Int]?> {
        Binding(get: { row.weekdays }, set: { days in
            if row.weekdays == nil, days != nil, row.isDaily, original.isDaily, original.weekdays == nil,
               !taken("evening").contains(trimmed.lowercased()) {
                row = row.moved(to: "evening")
            }
            row.weekdays = days
        })
    }

    private var photo: Binding<Bool> {
        Binding(get: { row.approval == "photo" },
                set: { row.approval = $0 ? "photo" : (row.isDaily ? "parent" : "self") })
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Chore", text: $row.title)
                    Picker("Routine", selection: section) {
                        ForEach(ChoreChart.sections, id: \.self) { Text(ChoreChart.sectionTitle($0)).tag($0) }
                    }
                } footer: {
                    if clash { Text("\(ChoreChart.sectionTitle(row.slot)) already has a chore called that.") }
                }
                Section {
                    Toggle("Photo required", isOn: photo)
                    if !row.isDaily && !photo.wrappedValue {
                        Picker("Checked by", selection: $row.approval) {
                            Text("Self-check").tag("self")
                            Text("Parent approves").tag("parent")
                        }
                    }
                } footer: {
                    if row.isDaily {
                        Text(photo.wrappedValue ? "The kid adds a photo of this chore when sending in the daily list."
                                                : "No photo needed for this chore.")
                    } else {
                        Text(Routine.approvalHelp(row.approval))
                    }
                }
                if !row.isDaily {
                    Section {
                        Toggle("Carries forward if missed", isOn: $row.carry)
                    } footer: {
                        Text(row.carry ? "Not done by the deadline: it moves to the next routine today and costs the late penalty once done."
                                       : "Not done by the deadline: it expires and counts as missed.")
                    }
                    Section {
                        ForEach(Routine.dayTypes, id: \.self) { d in
                            Toggle(Routine.dayTypeTitle(d), isOn: Binding(
                                get: { row.dayTypes.contains(d) },
                                set: { on in
                                    var s = Set(row.dayTypes)
                                    if on { s.insert(d) } else { s.remove(d) }
                                    row.dayTypes = Routine.dayTypes.filter { s.contains($0) }
                                }))
                        }
                        WeekdayCircles(days: weekdays)
                    } header: {
                        Text("Days")
                    } footer: {
                        Text(row.weekdays == nil
                             ? "Tap days of the week to have it only on those days."
                             : "\(Weekdays.title(row.weekdays)), when that day is a day type turned on above. A holiday on that day still counts if Holiday is on.")
                    }
                } else {
                    Section {
                        WeekdayCircles(days: weekdays)
                    } header: {
                        Text("Days")
                    } footer: {
                        Text(row.weekdays == nil
                             ? "Tap days of the week to have it only on those days. Picking days moves it to the evening routine; you can change that under Routine."
                             : "Only on the days picked.")
                    }
                }
                ReferencePhotoSection(photo: $row.refPhoto, showKids: $row.showRef, photoRequired: row.needsPhoto)
                if row.mixed && !row.kids.isEmpty {
                    Section {
                        Label("The kids have this chore set up differently. Changing it here gives every ticked kid these settings.",
                              systemImage: "info.circle")
                            .font(.footnote)
                    }
                }
                Section {
                    Button("Delete from the chart", role: .destructive) {
                        onDelete()
                        dismiss()
                    }
                } footer: {
                    Text("Takes it off every kid when you tap Save on the chart.")
                }
            }
            .navigationTitle(original.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        var r = row
                        r.title = trimmed
                        if r != original { onSave(r) }
                        dismiss()
                    }
                    .disabled(trimmed.isEmpty || clash || (!row.isDaily && row.dayTypes.isEmpty))
                }
            }
        }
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
                    Text("Then tick who does it, tap its name for photo and other settings, and tap Save.")
                }
            }
            .navigationTitle(slot == ChoreChart.daily ? "Daily list chore" : "\(Routine.slotTitle(slot)) chore")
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

// MARK: - A routine's times for every kid

/// One routine (morning, after school, or evening) for every kid: on or off, start, and deadline, per day type.
struct SlotTimesView: View {
    @EnvironmentObject var model: AppModel
    let slot: String
    @State private var dayType = "school"
    @State private var base: [String: [RoutineConfigDTO]] = [:]
    @State private var draft: [String: [RoutineConfigDTO]] = [:]
    @State private var loaded = false

    private var kids: [KidView] { model.family?.kids ?? [] }
    private var dirty: Bool { draft != base }

    var body: some View {
        Form {
            Section {
                Picker("Days", selection: $dayType) {
                    ForEach(Routine.dayTypes, id: \.self) { Text(Routine.dayTypeTitle($0)).tag($0) }
                }
                .pickerStyle(.segmented)
            } header: {
                if let r = model.family?.routines {
                    Text("Today is a \(Routine.dayTypeTitle(r.dayType).lowercased())\(r.dayTypeSource == "override" ? " (set by you)" : "")")
                }
            } footer: {
                Text("Each kind of day has its own times. For each kid, turn on the \(Routine.slotTitle(slot).lowercased()) lock and pick when screens lock; they unlock when that routine's chores are done. Nothing changes until you tap Save.")
            }
            ForEach(kids) { k in
                Section(k.kid.name) {
                    RoutineTimesControls(slot: slot, dayType: dayType, routines: Binding(
                        get: { draft[k.id] ?? [] },
                        set: { draft[k.id] = $0 }))
                }
            }
            if kids.count > 1 {
                Section {
                    Menu {
                        ForEach(kids) { k in
                            Button("Use \(k.kid.name)'s times") { copy(from: k.id) }
                        }
                    } label: {
                        Label("Copy one kid's times to everyone", systemImage: "doc.on.doc")
                    }
                } footer: {
                    Text("Copies the \(Routine.slotTitle(slot).lowercased()) routine for every day type. Tap Save to keep it.")
                }
            }
        }
        .navigationTitle("\(Routine.slotTitle(slot)) times")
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
        .onAppear {
            if !loaded {
                load()
                dayType = model.family?.routines?.dayType ?? "school"
            }
        }
    }

    private func load() {
        var b: [String: [RoutineConfigDTO]] = [:]
        for k in kids { b[k.id] = k.routines ?? [] }
        base = b
        draft = b
        loaded = true
    }

    private func copy(from kidId: String) {
        let mine = (draft[kidId] ?? []).filter { $0.slot == slot }
        for k in kids where k.id != kidId {
            draft[k.id] = (draft[k.id] ?? []).filter { $0.slot != slot } + mine
        }
    }

    private func save() async {
        for k in kids where draft[k.id] != base[k.id] {
            await model.setRoutines(kidId: k.id, draft[k.id] ?? [])
        }
        load()
    }
}

// MARK: - Penalties for each kid

struct ChorePenaltiesView: View {
    @EnvironmentObject var model: AppModel
    @State private var base: [String: PenaltiesDTO] = [:]
    @State private var draft: [String: PenaltiesDTO] = [:]
    @State private var loaded = false

    private var kids: [KidView] { model.family?.kids ?? [] }
    private var familyLate: Int { model.family?.settings.penaltyLateMinutes ?? 15 }
    private var familyMissed: Int { model.family?.settings.penaltyMissedMinutes ?? 30 }
    private var dirty: Bool { draft != base }

    var body: some View {
        Form {
            ForEach(kids) { k in
                PenaltyKidSection(name: k.kid.name, familyLate: familyLate, familyMissed: familyMissed,
                                  penalties: Binding(get: { draft[k.id] ?? PenaltiesDTO() }, set: { draft[k.id] = $0 }))
            }
            Section {
                Text("Family amounts: −\(familyLate) min for a late chore, −\(familyMissed) min for a missed one. Change them in Settings.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("Penalties")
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
        .onAppear { if !loaded { load() } }
    }

    private func load() {
        var b: [String: PenaltiesDTO] = [:]
        for k in kids { b[k.id] = k.penalties ?? PenaltiesDTO() }
        base = b
        draft = b
        loaded = true
    }

    private func save() async {
        for k in kids where draft[k.id] != base[k.id] {
            let p = draft[k.id] ?? PenaltiesDTO()
            await model.setPenalties(kidId: k.id, late: p.late, missed: p.missed)
        }
        load()
    }
}

private struct PenaltyKidSection: View {
    let name: String
    let familyLate: Int
    let familyMissed: Int
    @Binding var penalties: PenaltiesDTO

    private var own: Bool { penalties.late != nil || penalties.missed != nil }

    var body: some View {
        Section(name) {
            Toggle("Use the family amounts", isOn: Binding(
                get: { !own },
                set: { penalties = $0 ? PenaltiesDTO() : PenaltiesDTO(late: familyLate, missed: familyMissed) }))
            if own {
                Stepper("Late chore: −\(penalties.late ?? familyLate) min", value: Binding(
                    get: { penalties.late ?? familyLate },
                    set: { penalties = PenaltiesDTO(late: $0, missed: penalties.missed ?? familyMissed) }), in: 0...120, step: 5)
                Stepper("Missed chore: −\(penalties.missed ?? familyMissed) min", value: Binding(
                    get: { penalties.missed ?? familyMissed },
                    set: { penalties = PenaltiesDTO(late: penalties.late ?? familyLate, missed: $0) }), in: 0...120, step: 5)
            }
        }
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
