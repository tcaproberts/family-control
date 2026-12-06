import FamilyControls
import SwiftUI

struct RootView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        if model.authStatus == .approved {
            KidView()
        } else {
            SetupView()
        }
    }
}

// MARK: - Setup

struct SetupView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(spacing: 20) {
            Spacer()
            Image(systemName: "checklist.checked")
                .font(.system(size: 64))
                .foregroundStyle(.tint)
            Text("Family Control")
                .font(.largeTitle.bold())
            Text("Apps stay locked until chores are done and a parent approves. Screens also lock at bedtime.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
            Spacer()
            Button {
                Task { await model.authorize(child: true) }
            } label: {
                Label("Set up this kid's device", systemImage: "person.2.fill")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            Text("A parent signs in with their Apple ID on this device to allow it. The kid must be a child in your Family Sharing group.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button("Test on my own device") {
                Task { await model.authorize(child: false) }
            }
            .padding(.top, 4)
            if let err = model.lastError {
                Text(err).font(.footnote).foregroundStyle(.red)
            }
        }
        .padding(24)
    }
}

// MARK: - Kid

struct StatusBanner: View {
    let reason: LockReason?

    var body: some View {
        let (text, symbol, color): (String, String, Color) = {
            switch reason {
            case .none: return ("Unlocked. Enjoy!", "lock.open.fill", .green)
            case .bedtime: return ("Bedtime. Screens are off.", "moon.stars.fill", .indigo)
            case .paused: return ("Paused for family time", "pause.circle.fill", .orange)
            case .choresDue: return ("Chores first", "lock.fill", .red)
            }
        }()
        Label(text, systemImage: symbol)
            .font(.headline)
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity)
            .padding()
            .background(color, in: RoundedRectangle(cornerRadius: 14))
    }
}

struct KidView: View {
    @EnvironmentObject var model: AppModel
    @State private var showParent = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    StatusBanner(reason: model.state.lockReason())
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                }
                Section("Today's chores") {
                    ForEach(model.state.chores) { chore in
                        Button {
                            model.toggle(chore)
                        } label: {
                            Label(chore.title, systemImage: chore.done ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(chore.done ? .green : .primary)
                        }
                        .disabled(model.state.approved)
                    }
                }
                Section {
                    if model.state.approved {
                        Label("Approved", systemImage: "hand.thumbsup.fill").foregroundStyle(.green)
                    } else if model.state.requestPending {
                        Label("Waiting for a parent to approve", systemImage: "hourglass")
                    } else {
                        Button("Ask a parent to approve") { model.askForApproval() }
                            .disabled(!model.state.allChoresDone)
                    }
                }
            }
            .navigationTitle("Family Control")
            .toolbar {
                Button {
                    showParent = true
                } label: {
                    Label("Parent", systemImage: "person.badge.key.fill")
                }
            }
            .sheet(isPresented: $showParent) {
                ParentGate()
            }
        }
    }
}

// MARK: - Parent

struct ParentGate: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var pin = ""
    @State private var unlocked = false
    @State private var wrong = false

    var body: some View {
        if unlocked {
            ParentView()
        } else {
            NavigationStack {
                Form {
                    Section {
                        SecureField(model.hasPin ? "Parent PIN" : "Create a parent PIN (4+ digits)", text: $pin)
                            .keyboardType(.numberPad)
                        if wrong { Text("Wrong PIN").foregroundStyle(.red) }
                    } footer: {
                        Text(model.hasPin ? "" : "Pick a PIN the kids don't know. You'll use it on this device.")
                    }
                    Button(model.hasPin ? "Unlock" : "Save PIN") {
                        if !model.hasPin {
                            guard pin.count >= 4 else { return }
                            model.setPin(pin)
                            unlocked = true
                        } else if model.checkPin(pin) {
                            unlocked = true
                        } else {
                            wrong = true
                            pin = ""
                        }
                    }
                }
                .navigationTitle("Parent")
                .toolbar { Button("Close") { dismiss() } }
            }
        }
    }
}

struct ParentView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var showPicker = false
    @State private var newChore = ""
    @State private var bedStart = Date()
    @State private var bedEnd = Date()

    var body: some View {
        NavigationStack {
            Form {
                Section("Today") {
                    StatusBanner(reason: model.state.lockReason())
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                    if model.state.approved {
                        Button("Lock again (reset today's chores)", role: .destructive) { model.lockNow() }
                    } else {
                        Button("Approve and unlock") { model.approve() }
                        if model.state.requestPending {
                            Button("Send back", role: .destructive) { model.sendBack() }
                        }
                    }
                }

                Section("Pause all screens") {
                    HStack {
                        Button("30 min") { model.pause(minutes: 30) }
                        Spacer()
                        Button("1 hour") { model.pause(minutes: 60) }
                        Spacer()
                        Button("Until resumed") { model.pause(minutes: nil) }
                    }
                    .buttonStyle(.bordered)
                    if model.state.lockReason() == .paused {
                        Button("Resume now") { model.resume() }
                    }
                }

                Section {
                    Button("Choose apps to lock") { showPicker = true }
                    let s = model.selection
                    Text("\(s.applicationTokens.count) apps, \(s.categoryTokens.count) categories, \(s.webDomainTokens.count) websites")
                        .foregroundStyle(.secondary)
                } header: {
                    Text("What gets locked")
                } footer: {
                    Text("Leave Phone, Messages, school apps, and any medical apps (like Loop or Dexcom) unchecked.")
                }

                Section("Chores") {
                    ForEach(model.state.chores) { Text($0.title) }
                        .onDelete { model.deleteChores(at: $0) }
                    HStack {
                        TextField("Add a chore", text: $newChore)
                        Button("Add") {
                            model.addChore(newChore)
                            newChore = ""
                        }
                    }
                }

                Section {
                    DatePicker("Lights out", selection: $bedStart, displayedComponents: .hourAndMinute)
                    DatePicker("Unlock time", selection: $bedEnd, displayedComponents: .hourAndMinute)
                    Button("Save bedtime") {
                        let cal = Calendar.current
                        model.saveBedtime(start: cal.dateComponents([.hour, .minute], from: bedStart),
                                          end: cal.dateComponents([.hour, .minute], from: bedEnd))
                    }
                } header: {
                    Text("Bedtime")
                } footer: {
                    Text("A warning appears \(Schedules.windDownMinutes) minutes before lights out. In the morning, apps stay locked until chores are approved.")
                }

                if let err = model.lastError {
                    Section { Text(err).foregroundStyle(.red) }
                }
            }
            .navigationTitle("Parent")
            .toolbar { Button("Done") { dismiss() } }
            .familyActivityPicker(isPresented: $showPicker, selection: $model.selection)
            .onAppear {
                let cal = Calendar.current
                bedStart = cal.date(from: model.state.bedtimeStart) ?? .now
                bedEnd = cal.date(from: model.state.bedtimeEnd) ?? .now
            }
        }
    }
}
