import SwiftUI

struct ParentHomeView: View {
    @EnvironmentObject var model: AppModel
    @State private var showSettings = false
    @State private var addingKid = false
    @State private var newKid = ""

    var body: some View {
        NavigationStack {
            List {
                Section {
                    PauseBar()
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                }

                if !model.pendingRequests.isEmpty {
                    Section("Waiting for you") {
                        ForEach(model.pendingRequests, id: \.1.id) { kid, sub in
                            NavigationLink {
                                RequestView(kid: kid, sub: sub)
                            } label: {
                                Label("\(kid.kid.name) finished chores", systemImage: "bell.badge.fill")
                                    .foregroundStyle(.blue)
                            }
                        }
                    }
                }

                Section("Kids") {
                    ForEach(model.family?.kids ?? []) { k in
                        NavigationLink {
                            KidDetailView(kidId: k.id)
                        } label: {
                            KidRow(view: k)
                        }
                    }
                    Button {
                        addingKid = true
                    } label: {
                        Label("Add a kid", systemImage: "plus")
                    }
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
            if view.pause.isActive { return ("Paused", .orange) }
            if view.approved { return ("Unlocked", .green) }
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

struct PauseBar: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(spacing: 10) {
            if model.anyPaused {
                Button {
                    Task { await model.resume() }
                } label: {
                    Label("Resume screens", systemImage: "play.circle.fill").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(.green)
                .controlSize(.large)
            } else {
                Menu {
                    Button("30 minutes") { Task { await model.pause(minutes: 30) } }
                    Button("1 hour") { Task { await model.pause(minutes: 60) } }
                    Button("Until I resume") { Task { await model.pause(minutes: nil) } }
                } label: {
                    Label("Pause all screens", systemImage: "pause.circle.fill")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding()
                        .background(.orange, in: RoundedRectangle(cornerRadius: 14))
                        .foregroundStyle(.white)
                }
            }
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
    @State private var newChore = ""
    @State private var newNeedsPhoto = false
    @State private var bedStart = Date()
    @State private var bedEnd = Date()
    @State private var code: CodeResponse?
    @State private var reminders: [String] = []
    @State private var newReminder = ""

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
                        Button("Lock again", role: .destructive) { Task { await model.setLocked(v.kid, locked: true) } }
                    } else {
                        Button("Unlock now (no chores needed)") { Task { await model.setLocked(v.kid, locked: false) } }
                    }
                    if v.pause.isActive {
                        Button("Resume \(v.kid.name)'s screens") { Task { await model.resume(kidId: v.id) } }
                    } else {
                        Button("Pause \(v.kid.name) for 30 minutes") { Task { await model.pause(minutes: 30, kidId: v.id) } }
                    }
                }

                Section {
                    ForEach(v.chores) { chore in
                        Toggle(isOn: Binding(
                            get: { chore.needsPhoto },
                            set: { on in Task { await model.setNeedsPhoto(chore, on) } }
                        )) {
                            VStack(alignment: .leading) {
                                Text(chore.title)
                                Text(chore.needsPhoto ? "Photo needed" : "No photo").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .onDelete { idx in
                        for i in idx { Task { await model.deleteChore(v.chores[i]) } }
                    }
                    TextField("Add a chore", text: $newChore)
                    Toggle("Needs a photo", isOn: $newNeedsPhoto)
                    Button("Add chore") {
                        let t = newChore
                        newChore = ""
                        Task { await model.addChore(kidId: kidId, title: t, needsPhoto: newNeedsPhoto) }
                    }
                    .disabled(newChore.trimmingCharacters(in: .whitespaces).isEmpty)
                } header: {
                    Text("Chores")
                } footer: {
                    Text(model.family?.settings.photoProof == true
                         ? "Swipe left to delete. The switch sets whether a chore needs a photo."
                         : "Photo proof is off in Settings, so no photos are asked for right now.")
                }

                Section {
                    DatePicker("Lights out", selection: $bedStart, displayedComponents: .hourAndMinute)
                    DatePicker("Unlock time", selection: $bedEnd, displayedComponents: .hourAndMinute)
                    Button("Save bedtime") {
                        Task { await model.setBedtime(kidId: kidId, start: hhmm(bedStart), end: hhmm(bedEnd), reminders: reminders) }
                    }
                } header: {
                    Text("Bedtime")
                } footer: {
                    Text("A warning shows \(Schedules.windDownMinutes) minutes before lights out. In the morning, apps stay locked until chores are approved.")
                }

                Section {
                    ForEach(reminders, id: \.self) { Text($0) }
                        .onDelete { reminders.remove(atOffsets: $0) }
                    HStack {
                        TextField("Add (e.g. Brush your teeth)", text: $newReminder)
                        Button("Add") {
                            let t = newReminder.trimmingCharacters(in: .whitespaces)
                            if !t.isEmpty { reminders.append(t) }
                            newReminder = ""
                        }
                        .disabled(newReminder.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                    Button("Save reminders") {
                        Task { await model.setBedtime(kidId: kidId, start: hhmm(bedStart), end: hhmm(bedEnd), reminders: reminders) }
                    }
                } header: {
                    Text("Bedtime reminders")
                } footer: {
                    Text("Sent with the \(Schedules.windDownMinutes)-minute warning and again at lights out. Swipe left to remove one.")
                }

                Section {
                    Button("Add a device for \(v.kid.name)") {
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
                reminders = v.kid.reminders ?? []
            }
        }
        .sheet(item: $code) { c in CodeSheet(code: c, title: "Pair \(view?.kid.name ?? "a kid")'s device") }
    }

    private func hhmm(_ d: Date) -> String {
        let c = Calendar.current.dateComponents([.hour, .minute], from: d)
        return String(format: "%02d:%02d", c.hour ?? 0, c.minute ?? 0)
    }

    private func date(_ s: String) -> Date {
        Calendar.current.date(from: FamilyState.components(s) ?? DateComponents(hour: 20, minute: 30)) ?? .now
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
                    Text("AI photo review (Gemini)")
                } footer: {
                    Text(aiFooter)
                }

                Section {
                    Button("Save") { Task { await model.saveSettings(settings) } }
                }

                Section {
                    TextField("Name (e.g. Rachelle)", text: $parentName)
                    Button("Add a parent phone") {
                        Task { code = await model.makeCode(kidId: nil, parentName: parentName.isEmpty ? "Parent" : parentName) }
                    }
                } header: {
                    Text("Parents")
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
