import SwiftUI

// Scheduled routines: Morning, After school, and Evening gates. The kid sees today's routines as
// checklists; a parent sets the times and chores per kid, shared chores that rotate, and the day type.

// MARK: - Kid device

struct KidRoutineSections: View {
    @EnvironmentObject var model: AppModel
    let routine: RoutineViewDTO
    let onCamera: (GateChoreDTO) -> Void

    var body: some View {
        if routine.penaltyMinutes > 0 {
            Section {
                Label("−\(routine.penaltyMinutes) min of screen time today", systemImage: "minus.circle.fill")
                    .foregroundStyle(.orange)
            }
        }
        if routine.gates.isEmpty {
            Section { Text("No routines today. Enjoy!").foregroundStyle(.secondary) }
        }
        ForEach(routine.gates) { gate in
            Section {
                GateBody(gate: gate, onCamera: onCamera)
            } header: {
                HStack {
                    Text(gate.title)
                    Spacer()
                    Text(gate.timeRange)
                }
            } footer: {
                if gate.isActionable && gate.chores.contains(where: { $0.carried }) {
                    Text("Chores from earlier today cost a few minutes of screen time once done. Doing them on time is free.")
                }
            }
        }
    }
}

private struct GateBody: View {
    @EnvironmentObject var model: AppModel
    let gate: GateDTO
    let onCamera: (GateChoreDTO) -> Void

    private var needsParent: Bool { gate.chores.contains { !$0.done && $0.approval == "parent" } }

    var body: some View {
        switch gate.status {
        case "cleared":
            Label("Done\(gate.submission?.decidedBy.map { $0 == "Auto" ? "" : ", approved by \($0)" } ?? "")",
                  systemImage: "checkmark.seal.fill").foregroundStyle(.green)
        case "missed":
            Label("Closed. Chores left over moved on or were missed.", systemImage: "clock.badge.xmark").foregroundStyle(.secondary)
        case "skipped":
            Label("Day Pass: nothing to do", systemImage: "ticket.fill").foregroundStyle(.purple)
        case "closing":
            Label("Closing…", systemImage: "hourglass").foregroundStyle(.secondary)
        default:
            if let sub = gate.submission, sub.status == "sent_back", let note = sub.note {
                Label(note, systemImage: "arrow.uturn.backward.circle.fill").foregroundStyle(.orange)
            }
            let pending = gate.status == "pending"
            ForEach(gate.chores) { c in
                GateChoreRow(chore: c, onCamera: { onCamera(c) })
            }
            .disabled(pending)
            if pending {
                Label("Sent. Waiting for a parent.", systemImage: "hourglass").foregroundStyle(.blue)
            } else {
                Button {
                    Task { await model.submit(gate: gate) }
                } label: {
                    if model.busy { ProgressView() } else { Text(needsParent ? "Send to a parent" : "Done. Unlock!") }
                }
                .disabled(!model.gateReady(gate) || model.busy)
            }
        }
    }
}

struct GateChoreRow: View {
    @EnvironmentObject var model: AppModel
    let chore: GateChoreDTO
    let onCamera: () -> Void

