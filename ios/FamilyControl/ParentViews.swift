import FamilyControls
import SwiftUI

struct ParentHomeView: View {
    @EnvironmentObject var model: AppModel
    @State private var showSettings = false
    @State private var addingKid = false
    @State private var newKid = ""

    var body: some View {
        NavigationStack {
            List {
                if let red = model.family?.health?.red, !red.isEmpty {
                    Section("Needs a look") {
                        ForEach(red) { item in
                            VStack(alignment: .leading, spacing: 4) {
                                Label(item.title, systemImage: item.safety == true ? "cross.case.fill" : "exclamationmark.triangle.fill")
                                    .foregroundStyle(.red)
                                Text(item.detail).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }

                Section {
                    PauseBar()
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                }

                Section {
                    if model.anyDayPass {
                        Button("End Day Pass for everyone", role: .destructive) { Task { await model.endDayPass() } }
                    } else {
                        DayPassMenu(title: "Day Pass for everyone", kidId: nil)
                    }
                } footer: {
                    Text("For sick days, trips, and special days: no chores needed today. Chores and limits come back tomorrow.")
                }

                if !model.pendingRequests.isEmpty || !model.pendingRoutineRequests.isEmpty || !model.pendingAnytime.isEmpty {
                    Section("Waiting for you") {
                        ForEach(model.pendingRequests, id: \.1.id) { kid, sub in
                            NavigationLink {
                                RequestView(kid: kid, sub: sub)
                            } label: {
                                Label("\(kid.kid.name) finished chores", systemImage: "bell.badge.fill")
                                    .foregroundStyle(.blue)
                            }
                        }
                        ForEach(model.pendingRoutineRequests, id: \.1.submission?.id) { kid, gate in
                            NavigationLink {
                                GateDetailView(kidId: kid.id, slot: gate.slot)
                            } label: {
                                Label("\(kid.kid.name): \(gate.title.lowercased()) chores", systemImage: "bell.badge.fill")
                                    .foregroundStyle(.blue)
                            }
                        }
                        ForEach(model.pendingAnytime, id: \.1.id) { kid, req in
                            AnytimeRequestRow(kidName: kid.kid.name, request: req)
                        }
                    }
                }

                TodayRoutineSection()

                Section {
                    ForEach(model.family?.kids ?? []) { k in
                        NavigationLink {
                            KidDetailView(kidId: k.id)
                        } label: {
                            KidRow(view: k)
                        }
                        .swipeActions(edge: .trailing) {
                            if k.approved {
                                Button { Task { await model.setLocked(k.kid, locked: true) } } label: {
                                    Label("Chores lock", systemImage: "checklist")
                                }
                                .tint(.red)
                            } else {
                                Button { Task { await model.setLocked(k.kid, locked: false) } } label: {
                                    Label("Unlock", systemImage: "lock.open.fill")
                                }
                                .tint(.green)
                            }
                        }
                    }
                    Button {
                        addingKid = true
                    } label: {
                        Label("Add a kid", systemImage: "plus")
                    }
                } header: {
                    Text("Kids")
                } footer: {
                    Text("Swipe left on a kid to lock until chores are done, or to unlock without chores.")
                }

                if let err = model.lastError {
                    Section { Text(err).foregroundStyle(.red) }
                }
            }
            .navigationTitle("Family Control")
            .refreshable { await model.refresh() }
            .task { await model.refresh() }
            .toolbar {
                Button {
                    showSettings = true
                } label: {
                    Label("Settings", systemImage: "gearshape")
                }
            }
            .sheet(isPresented: $showSettings) { ParentSettingsView() }
            .alert("Add a kid", isPresented: $addingKid) {
                TextField("Name", text: $newKid)
                Button("Add") {
                    let name = newKid
                    newKid = ""
                    Task { await model.addKid(name) }
                }
                Button("Cancel", role: .cancel) { newKid = "" }
            }
        }
    }
}

struct KidRow: View {
    let view: KidView

    var body: some View {
        let (text, color): (String, Color) = {
            // Same order as the kid's device: bedtime wins over everything but a Day Pass that skips it.
            if view.inBedtime() { return ("Bedtime", .indigo) }
            if view.pause.isActive { return ("Paused", .orange) }
            if view.pause.isCountingDown, let at = view.pause.fromDate {
                return ("Locks at \(at.formatted(date: .omitted, time: .shortened))", .orange)
            }
            if view.dayPass?.active == true { return ("Day Pass", .purple) }
            // Today's screen time used up, as the kid's devices last reported: the phone, the PC and
            // iPad pool, or both.
            let phoneUp = view.screenTime?.minutesLeft == 0
            let screensUp = view.screenTime?.screens?.minutesLeft == 0
            let timeUp = phoneUp || screensUp
            let upText = phoneUp && screensUp ? "Screen time up"
                : phoneUp ? (view.screenTime?.screens == nil ? "Screen time up" : "Phone time up") : "PC and iPad time up"
            if let r = view.routine, r.on {
                guard let g = r.gates.first(where: { $0.slot == r.current }) else {
                    return timeUp ? (upText, .gray) : ("Unlocked", .green)
                }
                return g.status == "pending" ? ("Waiting for you", .blue) : ("\(g.title) chores due", .red)
            }
            if view.approved { return timeUp ? (upText, .gray) : ("Unlocked", .green) }
            if view.submission?.status == "pending" { return ("Waiting for you", .blue) }
            if view.submission?.status == "sent_back" { return ("Sent back", .orange) }
            return ("Chores due", .red)
        }()
        HStack {
            Text(view.kid.name).font(.headline)
            Spacer()
            Text(text)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(color)
        }
    }
}

/// Lock Now, Lock In (a countdown), and the controls for a running countdown or pause.
struct PauseBar: View {
    @EnvironmentObject var model: AppModel
    @State private var askCustom = false
    @State private var customMinutes = ""

    var body: some View {
        VStack(spacing: 10) {
            if let end = model.countdownEnd {
                VStack(spacing: 4) {
                    Text("Screens lock in").font(.subheadline)
                    Text(timerInterval: Date.now...max(end, .now), countsDown: true)
                        .font(.system(size: 40, weight: .bold, design: .rounded))
                        .monospacedDigit()
                }
                .frame(maxWidth: .infinity)
                .padding()
                .background(.orange.opacity(0.15), in: RoundedRectangle(cornerRadius: 14))
                HStack {
                    Button {
                        Task { await model.extendCountdown() }
                    } label: {
                        Label("+5 min", systemImage: "plus.circle.fill").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    Button(role: .destructive) {
                        Task { await model.resume() }
                    } label: {
                        Label("Cancel", systemImage: "xmark.circle.fill").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                }
                .controlSize(.large)
            } else if model.anyPaused {
                Button {
                    Task { await model.resume() }
                } label: {
                    Label("Resume screens", systemImage: "play.circle.fill").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(.green)
                .controlSize(.large)
            } else {
                HStack(spacing: 10) {
                    Menu {
                        Button("For 30 minutes") { Task { await model.pause(minutes: 30) } }
                        Button("For 1 hour") { Task { await model.pause(minutes: 60) } }
                        Button("Until I resume") { Task { await model.pause(minutes: nil) } }
                    } label: {
                        tile("Lock Now", "lock.fill", .red)
                    }
                    Menu {
                        ForEach([5, 10, 15, 30], id: \.self) { m in
                            Button("In \(m) minutes") { Task { await model.pause(minutes: nil, inMinutes: m) } }
                        }
                        Button("Custom…") { askCustom = true }
                    } label: {
                        tile("Lock In…", "timer", .orange)
                    }
                }
            }
        }
        .alert("Lock in how many minutes?", isPresented: $askCustom) {
            TextField("Minutes", text: $customMinutes).keyboardType(.numberPad)
            Button("Start") {
                if let m = Int(customMinutes), m > 0 { Task { await model.pause(minutes: nil, inMinutes: min(m, 240)) } }
                customMinutes = ""
            }
            Button("Cancel", role: .cancel) { customMinutes = "" }
        } message: {
            Text("Kids get a warning now and 1 minute before. Screens stay locked until you resume.")
        }
    }

    private func tile(_ title: String, _ symbol: String, _ color: Color) -> some View {
        VStack(spacing: 6) {
            Image(systemName: symbol).font(.title2)
            Text(title).font(.headline)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 14)
        .background(color, in: RoundedRectangle(cornerRadius: 14))
        .foregroundStyle(.white)
    }
}

/// Day Pass: no chores today, optionally no bedtime tonight.
struct DayPassMenu: View {
    @EnvironmentObject var model: AppModel
    let title: String
    let kidId: String?

    var body: some View {
        Menu {
            Button("No chores today") { Task { await model.dayPass(kidId: kidId, skipBedtime: false) } }
            Button("No chores, and skip bedtime tonight") { Task { await model.dayPass(kidId: kidId, skipBedtime: true) } }
        } label: {
            Label(title, systemImage: "ticket.fill").foregroundStyle(.purple)
        }
    }
}

// MARK: - A kid's chore request

struct RequestView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let kid: KidView
    let sub: Submission
    @State private var note = ""
    @State private var askNote = false

    var body: some View {
        List {
            Section("Chores") {
                ForEach(sub.items, id: \.choreId) { item in
                    VStack(alignment: .leading, spacing: 8) {
                        Label(item.title, systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                        if item.duplicate == true {
                            Label("Same photo as an earlier day", systemImage: "exclamationmark.triangle.fill")
                                .font(.footnote).foregroundStyle(.orange)
                        }
                        if let key = item.photoKey {
                            RemotePhoto(key: key)
                                .frame(maxWidth: .infinity, minHeight: 220, maxHeight: 320)
                                .clipShape(RoundedRectangle(cornerRadius: 12))
                        }
                        if item.photoKey != nil, let ref = model.referencePhoto(choreId: item.choreId) {
                            DoneRightThumb(key: ref)
                        }
                        if let ai = sub.ai?.first(where: { $0.choreId == item.choreId }), let reason = ai.reason {
                            Label("AI: \(reason)", systemImage: "sparkles").font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
            if sub.status == "pending" {
                Section {
                    Button {
                        Task {
                            await model.decide(sub, approve: true)
                            dismiss()
                        }
                    } label: {
                        Label("Approve and unlock", systemImage: "hand.thumbsup.fill")
                    }
                    Button {
                        Task {
                            await model.decide(sub, approve: true, bonus: AppModel.bonusMinutes)
                            dismiss()
                        }
                    } label: {
                        Label("Approve +\(AppModel.bonusMinutes) min for a great attitude", systemImage: "star.fill")
                    }
                    Button(role: .destructive) {
                        askNote = true
                    } label: {
                        Label("Send back", systemImage: "arrow.uturn.backward")
                    }
                }
            } else {
                Section {
                    Text("\(sub.status == "approved" ? "Approved" : "Sent back") by \(sub.decidedBy ?? "someone")")
                    if let n = sub.note { Text(n).foregroundStyle(.secondary) }
                    Button(sub.status == "approved" ? "Overrule: send back and lock" : "Overrule: approve") {
                        Task {
                            await model.overrule(sub, approve: sub.status != "approved")
                            dismiss()
                        }
                    }
                }
            }
        }
        .navigationTitle(kid.kid.name)
        .alert("Send back", isPresented: $askNote) {
            TextField("What needs fixing?", text: $note)
            Button("Send back") {
                Task {
                    await model.decide(sub, approve: false, note: note)
                    dismiss()
                }
            }
            Button("Cancel", role: .cancel) {}
        }
    }
}

// MARK: - One kid

struct KidDetailView: View {
    @EnvironmentObject var model: AppModel
    let kidId: String
    @State private var bedStart = Date()
    @State private var bedEnd = Date()
    @State private var weekendDifferent = false
    @State private var wkStart = Date()
    @State private var wkEnd = Date()
    @State private var code: CodeResponse?

    private var view: KidView? { model.family?.kids.first { $0.id == kidId } }

    var body: some View {
        List {
            if let v = view {
                Section("Today") {
                    KidRow(view: v)
                    if let sub = v.submission {
                        NavigationLink("Latest request") { RequestView(kid: v, sub: sub) }
                    }
                    if v.approved {
                        Button("Lock until chores are done", role: .destructive) { Task { await model.setLocked(v.kid, locked: true) } }
                    } else {
                        Button("Unlock now (no chores needed)") { Task { await model.setLocked(v.kid, locked: false) } }
                    }
                    if v.pause.isActive || v.pause.isCountingDown {
                        Button(v.pause.isCountingDown ? "Cancel the countdown" : "Resume \(v.kid.name)'s screens") {
                            Task { await model.resume(kidId: v.id) }
                        }
                        if v.pause.isCountingDown {
                            Button("Add 5 minutes") { Task { await model.extendCountdown(kidId: v.id) } }
                        }
                    } else {
                        Menu("Lock \(v.kid.name)…") {
                            Button("Now, for 30 minutes") { Task { await model.pause(minutes: 30, kidId: v.id) } }
                            Button("Now, until I resume") { Task { await model.pause(minutes: nil, kidId: v.id) } }
                            ForEach([5, 10, 15, 30], id: \.self) { m in
                                Button("In \(m) minutes") { Task { await model.pause(minutes: nil, inMinutes: m, kidId: v.id) } }
                            }
                        }
                    }
                    if v.dayPass?.active == true {
                        Button("End \(v.kid.name)'s Day Pass", role: .destructive) { Task { await model.endDayPass(kidId: v.id) } }
                    } else {
                        DayPassMenu(title: "Day Pass for \(v.kid.name)", kidId: v.id)
                    }
                    if v.screenTime == nil, let bonus = v.bonusMinutes, bonus > 0 {
                        Label("\(bonus) bonus minutes today", systemImage: "star.fill").foregroundStyle(.yellow)
                    }
                }

                KidScreenTimeSection(view: v)

                ParentRoutineSection(view: v)

                KidAnytimeChoresSection(view: v)

                KidAppsSection(view: v)

                Section {
                    DatePicker("Lights out", selection: $bedStart, displayedComponents: .hourAndMinute)
                    DatePicker("Unlock time", selection: $bedEnd, displayedComponents: .hourAndMinute)
                    Toggle("Different on weekends", isOn: $weekendDifferent)
                    if weekendDifferent {
                        DatePicker("Fri & Sat lights out", selection: $wkStart, displayedComponents: .hourAndMinute)
                        DatePicker("Sat & Sun unlock time", selection: $wkEnd, displayedComponents: .hourAndMinute)
                    }
                } header: {
                    Text(weekendDifferent ? "Bedtime: school nights (Sun–Thu)" : "Bedtime")
                } footer: {
                    Text("A warning shows \(Schedules.windDownMinutes) minutes before lights out. Chores, routine times, and bedtime reminders are all in the chore chart.")
                }
                Section {
                    ActionButton(title: "Save bedtime", systemImage: "moon.fill") { Task { await saveBedtime() } }
                }

                Section {
                    ActionButton(title: "Add a device for \(v.kid.name)", systemImage: "iphone.badge.plus", prominent: false) {
                        Task { code = await model.makeCode(kidId: kidId) }
                    }
                } footer: {
                    Text("Shows a code to type into Family Control on the kid's iPhone or iPad. It works once, for 15 minutes.")
                }
            }
        }
        .navigationTitle(view?.kid.name ?? "Kid")
        .refreshable { await model.refresh() }
        .onAppear {
            if let v = view {
                bedStart = date(v.kid.bedtimeStart ?? "20:30")
                bedEnd = date(v.kid.bedtimeEnd ?? "06:30")
                weekendDifferent = v.kid.weekendBedtimeStart != nil || v.kid.weekendBedtimeEnd != nil
                wkStart = date(v.kid.weekendBedtimeStart ?? v.kid.bedtimeStart ?? "20:30")
                wkEnd = date(v.kid.weekendBedtimeEnd ?? v.kid.bedtimeEnd ?? "06:30")
            }
        }
        .sheet(item: $code) { c in CodeSheet(code: c, title: "Pair \(view?.kid.name ?? "a kid")'s device") }
    }

    private func saveBedtime() async {
        await model.setBedtime(kidId: kidId, start: hhmm(bedStart), end: hhmm(bedEnd),
                               weekend: weekendDifferent ? (hhmm(wkStart), hhmm(wkEnd)) : nil)
    }

    private func hhmm(_ d: Date) -> String {
        let c = Calendar.current.dateComponents([.hour, .minute], from: d)
        return String(format: "%02d:%02d", c.hour ?? 0, c.minute ?? 0)
    }

    private func date(_ s: String) -> Date {
        Calendar.current.date(from: FamilyState.components(s) ?? DateComponents(hour: 20, minute: 30)) ?? .now
    }
}

// MARK: - Anytime chores (optional extras that earn screen time)

/// The section starts as one button, "Add anytime chores". Each chore has its own minutes, earned
/// when a parent approves it. They show on the kid's devices but never count toward unlocking.
struct KidAnytimeChoresSection: View {
    @EnvironmentObject var model: AppModel
    let view: KidView
    @State private var open = false
    @State private var adding = false

    static let choices = [5, 10, 15, 20, 30, 45, 60]

    var body: some View {
        if let any = view.anytime {
            if any.chores.isEmpty && !open {
                Section {
                    Button { open = true; adding = true } label: {
                        Label("Add anytime chores", systemImage: "plus.circle.fill")
                    }
                    .sheet(isPresented: $adding) { AddAnytimeChoreSheet(kidId: view.id, kidName: view.kid.name) }
                } footer: {
                    Text("Optional extra chores \(view.kid.name) can do any time to earn more screen time. They aren't needed to unlock.")
                }
            } else {
                Section {
                    ForEach(any.chores) { c in
                        Picker(selection: Binding(get: { c.minutes }, set: { m in Task { await model.setAnytimeMinutes(c, m) } })) {
                            ForEach(Self.choices.contains(c.minutes) ? Self.choices : (Self.choices + [c.minutes]).sorted(), id: \.self) { m in
                                Text("+\(m) min").tag(m)
                            }
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(c.title)
                                if let t = c.today {
                                    Text(Self.statusText(t)).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                    .onDelete { idx in
                        let gone = idx.map { any.chores[$0] }
                        Task { for c in gone { await model.deleteAnytime(c) } }
                    }
                    Button { adding = true } label: {
                        Label("Add an anytime chore", systemImage: "plus")
                    }
                    .sheet(isPresented: $adding) { AddAnytimeChoreSheet(kidId: view.id, kidName: view.kid.name) }
                    if any.earnedMinutes > 0 {
                        LabeledContent("Earned today", value: "+\(any.earnedMinutes) min")
                    }
                } header: {
                    Text("Anytime chores (optional)")
                } footer: {
                    Text("These show on \(view.kid.name)'s devices but aren't needed to unlock or to send chores for approval. When \(view.kid.name) taps “I did it”, you approve it here or from the notification, and its minutes add to both the phone and the PC and iPad time today. Each one can be earned once a day. Swipe left to remove one.")
                }
            }
        }
    }

    static func statusText(_ t: AnytimeDoneDTO) -> String {
        switch t.status {
        case "pending": return "Done today, waiting for you"
        case "approved": return "Earned today\(t.decidedBy.map { ", approved by \($0)" } ?? "")"
        default: return "Sent back today"
        }
    }
}

private struct AddAnytimeChoreSheet: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let kidId: String
    let kidName: String
    @State private var title = ""
    @State private var minutes = 15

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Chore, like Vacuum the car", text: $title)
                    Picker("Earns", selection: $minutes) {
                        ForEach(KidAnytimeChoresSection.choices, id: \.self) { m in Text("+\(m) min").tag(m) }
                    }
                } footer: {
                    Text("\(kidName) earns these minutes of screen time when you approve it. It isn't needed to unlock.")
                }
            }
            .navigationTitle("Anytime chore")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") {
                        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
                        Task {
                            await model.addAnytime(kidId: kidId, title: t, minutes: minutes)
                            dismiss()
                        }
                    }
                    .disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }
}

/// An anytime chore waiting for a parent, in "Waiting for you": approve or send back in place.
struct AnytimeRequestRow: View {
    @EnvironmentObject var model: AppModel
    let kidName: String
    let request: AnytimeDoneDTO
    @State private var askNote = false
    @State private var note = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("\(kidName): \(request.title) (+\(request.minutes) min)", systemImage: "sparkles")
                .foregroundStyle(.blue)
            HStack {
                Button { Task { await model.decideAnytime(id: request.id, approve: true) } } label: {
                    Label("Approve", systemImage: "hand.thumbsup.fill")
                }
                .buttonStyle(.borderedProminent)
                Button(role: .destructive) { askNote = true } label: {
                    Label("Send back", systemImage: "arrow.uturn.backward")
                }
                .buttonStyle(.bordered)
            }
            .controlSize(.small)
        }
        .alert("Send back", isPresented: $askNote) {
            TextField("What needs fixing?", text: $note)
            Button("Send back") { Task { await model.decideAnytime(id: request.id, approve: false, note: note) } }
            Button("Cancel", role: .cancel) {}
        }
    }
}

// MARK: - Apps that lock, set from the parent phone

/// Standard screen time: how long the apps that lock stay open each day once chores are done, in two
/// pools: the phone, and the iPad and Windows PC together (server/src/pools.ts).
struct KidScreenTimeSection: View {
    @EnvironmentObject var model: AppModel
    let view: KidView

    private static let choices = [0, 30, 45, 60, 90, 120, 180, 240]

    var body: some View {
        if let t = view.screenTime {
            Section {
                minutesPicker(t.screens == nil ? "Each day" : "Phone each day", t.dailyMinutes) { m in
                    await model.setDailyMinutes(kidId: view.id, m)
                }
                if let allowance = t.allowance {
                    LabeledContent(t.screens == nil ? "Today" : "Phone today", value: "\(allowance) min")
                    if let extra = t.phone?.extraMinutes, extra > 0 {
                        LabeledContent("Added to the phone", value: "+\(extra) min")
                    }
                    LabeledContent("Used", value: used(t.usedMinutes, t.usedAt))
                }
                if let s = t.screens {
                    minutesPicker("PC and iPad each day", s.dailyMinutes) { m in
                        await model.setScreensMinutes(kidId: view.id, m)
                    }
                    if let allowance = s.allowance {
                        LabeledContent("PC and iPad today", value: "\(allowance) min")
                        if s.extraMinutes > 0 {
                            LabeledContent("Added to the PC and iPad", value: "+\(s.extraMinutes) min")
                        }
                        LabeledContent("Used", value: screensUsed(s))
                    }
                }
                if t.bonusMinutes > 0 {
                    LabeledContent(t.screens == nil ? "Bonus and added time" : "Bonus (both)", value: "+\(t.bonusMinutes) min")
                }
                if t.penaltyMinutes > 0 {
                    LabeledContent(t.screens == nil ? "Late or missed chores" : "Late or missed chores (both)", value: "−\(t.penaltyMinutes) min")
                }
                if t.allowance != nil {
                    Button(t.screens == nil ? "Add 15 minutes today" : "Add 15 phone minutes today") {
                        Task { await model.addScreenTime(kidId: view.id, minutes: 15, pool: "phone") }
                    }
                }
                if t.screens?.allowance != nil {
                    Button("Add 15 PC and iPad minutes today") {
                        Task { await model.addScreenTime(kidId: view.id, minutes: 15, pool: "screens") }
                    }
                }
            } header: {
                Text("Screen time")
            } footer: {
                if view.apps?.lockMode == .allowOnlyChosen {
                    Text("\(view.kid.name)'s iPhone or iPad is set to “Allow only chosen”, which can't count screen time, so there's no daily limit there.")
                } else if t.screens == nil {
                    Text("Once chores are done, the apps that lock stay open this long each day, counted on \(view.kid.name)'s iPhone or iPad. Then they lock until morning. Always-allowed apps like Loop and Dexcom are never counted or locked. A Day Pass lifts the limit. Windows PCs aren't counted.")
                } else {
                    Text("Once chores are done, the apps that lock stay open this long each day. The phone has its own minutes; the iPad and Windows PC share one count. When a count is used up, those screens lock until morning. Bonuses and late or missed chores count in both. Always-allowed apps like Loop and Dexcom are never counted or locked. A Day Pass lifts both limits.")
                }
            }
        }
    }

    private func minutesPicker(_ title: String, _ value: Int, set: @escaping (Int) async -> Void) -> some View {
        Picker(title, selection: Binding(get: { value }, set: { m in Task { await set(m) } })) {
            ForEach(Self.choices.contains(value) ? Self.choices : (Self.choices + [value]).sorted(), id: \.self) { m in
                Text(m == 0 ? "No limit" : "\(m) min").tag(m)
            }
        }
    }

    private func used(_ minutes: Int?, _ at: String?) -> String {
        guard let u = minutes else { return "Nothing reported yet" }
        guard let at = at.flatMap(ISO.parse) else { return "\(u) min" }
        return "\(u) min at \(at.formatted(date: .omitted, time: .shortened))"
    }

    private func screensUsed(_ s: ScreenTimeDTO.ScreensPool) -> String {
        guard s.usedMinutes != nil else { return "Nothing reported yet" }
        return used(s.usedMinutes, s.usedAt) + " (iPad \(s.ipadMinutes), PC \(s.pcMinutes))"
    }
}

struct KidAppsSection: View {
    @EnvironmentObject var model: AppModel
    let view: KidView
    @State private var showPicker = false
    @State private var picked = FamilyActivitySelection(includeEntireCategory: true)
    @State private var pickedMode = LockMode.blockChosen
    @State private var confirmClear = false

    private var apps: AppsDTO? { view.apps }
    private var mode: LockMode { apps?.lockMode ?? .blockChosen }
    private var name: String { view.kid.name }

    var body: some View {
        Section {
            Picker("When locked", selection: Binding(
                get: { mode },
                set: { m in Task { await model.setApps(kidId: view.id, mode: m) } }
            )) {
                Text("Block chosen apps").tag(LockMode.blockChosen)
                Text("Allow only chosen").tag(LockMode.allowOnlyChosen)
            }
            .pickerStyle(.segmented)

            Button(mode == .blockChosen ? "Choose apps to block" : "Choose apps to allow") {
                Task {
                    guard await model.allowPickerOnParentPhone() else { return }
                    pickedMode = mode
                    picked = Shields.withCategories(Shields.decode(apps?.list(mode)))
                    showPicker = true
                }
            }
            LabeledContent("Picked on this phone", value: AppModel.counts(Shields.decode(apps?.list(mode)) ?? .init()).summary)
                .foregroundStyle(.secondary)

            if let c = apps?.onDevice(mode), !c.isEmpty {
                LabeledContent("Picked on \(name)'s device", value: c.summary)
                    .foregroundStyle(.secondary)
                Button("Clear apps picked on \(name)'s device", role: .destructive) { confirmClear = true }
            }
            if let by = apps?.updatedBy {
                Text("Last changed by \(by)").font(.caption).foregroundStyle(.secondary)
            }
            let always = apps?.onDevice?["always"] ?? AppCounts()
            LabeledContent("Always allowed on \(name)'s device", value: always.apps == 1 ? "1 app" : "\(always.apps) apps")
                .foregroundStyle(.secondary)
            Toggle("Warn if a device's never-lock list is empty", isOn: Binding(
                get: { view.kid.neverLockCheck == true },
                set: { on in Task { await model.setNeverLockCheck(kidId: view.id, on: on) } }
            ))
            if mode == .allowOnlyChosen && (Shields.decode(apps?.list(.allowOnlyChosen))?.applicationTokens.isEmpty ?? true)
                && (apps?.onDevice(.allowOnlyChosen)?.apps ?? 0) == 0 && always.apps == 0 {
                Label("Nothing is on the allow list, so \(name)'s device won't lock any apps. Pick the apps to keep open.",
                      systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
            }
        } header: {
            Text("Apps that lock")
        } footer: {
            Text(mode == .blockChosen
                 ? "\(name)'s devices lock the apps you pick here plus any picked on the device itself. Leave Messages, school apps, and medical apps (like Loop or Dexcom) unchecked. Apple's list shows only the apps on this phone; pick apps that are only on \(name)'s device in Family Control there (Parent settings)."
                 : "\(name)'s devices lock everything except the apps you pick here plus any picked on the device itself. Pick Loop, Dexcom, Messages, and any others to keep open. Phone, Settings, and emergency calls always work. Apple's list shows only the apps on this phone; pick apps that are only on \(name)'s device in Family Control there (Parent settings). Ticking a whole category allows every app in it.")
        }
        .familyActivityPicker(headerText: "Apps for \(name)", isPresented: $showPicker, selection: $picked)
        .onChange(of: showPicker) { _, open in
            guard !open else { return }
            let before = Shields.decode(apps?.list(pickedMode)) ?? FamilyActivitySelection()
            let changed = picked.applicationTokens != before.applicationTokens
                || picked.categoryTokens != before.categoryTokens
                || picked.webDomainTokens != before.webDomainTokens
            if changed { Task { await model.setApps(kidId: view.id, list: picked, for: pickedMode) } }
        }
        .confirmationDialog("Clear the apps picked on \(name)'s device?", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("Clear", role: .destructive) { Task { await model.setApps(kidId: view.id, clearDevice: true) } }
        } message: {
            Text("Only the apps you pick on this phone will count. Apps on the device's Always allowed list stay open. In Allow only chosen mode, check that medical apps are on a list first.")
        }
    }
}

struct CodeSheet: View {
    @Environment(\.dismiss) private var dismiss
    let code: CodeResponse
    let title: String

    var body: some View {
        NavigationStack {
            VStack(spacing: 24) {
                Spacer()
                Text(code.code)
                    .font(.system(size: 48, weight: .bold, design: .monospaced))
                    .textSelection(.enabled)
                Text("On the other device: open Family Control, choose who it belongs to, and type this code. It works once and expires in 15 minutes.")
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .padding(24)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
        }
    }
}

// MARK: - Family settings

struct ParentSettingsView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var settings = Settings(photoProof: false, aiMode: "off", aiWaitMinutes: 15)
    @State private var parentName = ""
    @State private var code: CodeResponse?
    @State private var confirmUnpair = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle("Photo proof", isOn: $settings.photoProof)
                } footer: {
                    Text("When on, chores marked \"needs a photo\" must have a photo taken in the app before a kid can send them.")
                }

                Section {
                    Picker("AI review", selection: $settings.aiMode) {
                        Text("Off").tag("off")
                        Text("Backup").tag("backup")
                        Text("Always").tag("always")
                    }
                    if settings.aiMode == "backup" {
                        Stepper("If no answer in \(settings.aiWaitMinutes) min", value: $settings.aiWaitMinutes, in: 5...120, step: 5)
                    }
                } header: {
                    Text("AI photo review")
                } footer: {
                    Text(aiFooter)
                }

                RoutineSettingsSection(settings: $settings)

                Section {
                    NavigationLink {
                        ChoreListSettingsView(settings: $settings)
                    } label: {
                        LabeledContent("Chore list", value: "\(settings.choresToPick.count) shown")
                    }
                } header: {
                    Text("Chores")
                } footer: {
                    Text("Built-in chores plus your own, picked from a menu when adding a chore for a kid. Hide the ones you don't use.")
                }

                Section {
                    ActionButton(title: "Save settings", systemImage: "checkmark") { Task { await model.saveSettings(settings) } }
                }

                Section {
                    TextField("Name (e.g. Rachelle)", text: $parentName)
                } header: {
                    Text("Parents")
                }
                Section {
                    ActionButton(title: "Add a parent phone", systemImage: "person.badge.plus", prominent: false) {
                        Task { code = await model.makeCode(kidId: nil, parentName: parentName.isEmpty ? "Parent" : parentName) }
                    }
                }

                Section {
                    Toggle("Require Face ID to open", isOn: $model.requireFaceID)
                } footer: {
                    Text("Keeps kids who borrow this phone out of the parent controls.")
                }

                Section {
                    Text("This phone: \(model.deviceName)")
                    Button("Unpair this phone", role: .destructive) { confirmUnpair = true }
                }
            }
            .navigationTitle("Settings")
            .toolbar { Button("Done") { dismiss() } }
            .onAppear { if let s = model.family?.settings { settings = s } }
            .sheet(item: $code) { c in CodeSheet(code: c, title: "Add a parent") }
            .confirmationDialog("Unpair this phone?", isPresented: $confirmUnpair, titleVisibility: .visible) {
                Button("Unpair", role: .destructive) {
                    Task {
                        await model.unpair()
                        dismiss()
                    }
                }
            }
        }
    }

    private var aiFooter: String {
        switch settings.aiMode {
        case "backup": return "If neither parent answers in time, AI looks at the photos. It approves only when every photo clearly shows the chore done, sends back what clearly isn't, and otherwise waits for you. You can always overrule it."
        case "always": return "AI looks at the photos right away. You still get each request and can overrule it."
        default: return "A parent always decides."
        }
    }
}
