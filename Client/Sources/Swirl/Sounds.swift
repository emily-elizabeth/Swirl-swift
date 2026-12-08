#if canImport(SwiftUI)
import AppKit
import SwiftUI

/// What a sound can be assigned to in Settings.
enum SoundEvent: String, CaseIterable, Identifiable {
    case connected, userJoined, userLeft, chat, privateMessage, newsPosted, transferFinished

    var id: String { rawValue }

    var title: String {
        switch self {
        case .connected: return "Connected"
        case .userJoined: return "User joined"
        case .userLeft: return "User left"
        case .chat: return "Chat"
        case .privateMessage: return "Private message"
        case .newsPosted: return "News posted"
        case .transferFinished: return "Transfers finished"
        }
    }

    var defaultsKey: String { "sound." + rawValue }

    /// The sound while nothing has been chosen; "" is no sound.
    var defaultSound: String { self == .privateMessage ? "Pop" : "" }

    /// The name of the sound chosen for this event, or "" for none.
    var sound: String { UserDefaults.standard.string(forKey: defaultsKey) ?? defaultSound }

    func play() { Sounds.play(sound) }
}

enum Sounds {
    /// The names of the sounds in the Sounds folders of the system, the
    /// computer and the user, which is where `NSSound(named:)` looks. Only
    /// what it finds a sound for is listed.
    static var available: [String] {
        let folders = FileManager.default.urls(for: .libraryDirectory, in: [.userDomainMask, .localDomainMask, .systemDomainMask])
            .map { $0.appendingPathComponent("Sounds") }
        var names = Set<String>()
        for folder in folders {
            // Not every one of the folders has to exist.
            let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
            for file in files { names.insert(file.deletingPathExtension().lastPathComponent) }
        }
        return names.filter { NSSound(named: $0) != nil }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// Plays the sound with this name. A sound that is still playing isn't started again.
    static func play(_ name: String) {
        guard !name.isEmpty else { return }
        NSSound(named: name)?.play()
    }
}

/// One row of the Sounds section in Settings.
struct SoundPicker: View {
    let event: SoundEvent
    let sounds: [String]
    @AppStorage private var sound: String

    init(event: SoundEvent, sounds: [String]) {
        self.event = event
        self.sounds = sounds
        _sound = AppStorage(wrappedValue: event.defaultSound, event.defaultsKey)
    }

    var body: some View {
        Picker(event.title, selection: $sound) {
            Text("None").tag("")
            Divider()
            ForEach(sounds, id: \.self) { name in
                Text(name).tag(name)
            }
            // A sound that was chosen and has since been removed.
            if !sound.isEmpty && !sounds.contains(sound) {
                Text("\(sound) (missing)").tag(sound)
            }
        }
        .onChange(of: sound) { Sounds.play($0) }
    }
}

/// The Sounds tab of Settings: a sound, or none, for each event.
struct SoundSettings: View {
    @State private var sounds = Sounds.available

    var body: some View {
        Form {
            Section {
                ForEach(SoundEvent.allCases) { event in
                    SoundPicker(event: event, sounds: sounds)
                }
            } footer: {
                Text("""
                    Chat plays for what others write in a chat you are in. Private message stays quiet while \
                    you are looking at that conversation. Transfers finished plays when the last transfer under \
                    way is done.

                    Sounds in the Sounds folder of your Library are listed here too.
                    """)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 520, height: 400)
    }
}
#endif