    var body: some View {
        let done = model.isDone(chore)
        let needsPhoto = chore.approval == "photo" && !chore.done
        let photoKey = model.state.photoKeys[chore.id]
        HStack {
            Button {
                guard !chore.done else { return }
                if needsPhoto && photoKey == nil { onCamera() } else { model.toggle(id: chore.id) }
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Label(chore.title, systemImage: done ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(done ? .green : .primary)
                    if chore.carried {
                        Text("From earlier today").font(.caption).foregroundStyle(.orange)
                    } else if chore.shared {
                        Text("Your turn this week").font(.caption).foregroundStyle(.secondary)
                    }
                    if chore.approval == "parent" && !chore.done {
                        Text("A parent checks this one").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .buttonStyle(.plain)
            Spacer()
            if needsPhoto {
                if model.uploading.contains(chore.id) {
                    ProgressView()
                } else if let photoKey {
                    RemotePhoto(key: photoKey)
                        .frame(width: 44, height: 44)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                        .onTapGesture(perform: onCamera)
                } else {
                    Button(action: onCamera) { Label("Photo", systemImage: "camera.fill") }
                        .buttonStyle(.bordered)
                }
            }
        }
    }
}

// MARK: - Parent: one kid's routines today

struct ParentRoutineSection: View {
    @EnvironmentObject var model: AppModel
    let view: KidView

    var body: some View {
        Section {
            if let r = view.routine, r.on {
                if r.gates.isEmpty {
                    Text("No routines today.").foregroundStyle(.secondary)
                }
                ForEach(r.gates) { g in
                    NavigationLink {
                        GateDetailView(kidId: view.id, slot: g.slot)
                    } label: {
                        HStack {
                            VStack(alignment: .leading) {
                                Text(g.title)
                                Text(g.timeRange).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            GateStatusText(gate: g)
                        }
                    }
                }
                if r.penaltyMinutes > 0 {
                    Label("−\(r.penaltyMinutes) min of screen time today", systemImage: "minus.circle.fill").foregroundStyle(.orange)
                }
            } else {
                Text("No routines yet. Routines lock screens at set times (morning, after school, evening) until that routine's chores are done.")
                    .foregroundStyle(.secondary)
            }
            NavigationLink {
                RoutinesEditorView(kidId: view.id)
            } label: {
                Label("Routine times and chores", systemImage: "calendar.badge.clock")
            }
        } header: {
            Text("Routines today · \(Routine.dayTypeTitle(view.routine?.dayType ?? model.family?.routines?.dayType ?? "school"))")
        }
    }
}

struct GateStatusText: View {
    let gate: GateDTO

    var body: some View {
        let (text, color): (String, Color) = {
            let spotCheck = gate.submission?.decidedBy == "Auto" && gate.submission?.status == "approved"
            switch gate.status {
            case "cleared": return (spotCheck && gate.submission?.items?.contains(where: { $0.photoKey != nil }) == true ? "Done · spot-check" : "Done", .green)
            case "pending": return ("Waiting for you", .blue)
            case "missed": return ("Missed", .red)
            case "skipped": return ("Day Pass", .purple)
            case "upcoming": return ("Later", .secondary)
            default: return ("Chores due", .orange)
            }
        }()
        Text(text).font(.subheadline.weight(.semibold)).foregroundStyle(color)
    }
}

/// One routine today: its chores, the latest request with photos, and approve / send back.
struct GateDetailView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) var dismiss
    let kidId: String
    let slot: String
    @State var note = ""
    @State var askNote = false

    private var kid: KidView? { model.family?.kids.first { $0.id == kidId } }
    private var gate: GateDTO? { kid?.routine?.gates.first { $0.slot == slot } }

    var body: some View {
        List {
            if let g = gate {
                Section {
                    LabeledContent("Time", value: g.timeRange)
                    LabeledContent("Status") { GateStatusText(gate: g) }
                }
                Section("Chores") {
                    ForEach(g.chores) { c in
                        VStack(alignment: .leading, spacing: 2) {
                            Label(c.title, systemImage: c.done ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(c.done ? .green : .primary)
                            Text(([Routine.approvalTitle(c.approval), c.carried ? "carried from earlier" : nil, c.shared ? "shared" : nil] as [String?])
                                .compactMap { $0 }.joined(separator: " · "))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                if let sub = g.submission {
                    Section(sub.status == "pending" ? "Request" : "Latest request") {
                        ForEach(sub.items ?? [], id: \.choreId) { item in
                            VStack(alignment: .leading, spacing: 8) {
                                Text(item.title)
                                if item.duplicate == true {
                                    Label("Same photo as an earlier day", systemImage: "exclamationmark.triangle.fill")
                                        .font(.footnote).foregroundStyle(.orange)
                                }
                                if let key = item.photoKey {
                                    RemotePhoto(key: key)
                                        .frame(maxWidth: .infinity, minHeight: 220, maxHeight: 320)
                                        .clipShape(RoundedRectangle(cornerRadius: 12))
                                }
                            }
                            .padding(.vertical, 4)
                        }
                        if sub.status == "pending" {
                            Button {
                                Task { await model.decide(id: sub.id, approve: true); dismiss() }
                            } label: { Label("Approve and unlock", systemImage: "hand.thumbsup.fill") }
                            Button {
                                Task { await model.decide(id: sub.id, approve: true, bonus: AppModel.bonusMinutes); dismiss() }
                            } label: { Label("Approve +\(AppModel.bonusMinutes) min for a great attitude", systemImage: "star.fill") }
                            Button(role: .destructive) { askNote = true } label: { Label("Send back", systemImage: "arrow.uturn.backward") }
                        } else if sub.status == "approved" {
                            Text(sub.decidedBy == "Auto" ? "Unlocked on its own (self-check or photo)." : "Approved by \(sub.decidedBy ?? "a parent").")
                                .foregroundStyle(.secondary)
                            Button(role: .destructive) { askNote = true } label: {
                                Label("Send back and lock again", systemImage: "arrow.uturn.backward")
                            }
                        } else if let n = sub.note {
                            Text("Sent back: \(n)").foregroundStyle(.secondary)
                        }
                    }
                }
                let log = (kid?.routine?.log ?? []).filter { $0.slot == slot }
                if !log.isEmpty {
                    Section("Today's report") {
                        ForEach(log) { l in
                            HStack {
                                Text(l.title)
                                Spacer()
                                Text(l.status == "done" ? (l.late ? "Done late" : "Done") : "Missed")
                                    .foregroundStyle(l.status == "done" ? (l.late ? .orange : .green) : .red)
                                if l.penalty > 0 { Text("−\(l.penalty)m").foregroundStyle(.orange) }
                            }
                        }
                    }
                }
            } else {
                Text("This routine isn't on today.").foregroundStyle(.secondary)
            }
        }
        .navigationTitle("\(kid?.kid.name ?? "") · \(Routine.slotTitle(slot))")
        .refreshable { await model.refresh() }
        .alert("Send back", isPresented: $askNote) {
            TextField("What needs fixing?", text: $note)
            Button("Send back") {
                guard let sub = gate?.submission else { return }
                Task {
                    if sub.status == "pending" {
                        await model.decide(id: sub.id, approve: false, note: note)
                    } else {
                        await model.overrule(id: sub.id, approve: false, note: note)
                    }
                    dismiss()
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The routine opens again. Redoing it costs the late penalty.")
        }
    }
}

// MARK: - Parent: routine times and chores for one kid

struct RoutinesEditorView: View {
    @EnvironmentObject var model: AppModel
    let kidId: String
    @State private var dayType = "school"
    @State private var routines: [RoutineConfigDTO] = []
    @State private var loaded = false
    @State private var addingFor: String?
    @State private var familyPenalties = true
    @State private var late = 15
    @State private var missed = 30

    private var kid: KidView? { model.family?.kids.first { $0.id == kidId } }

    var body: some View {
        Form {
            Section {
                Picker("Day type", selection: $dayType) {
                    ForEach(Routine.dayTypes, id: \.self) { Text(Routine.dayTypeTitle($0)).tag($0) }
                }
                .pickerStyle(.segmented)
            } footer: {
                Text("Each day type has its own times. Holidays come from the no-school calendar in Settings, or from the Today menu on the home screen.")
            }

            ForEach(Routine.slots, id: \.self) { slot in
                RoutineSlotSection(slot: slot, dayType: dayType, routines: $routines,
                                   chores: (kid?.routineChores ?? []).filter { $0.slot == slot && ($0.dayTypes ?? Routine.dayTypes).contains(dayType) },
                                   onAdd: { addingFor = slot })
            }

            Section {
                ActionButton(title: "Save times", systemImage: "checkmark") {
                    Task { await model.setRoutines(kidId: kidId, routines) }
                }
            } footer: {
                Text("Pause and Bedtime always win over a routine. Shared chores like dishes and trash are set up once for everyone, from the Today menu on the home screen.")
            }

            Section {
                Toggle("Use the family amounts", isOn: $familyPenalties)
                if !familyPenalties {
                    Stepper("Late: \(late) min", value: $late, in: 0...120, step: 5)
                    Stepper("Missed: \(missed) min", value: $missed, in: 0...120, step: 5)
                }
                ActionButton(title: "Save penalties", systemImage: "minus.circle", prominent: false) {
                    Task { await model.setPenalties(kidId: kidId, late: familyPenalties ? nil : late, missed: familyPenalties ? nil : missed) }
                }
            } header: {
                Text("Penalties for \(kid?.kid.name ?? "this kid")")
            } footer: {
                Text("Screen time taken off the day when a chore is done at a later routine (late) or never done (missed). It never goes below zero.")
            }
        }
        .navigationTitle("\(kid?.kid.name ?? "Kid")'s routines")
        .onAppear {
            guard !loaded else { return }
            loaded = true
            routines = kid?.routines ?? []
            if let today = kid?.routine?.dayType ?? model.family?.routines?.dayType { dayType = today }
            let p = kid?.penalties
            familyPenalties = p?.late == nil && p?.missed == nil
            late = p?.late ?? model.family?.settings.penaltyLateMinutes ?? 15
            missed = p?.missed ?? model.family?.settings.penaltyMissedMinutes ?? 30
        }
        .sheet(item: Binding(get: { addingFor.map { SlotRef(slot: $0) } }, set: { addingFor = $0?.slot })) { ref in
            NewRoutineChoreSheet(kidId: kidId, slot: ref.slot, dayType: dayType)
        }
    }
}

private struct SlotRef: Identifiable { let slot: String; var id: String { slot } }

private struct RoutineSlotSection: View {
    @EnvironmentObject var model: AppModel
    let slot: String
    let dayType: String
    @Binding var routines: [RoutineConfigDTO]
    let chores: [ChoreDTO]
    let onAdd: () -> Void

    private var index: Int? { routines.firstIndex { $0.slot == slot && $0.dayType == dayType } }

    private var on: Binding<Bool> {
        Binding(get: { index.map { routines[$0].enabled } ?? false }, set: { v in
            if let i = index { routines[i].enabled = v; return }
            guard v else { return }
            routines.append(slot == "evening"
                ? RoutineConfigDTO(slot: slot, dayType: dayType, start: nil, beforeBedtime: 180, deadline: nil, enabled: true)
                : RoutineConfigDTO(slot: slot, dayType: dayType, start: slot == "morning" ? (dayType == "school" ? "06:15" : "08:00") : "15:30",
                                   beforeBedtime: nil, deadline: slot == "morning" && dayType == "school" ? "07:15" : nil, enabled: true))
        })
    }

    private var anchored: Binding<Bool> {
        Binding(get: { index.map { routines[$0].start == nil } ?? false }, set: { v in
            guard let i = index else { return }
            if v { routines[i].start = nil; routines[i].beforeBedtime = routines[i].beforeBedtime ?? 180 }
            else { routines[i].start = routines[i].start ?? "18:00" }
        })
    }

    private func time(_ key: WritableKeyPath<RoutineConfigDTO, String?>, _ fallback: String) -> Binding<Date> {
        Binding(get: {
            let s = index.flatMap { routines[$0][keyPath: key] } ?? fallback
            return Calendar.current.date(from: FamilyState.components(s) ?? DateComponents(hour: 7, minute: 0)) ?? .now
        }, set: { d in
            guard let i = index else { return }
            let c = Calendar.current.dateComponents([.hour, .minute], from: d)
            routines[i][keyPath: key] = String(format: "%02d:%02d", c.hour ?? 0, c.minute ?? 0)
        })
    }

    private var hasDeadline: Binding<Bool> {
        Binding(get: { index.map { routines[$0].deadline != nil } ?? false }, set: { v in
            guard let i = index else { return }
            routines[i].deadline = v ? (routines[i].deadline ?? "07:15") : nil
        })
    }

    private var beforeBedtime: Binding<Int> {
        Binding(get: { index.flatMap { routines[$0].beforeBedtime } ?? 180 }, set: { v in
            if let i = index { routines[i].beforeBedtime = v }
        })
    }

    var body: some View {
        Section {
            Toggle("On \(Routine.dayTypeTitle(dayType).lowercased())s", isOn: on)
            if on.wrappedValue {
                if slot == "evening" {
                    Toggle("Start before bedtime", isOn: anchored)
                }
                if anchored.wrappedValue {
                    Stepper("\(beforeBedtime.wrappedValue / 60)h \(beforeBedtime.wrappedValue % 60)m before bedtime",
                            value: beforeBedtime, in: 30...360, step: 15)
                } else {
                    DatePicker("Starts", selection: time(\.start, "07:00"), displayedComponents: .hourAndMinute)
                }
                Toggle("Deadline", isOn: hasDeadline)
                if hasDeadline.wrappedValue {
                    DatePicker("Closes", selection: time(\.deadline, "07:15"), displayedComponents: .hourAndMinute)
                }
            }
            ForEach(chores) { c in
                NavigationLink {
                    RoutineChoreEditor(choreId: c.id)
                } label: {
                    VStack(alignment: .leading) {
                        Text(c.title)
                        Text("\(Routine.approvalTitle(c.approval ?? "parent")) · \(c.carry == false ? "expires" : "carries forward")")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .onDelete { idx in for i in idx { Task { await model.deleteChore(chores[i]) } } }
            Button(action: onAdd) { Label("Add a chore", systemImage: "plus") }
        } header: {
            Text(Routine.slotTitle(slot))
        } footer: {
            if on.wrappedValue && !hasDeadline.wrappedValue {
                Text("No deadline: open until the next routine starts, or bedtime.")
            } else if on.wrappedValue && slot == "morning" && dayType == "school" {
                Text("On school days the phone opens at the deadline. Unfinished chores that carry forward move to after school.")
            }
        }
    }
}

struct NewRoutineChoreSheet: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let kidId: String
    let slot: String
    let dayType: String
    @State private var title = ""
    @State private var approval = "self"
    @State private var carry = true
    @State private var dayTypes: Set<String> = []

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    let picks = (model.family?.settings ?? Settings(photoProof: false, aiMode: "off", aiWaitMinutes: 15)).choresToPick
                    if !picks.isEmpty {
                        Picker("Standard chore", selection: $title) {
                            Text("Choose…").tag("")
                            ForEach(picks, id: \.self) { Text($0).tag($0) }
                        }
                    }
                    TextField("Or type a chore", text: $title)
                }
                RoutineChoreOptions(approval: $approval, carry: $carry, dayTypes: $dayTypes)
            }
            .navigationTitle("\(Routine.slotTitle(slot)) chore")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") {
                        let t = title.trimmingCharacters(in: .whitespaces)
                        Task {
                            await model.addRoutineChore(kidId: kidId, title: t, slot: slot, approval: approval, carry: carry,
                                                        dayTypes: Routine.dayTypes.filter { dayTypes.contains($0) })
                            dismiss()
                        }
                    }
                    .disabled(title.trimmingCharacters(in: .whitespaces).isEmpty || dayTypes.isEmpty)
                }
            }
            .onAppear { if dayTypes.isEmpty { dayTypes = [dayType] } }
        }
    }
}

/// Approval tier, carry forward, and which day types — shared by kid chores and shared chores.
struct RoutineChoreOptions: View {
    @Binding var approval: String
    @Binding var carry: Bool
    @Binding var dayTypes: Set<String>

    var body: some View {
        Section {
            Picker("How it's checked", selection: $approval) {
                ForEach(Routine.approvals, id: \.self) { Text(Routine.approvalTitle($0)).tag($0) }
            }
        } footer: { Text(Routine.approvalHelp(approval)) }
        Section {
            Toggle("Carries forward if missed", isOn: $carry)
        } footer: {
            Text(carry ? "Not done by the deadline: it moves to the next routine today and costs the late penalty once done."
                       : "Not done by the deadline: it expires and counts as missed.")
        }
        Section("Days") {
            ForEach(Routine.dayTypes, id: \.self) { d in
                Toggle(Routine.dayTypeTitle(d), isOn: Binding(
                    get: { dayTypes.contains(d) },
                    set: { if $0 { dayTypes.insert(d) } else { dayTypes.remove(d) } }))
            }
        }
    }
}

struct RoutineChoreEditor: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let choreId: String
    @State private var approval = "parent"
    @State private var carry = true
    @State private var dayTypes: Set<String> = []
    @State private var loaded = false

    private var chore: ChoreDTO? { model.family?.kids.lazy.compactMap { $0.routineChores?.first { $0.id == choreId } }.first }

    var body: some View {
        Form {
            RoutineChoreOptions(approval: $approval, carry: $carry, dayTypes: $dayTypes)
            Section {
                ActionButton(title: "Save", systemImage: "checkmark") {
                    guard let c = chore else { return }
                    Task {
                        await model.updateRoutineChore(c, approval: approval, carry: carry,
                                                       dayTypes: Routine.dayTypes.filter { dayTypes.contains($0) })
                        dismiss()
                    }
                }
                .disabled(dayTypes.isEmpty)
                Button("Delete chore", role: .destructive) {
                    guard let c = chore else { return }
                    Task { await model.deleteChore(c); dismiss() }
                }
            }
        }
        .navigationTitle(chore?.title ?? "Chore")
        .onAppear {
            guard !loaded, let c = chore else { return }
            loaded = true
            approval = c.approval ?? "parent"
            carry = c.carry ?? true
            dayTypes = Set(c.dayTypes ?? Routine.dayTypes)
        }
    }
}

// MARK: - Parent: today's day type and shared chores (home screen)

struct TodayRoutineSection: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        if let r = model.family?.routines {
            Section {
                Menu {
                    Button("Automatic") { Task { await model.setDayType(nil) } }
                    ForEach(Routine.dayTypes, id: \.self) { d in
                        Button(Routine.dayTypeTitle(d)) { Task { await model.setDayType(d) } }
                    }
                } label: {
                    LabeledContent("Today", value: "\(Routine.dayTypeTitle(r.dayType))\(r.dayTypeSource == "override" ? " (set by you)" : "")")
                }
                NavigationLink {
                    SharedChoresView()
                } label: {
                    LabeledContent("Shared chores", value: r.shared.isEmpty ? "None" : "\(r.shared.count)")
                }
                NavigationLink {
                    ChoreChartView()
                } label: {
                    let nobody = model.family.map { ChoreChart.build($0).chart.unassigned.count } ?? 0
                    LabeledContent("Chore chart") {
                        if nobody > 0 {
                            Text("\(nobody) with nobody").foregroundStyle(.orange)
                        } else {
                            Text("Who does what")
                        }
                    }
                }
            } header: {
                Text("Routines")
            } footer: {
                if let note = r.dayTypeNote, r.dayTypeSource == "calendar" {
                    Text("No school today: \(note).")
                } else {
                    Text("Snow day or sick day? Change today's day type and every kid's routines follow.")
                }
            }
        }
    }
}

