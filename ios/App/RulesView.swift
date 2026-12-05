import SwiftUI

struct RulesView: View {
    @EnvironmentObject var store: ConfigStore
    @State private var editing: Rule?
    @State private var adding = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Hint("Rules decide what skips the exit server, what gets blocked, and which call ports get copied onto every line. They apply in every mode except Security (which sends everything through the exit). Changes apply on their own while you are connected.")
                }
                Section {
                    ForEach(store.config.rules) { rule in
                        RuleRow(rule: rule)
                            .contentShape(Rectangle())
                            .onTapGesture { editing = rule }
                    }
                    .onDelete { store.config.rules.remove(atOffsets: $0) }
                    .onMove { store.config.rules.move(fromOffsets: $0, toOffset: $1) }
                    if store.config.rules.isEmpty {
                        Text("No rules. Everything goes through the exit server.").foregroundColor(.secondary)
                    }
                } header: {
                    Text("Rules (\(store.config.rules.filter { $0.enabled }.count) on)")
                }
                Section {
                    PresetButton(title: "Banks and payment apps go direct", symbol: "building.columns",
                                 rules: RulePresets.banks)
                    PresetButton(title: "Apple Pay and Wallet go direct", symbol: "applelogo",
                                 rules: RulePresets.applePay)
                    PresetButton(title: "Call boost for SIP ports", symbol: "phone.arrow.up.right",
                                 rules: RulePresets.calls)
                    PresetButton(title: "Block common ad networks", symbol: "nosign",
                                 rules: RulePresets.ads)
                } header: {
                    Text("Add a ready-made set")
                } footer: {
                    Text("Money mode already sends Apple Pay and Wallet direct. Sets skip rules you already have.")
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Rules")
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) { EditButton() }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button { adding = true } label: { Image(systemName: "plus") }
                }
            }
            .sheet(item: $editing) { rule in
                NavigationStack {
                    RuleEditor(original: rule) { saved in
                        if let i = store.config.rules.firstIndex(where: { $0.id == saved.id }) {
                            store.config.rules[i] = saved
                        }
                    }
                }
            }
            .sheet(isPresented: $adding) {
                NavigationStack {
                    RuleEditor(original: nil) { store.config.rules.append($0) }
                }
            }
        }
    }
}

private struct RuleRow: View {
    let rule: Rule

    private var color: Color {
        switch rule.action {
        case .direct: return .btGood
        case .block: return .btBad
        case .callBoost: return .btAccent
        }
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: rule.action.symbol)
                .foregroundColor(rule.enabled ? color : .secondary)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(rule.value).font(.body.monospaced()).lineLimit(1)
                    .foregroundColor(rule.enabled ? .primary : .secondary)
                Text(rule.kind.tag).font(.caption2.monospaced()).foregroundColor(.secondary)
            }
            Spacer()
            Pill(text: rule.enabled ? rule.action.title : "Off", color: rule.enabled ? color : .secondary)
        }
    }
}

private struct PresetButton: View {
    @EnvironmentObject var store: ConfigStore
    let title: String
    let symbol: String
    let rules: [Rule]

    private var missing: [Rule] {
        rules.filter { r in
            !store.config.rules.contains { $0.kind == r.kind && $0.value.lowercased() == r.value.lowercased() && $0.action == r.action }
        }
    }

    var body: some View {
        Button {
            store.config.rules.append(contentsOf: missing)
        } label: {
            HStack {
                Label(title, systemImage: symbol)
                Spacer()
                Text(missing.isEmpty ? "Added" : "+\(missing.count)")
                    .font(.caption).foregroundColor(.secondary)
            }
        }
        .disabled(missing.isEmpty)
    }
}

struct RuleEditor: View {
    let original: Rule?
    let onSave: (Rule) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var kind: RuleKind = .domainSuffix
    @State private var value = ""
    @State private var action: RuleAction = .direct
    @State private var enabled = true

    private var problem: String? { Rule.problem(kind: kind, value: value) }

    var body: some View {
        Form {
            Section {
                Picker("Match", selection: $kind) {
                    ForEach(RuleKind.allCases) { Text($0.title).tag($0) }
                }
                .onChange(of: kind) { k in
                    if !k.actions.contains(action) { action = k.actions[0] }
                }
                TextField(kind.placeholder, text: $value)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(true)
                    .keyboardType(kind == .port ? .numberPad : (kind == .ipRange ? .numbersAndPunctuation : .URL))
            } header: {
                Text("What to match")
            } footer: {
                Text(kind.help)
            }
            Section {
                Picker("Do this", selection: $action) {
                    ForEach(kind.actions) { a in
                        Label(a.title, systemImage: a.symbol).tag(a)
                    }
                }
                .pickerStyle(.inline)
                .labelsHidden()
                Toggle("Rule is on", isOn: $enabled)
            } header: {
                Text("What to do")
            } footer: {
                Text(action.help)
            }
            if let problem, !value.isEmpty {
                Section { Text(problem).foregroundColor(.btBad).font(.footnote) }
            }
        }
        .navigationTitle(original == nil ? "New rule" : "Edit rule")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") {
                    var r = original ?? Rule(kind: kind, value: "", action: action)
                    r.kind = kind
                    r.value = value.trimmingCharacters(in: .whitespacesAndNewlines)
                    r.action = action
                    r.enabled = enabled
                    onSave(r)
                    dismiss()
                }
                .disabled(problem != nil)
            }
        }
        .onAppear {
            if let o = original {
                kind = o.kind
                value = o.value
                action = o.action
                enabled = o.enabled
            }
        }
    }
}
