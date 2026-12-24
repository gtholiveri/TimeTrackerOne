// The Block tab: Screen Time access, the block sets, what's blocked now (with
// the override), deciders waiting for approval, and a test block.

import FamilyControls
import SwiftUI

struct BlockView: View {
    @ObservedObject private var engine = TTBlockEngine.shared
    @State private var editing: TTBlockSet?
    @State private var overriding: TTBlock?
    @State private var testSet = "video"

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("Screen Time", value: engine.authorization)
                    if engine.authorization != "approved" {
                        Button("Allow Screen Time access") { Task { await engine.requestAuthorization() } }
                    }
                    if !TTBlockGroup.shared {
                        Text("This build has no app group, so scheduled blocks start only when the app runs.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                } footer: {
                    Text("Blocks always end on their own at their end time, even with the app closed and no network.")
                }

                let active = engine.blocks.filter { $0.state == "active" && $0.end > Date() }
                let upcoming = engine.blocks.filter { $0.state == "scheduled" }
                if !active.isEmpty || !upcoming.isEmpty {
                    Section("Blocked now") {
                        ForEach(active) { b in
                            BlockRow(block: b)
                            Button("Override…") { overriding = b }
                        }
                        ForEach(upcoming) { b in BlockRow(block: b) }
                    }
                }

                if !engine.waiting.isEmpty {
                    Section {
                        ForEach(engine.waiting) { d in
                            VStack(alignment: .leading) {
                                Text(d.name).font(.headline)
                                Text("Wants to: \(d.scopes.joined(separator: ", "))").font(.footnote)
                            }
                            Button("Approve \(d.name)") { Task { _ = await engine.approve(d) } }
                        }
                    } header: {
                        Text("Waiting for approval")
                    } footer: {
                        Text("Only approved deciders can block. Their commands are checked against their key on this phone.")
                    }
                }

                Section {
                    ForEach(engine.sets.values.sorted { $0.name < $1.name }, id: \.name) { s in
                        Button {
                            editing = s
                        } label: {
                            LabeledContent(s.name == TTBlockSet.essentials ? "essentials (never blocked)" : s.name,
                                           value: s.count == 0 ? "empty" : "\(s.count)")
                        }
                    }
                } header: {
                    Text("Block sets")
                } footer: {
                    Text("Deciders block by set name. What's in a set stays on this phone. Anything in essentials is never blocked.")
                }

                Section("Test") {
                    Picker("Set", selection: $testSet) {
                        ForEach(engine.sets.keys.sorted().filter { $0 != TTBlockSet.essentials }, id: \.self) { Text($0) }
                    }
                    Button("Block \(testSet) for 15 minutes") { engine.manualBlock(sets: [testSet], minutes: 15) }
                }

                if !engine.enrolled.isEmpty {
                    Section("Deciders") {
                        ForEach(engine.enrolled) { d in
                            LabeledContent(d.name, value: d.scopes.joined(separator: ", "))
                                .swipeActions { Button("Remove", role: .destructive) { engine.remove(d) } }
                        }
                    }
                }

                let ended = engine.blocks.filter { $0.state == "ended" }.prefix(15)
                if !ended.isEmpty {
                    Section("Recent") {
                        ForEach(Array(ended)) { b in BlockRow(block: b) }
                    }
                }

                Section {
                    LabeledContent("Inbox checked", value: engine.lastFetch.map { TTTime.ago($0) } ?? "never")
                    if !engine.lastError.isEmpty {
                        Text(engine.lastError).font(.footnote).foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("Block")
            .refreshable { engine.wake() }
            .onAppear { engine.wake(); engine.startPolling() }
            .onDisappear { engine.stopPolling() }
            .sheet(item: $editing) { s in SetEditor(set: s) }
            .sheet(item: $overriding) { b in OverrideSheet(block: b) }
        }
    }
}

extension TTBlockSet: Identifiable {
    var id: String { name }
}

private struct BlockRow: View {
    let block: TTBlock

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(block.sets.joined(separator: ", ")).font(.headline)
            Text(block.reason).font(.subheadline)
            Text(detail).font(.footnote).foregroundStyle(.secondary)
        }
    }

    private var detail: String {
        let t = { (d: Date) in d.formatted(date: .omitted, time: .shortened) }
        switch block.state {
        case "active": return "until \(t(block.end)) · \(block.decider) · \(block.strength)"
        case "scheduled": return "\(t(block.start)) to \(t(block.end)) · \(block.decider)"
        default: return "\(block.endedHow ?? "ended") \(block.endedAt.map(t) ?? "") · \(block.decider)"
        }
    }
}

private struct SetEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State var set: TTBlockSet
    @State private var domains = ""

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    FamilyActivityPicker(selection: $set.selection)
                        .frame(minHeight: 420)
                }
                Section {
                    TextField("youtube.com, tiktok.com", text: $domains, axis: .vertical)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("Also block these sites")
                }
            }
            .navigationTitle(set.name)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        set.domains = domains.split(whereSeparator: { ", \n".contains($0) })
                            .map { $0.lowercased() }.filter { $0.contains(".") }
                        TTBlockEngine.shared.save(set: set)
                        dismiss()
                    }
                }
            }
            .onAppear { domains = set.domains.joined(separator: ", ") }
        }
    }
}

/// Getting past a block: a reason, then a wait with TimeTracker open. Leaving
/// the app pauses the wait. Logged with the reason and how long it took.
private struct OverrideSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    let block: TTBlock
    @State private var reason = ""
    @State private var remaining: TimeInterval = 0
    @State private var started: Date?
    @State private var counting = false
    private let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(block.reason)
                    Text("Blocked until \(block.end.formatted(date: .omitted, time: .shortened)) by \(block.decider).")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section("Why do you need it now?") {
                    TextField("Reason", text: $reason, axis: .vertical).disabled(counting)
                }
                Section {
                    if counting {
                        Text(remaining > 0 ? "Unlocks in \(Int(remaining)) s. Keep TimeTracker open." : "Ready")
                    }
                    Button(counting ? (remaining > 0 ? "Waiting…" : "Lift the block") : "Start the wait") {
                        if !counting {
                            started = Date()
                            remaining = TTBlockLimits.overrideWait(block.strength)
                            counting = true
                        } else if remaining <= 0 {
                            TTBlockEngine.shared.override(block, reason: reason,
                                                          waited: Date().timeIntervalSince(started ?? Date()))
                            dismiss()
                        }
                    }
                    .disabled(reason.trimmingCharacters(in: .whitespaces).count < 10 || (counting && remaining > 0))
                } footer: {
                    Text("At least 10 characters. Your reason goes in the log and the evening debrief.")
                }
            }
            .navigationTitle("Override")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Keep the block") { dismiss() } } }
            .onReceive(timer) { _ in
                if counting && remaining > 0 && phase == .active { remaining -= 1 }
            }
        }
    }
}
