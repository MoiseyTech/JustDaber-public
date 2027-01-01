import SwiftUI
import JustDaberCore

@MainActor
struct VocabularySheet: View {
    @ObservedObject var vm: SettingsViewModel

    private func matches(_ values: [String]) -> Bool {
        let q = vm.vocabularyQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        return q.isEmpty || values.contains { $0.localizedCaseInsensitiveContains(q) }
    }

    private func prepare(_ form: String) {
        vm.newWrittenWord = form
        vm.newSpokenWord = ""
        vm.newHintOnly = false
        vm.newAllowHebrewPrefixes = true
        vm.previewInput = ""
        vm.dictionaryStatusMessage = "Enter what you heard, review the preview and press Add."
        vm.vocabularyVisible = false
    }

    private func entry(_ title: String, _ translation: String, _ aliases: [String]) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: title).fontWeight(.medium)
                if !translation.isEmpty { Text(verbatim: translation).font(Theme.Font.detail).foregroundStyle(Theme.Ink.secondary) }
            }.textSelection(.enabled).help(aliases.isEmpty ? "" : "Also recognised: " + aliases.joined(separator: " · "))
            Spacer()
            Button { prepare(title) } label: { Image(systemName: "plus.circle") }
                .buttonStyle(.themeIcon).help("Add another spelling you heard")
        }.row(detail: !translation.isEmpty)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Biology & brands").font(Theme.Font.title)
                Spacer()
                Button("Done") { vm.vocabularyVisible = false }.buttonStyle(.themeMain).keyboardShortcut(.defaultAction)
            }
            HStack(spacing: 20) {
                Toggle("Biology spellings", isOn: $vm.draft.vocabulary.biology)
                    .help("Needs punctuation cleanup on. Your own rules come first.")
                Toggle("Brand spellings", isOn: $vm.draft.vocabulary.brands)
            }
            LabeledContent {
                ChoiceMenu(title: "Topic", selection: $vm.draft.vocabulary.focus,
                           options: StudyFocus.allCases.map { ($0, $0.rawValue + " · " + $0.hebrew) })
            } label: { Text("Topic") }.labeledContentStyle(ThemeRowStyle()).disabled(!vm.draft.vocabulary.biology)
            Text("A topic helps recognition in that subject, but can pull other dictations toward it.")
                .font(Theme.Font.detail).foregroundStyle(Theme.Ink.secondary)
            WindowSegments(title: "List", options: [(false, "Biology · \(Vocabulary.terms.count)"), (true, "Brands · \(Vocabulary.brands.count)")],
                           selected: vm.showNames) { vm.showNames = $0 }
            HintField("Search", text: $vm.vocabularyQuery)
            ScrollView { LazyVStack(alignment: .leading, spacing: 0) {
                if vm.showNames {
                    ForEach(Vocabulary.brands.filter { matches([$0.writtenForm] + $0.spokenForms) }) { rule in
                        entry(rule.writtenForm, "", rule.spokenForms.filter { $0 != rule.writtenForm })
                    }
                } else {
                    ForEach(StudyFocus.allCases.filter { $0 != .general }, id: \.self) { topic in
                        let terms = Vocabulary.terms.filter {
                            $0.topic == topic && matches([$0.name, $0.english, $0.russian, topic.hebrew, topic.rawValue] + $0.variants)
                        }
                        if !terms.isEmpty {
                            Section {
                                ForEach(terms) { term in
                                    entry(term.name, term.english + " · " + term.russian, term.variants)
                                }
                            } header: {
                                Text(topic.rawValue + " · " + topic.hebrew).font(Theme.Font.group).accessibilityAddTraits(.isHeader)
                                    .padding(.top, Theme.Space.group).padding(.bottom, 4)
                            }
                        }
                    }
                }
            }.padding(.horizontal, Theme.Space.edge).padding(.vertical, 4) }.group()
        }
        .padding(20).frame(width: 600, height: 580)
        .themedWindow()
        .onChange(of: vm.draft.vocabulary) { _, value in
            vm.settingsStore.update { $0.vocabulary = value }
        }
    }
}
