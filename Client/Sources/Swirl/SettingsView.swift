#if canImport(SwiftUI)
import AppKit
import SwiftUI
import UniformTypeIdentifiers
import SwirlKit

struct SettingsView: View {
    @AppStorage(Preferences.nickKey) private var nick = ""
    @AppStorage(Preferences.statusKey) private var status = ""
    @AppStorage(Preferences.iconKey) private var icon = Data()
    @AppStorage(Preferences.downloadsKey) private var downloadsPath = ""
    @AppStorage(ChatTextFont.nameKey) private var fontName = ""
    @AppStorage(ChatTextFont.sizeKey) private var fontSize = ChatTextFont.defaultSize
    @State private var families: [String] = []

    // Nick and status are edited here and only saved (and sent to servers) when
    // you press Return, leave the field, or close Settings, not on every keystroke.
    @State private var nickDraft = ""
    @State private var statusDraft = ""
    @FocusState private var focusedField: Field?
    private enum Field { case nick, status }

    var body: some View {
        TabView {
            general.tabItem { Label("General", systemImage: "gearshape") }
            SoundSettings().tabItem { Label("Sounds", systemImage: "speaker.wave.2") }
        }
    }

    private var general: some View {
        Form {
            Section {
                TextField("Nick", text: $nickDraft, prompt: Text(Preferences.defaultNick))
                    .focused($focusedField, equals: .nick)
                    .onSubmit(commitNick)
                TextField("Status", text: $statusDraft, prompt: Text("optional"))
                    .focused($focusedField, equals: .status)
                    .onSubmit(commitStatus)
                LabeledContent("Icon") {
                    HStack(spacing: 10) {
                        UserIcon(data: icon.isEmpty ? nil : icon, size: 32)
                        Button("Choose Image…", action: chooseIcon)
                        if !icon.isEmpty {
                            Button("Remove") { icon = Data() }
                        }
                    }
                }
            } header: {
                Text("Identity")
            } footer: {
                Text("Nick and status apply when you press Return or leave the field. Other changes apply right away.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Section {
                Picker("Font", selection: $fontName) {
                    Text("System").tag("")
                    Divider()
                    ForEach(families, id: \.self) { family in
                        Text(family).tag(family)
                    }
                }
                LabeledContent("Size") {
                    HStack {
                        Slider(value: $fontSize, in: ChatTextFont.sizes, step: 1)
                            .frame(width: 180)
                        Stepper("\(Int(fontSize)) pt", value: $fontSize, in: ChatTextFont.sizes, step: 1)
                            .monospacedDigit()
                    }
                }
                // One line at a fixed height, so a bigger size never pushes rows down.
                Text("The quick brown fox jumps over the lazy dog.")
                    .chatFont()
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, minHeight: 52, maxHeight: 52, alignment: .leading)
                    .clipped()
                Button("Reset to Default") {
                    fontName = ""
                    fontSize = ChatTextFont.defaultSize
                }
            } header: {
                Text("Chat Text")
            } footer: {
                Text("Used for chat, private messages and news. ⌘= and ⌘- change the size too.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Section("Transfers") {
                LabeledContent("Download to") {
                    HStack {
                        Text(downloadsPath.isEmpty ? Preferences.defaultDownloads.path : downloadsPath)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .foregroundColor(.secondary)
                        Button("Choose…", action: chooseDownloads)
                    }
                }
            }
        }
        .formStyle(.grouped)
        // Settings windows don't grow with their content, so give the form room
        // for everything; it scrolls if it ever needs more.
        .frame(width: 520, height: 620)
        .onChange(of: focusedField) { _ in
            // Leaving a field (clicking elsewhere, Tab) saves it.
            commitNick()
            commitStatus()
        }
        .onChange(of: nick) { value in
            // Keep in step with /nick typed in a chat while Settings is open.
            if focusedField != .nick { nickDraft = value }
        }
        .onChange(of: status) { value in
            if focusedField != .status { statusDraft = value }
        }
        .onDisappear {
            commitNick()
            commitStatus()
        }
        .onAppear {
            nickDraft = nick
            statusDraft = status
            if families.isEmpty { families = ChatTextFont.families }
            // A saved font that's since been uninstalled falls back to the system font.
            if !fontName.isEmpty && !families.contains(fontName) { fontName = "" }
        }
        .padding(.vertical, 8)
    }

    private func commitNick() {
        let value = nickDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        if value != nick { nick = value }
        nickDraft = value
    }

    private func commitStatus() {
        let value = statusDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        if value != status { status = value }
        statusDraft = value
    }

    private func chooseIcon() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        panel.message = "Pick a picture. It will be scaled to 32×32."
        if panel.runModal() == .OK, let url = panel.url, let png = IconImage.png(from: url) {
            icon = png
        }
    }

    private func chooseDownloads() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            downloadsPath = url.path
        }
    }
}
#endif