struct SharedChoresView: View {
    @EnvironmentObject var model: AppModel
    @State private var editing: SharedChoreDTO?
    @State private var isNew = false

    private var kids: [KidView] { model.family?.kids ?? [] }
    private func name(_ id: String?) -> String { kids.first { $0.id == id }?.kid.name ?? "Nobody" }

    var body: some View {
        List {
            Section {
                ForEach(model.family?.routines?.shared ?? []) { c in
                    HStack {
                        Button {
                            isNew = false
                            editing = c
                        } label: {
                            VStack(alignment: .leading) {
                                Text(c.title).foregroundStyle(.primary)
                                Text("\(Routine.slotTitle(c.slot)) · \(Routine.approvalTitle(c.approval))")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        Menu {
                            ForEach(kids.filter { c.kidIds.contains($0.id) }) { k in
                                Button(k.kid.name) { Task { await model.swapShared(c, to: k.id) } }
                            }
                            if c.swapped {
                                Button("Back to the rotation") { Task { await model.swapShared(c, to: nil) } }
                            }
                        } label: {
                            Text("\(name(c.today))\(c.swapped ? " (swapped)" : "")")
                        }
                    }
                }
                Button {
                    isNew = true
                    editing = SharedChoreDTO(id: "", title: "", slot: "evening", dayTypes: Routine.dayTypes, approval: "photo",
                                             carry: true, kidIds: kids.map(\.id), today: nil, swapped: false)
                } label: {
                    Label("Add a shared chore", systemImage: "plus")
                }
            } header: {
                Text("Today")
            } footer: {
                Text("Shared chores rotate between the kids every Monday, so each kid knows whose turn it is. With two shared chores, the same kid never has both in one week. Tap a name to swap today only (gymnastics night, a sick day).")
            }
        }
        .navigationTitle("Shared chores")
        .refreshable { await model.refresh() }
        .sheet(item: $editing) { c in SharedChoreEditor(chore: c, isNew: isNew) }
    }
}

struct SharedChoreEditor: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State var chore: SharedChoreDTO
    let isNew: Bool
    @State private var dayTypes: Set<String> = []

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Chore (e.g. Dishes)", text: $chore.title)
                    Picker("Routine", selection: $chore.slot) {
                        ForEach(Routine.slots, id: \.self) { Text(Routine.slotTitle($0)).tag($0) }
                    }
                }
                RoutineChoreOptions(approval: $chore.approval, carry: $chore.carry, dayTypes: $dayTypes)
                Section {
                    ForEach(model.family?.kids ?? []) { k in
                        Toggle(k.kid.name, isOn: Binding(
                            get: { chore.kidIds.contains(k.id) },
                            set: { on in
                                if on { chore.kidIds.append(k.id) } else { chore.kidIds.removeAll { $0 == k.id } }
                            }))
                    }
                } header: {
                    Text("Rotates between")
                } footer: {
                    Text("Each kid needs that routine turned on for the day to see the chore.")
                }
                if !isNew {
                    Section {
                        Button("Delete shared chore", role: .destructive) {
                            Task { await model.deleteShared(chore); dismiss() }
                        }
                    }
                }
            }
            .navigationTitle(isNew ? "New shared chore" : chore.title)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        var c = chore
                        c.title = c.title.trimmingCharacters(in: .whitespaces)
                        c.dayTypes = Routine.dayTypes.filter { dayTypes.contains($0) }
                        let order = (model.family?.kids ?? []).map(\.id)
                        c.kidIds = order.filter { c.kidIds.contains($0) }
                        Task { await model.saveShared(c, isNew: isNew); dismiss() }
                    }
                    .disabled(chore.title.trimmingCharacters(in: .whitespaces).isEmpty || chore.kidIds.isEmpty || dayTypes.isEmpty)
                }
            }
            .onAppear { if dayTypes.isEmpty { dayTypes = Set(chore.dayTypes) } }
        }
    }
}

// MARK: - Parent settings: no-school calendar and penalties

struct RoutineSettingsSection: View {
    @Binding var settings: Settings

    var body: some View {
        Section {
            TextField("No-school calendar link (https:// or webcal://)", text: Binding(
                get: { settings.noSchoolIcsUrl ?? "" }, set: { settings.noSchoolIcsUrl = $0 }))
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Stepper("Late chore: −\(settings.penaltyLateMinutes ?? 15) min",
                    value: Binding(get: { settings.penaltyLateMinutes ?? 15 }, set: { settings.penaltyLateMinutes = $0 }), in: 0...120, step: 5)
            Stepper("Missed chore: −\(settings.penaltyMissedMinutes ?? 30) min",
                    value: Binding(get: { settings.penaltyMissedMinutes ?? 30 }, set: { settings.penaltyMissedMinutes = $0 }), in: 0...120, step: 5)
        } header: {
            Text("Routines")
        } footer: {
            Text("All-day events on the calendar count as no-school days (holiday routines). Penalties come off the day's screen time; each kid can have their own amounts.")
        }
    }
}
