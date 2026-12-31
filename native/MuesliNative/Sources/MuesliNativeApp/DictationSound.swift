import Foundation

/// A short lifecycle cue: a macOS system sound or a sound bundled in `assets/audio`.
enum LifecycleSound: Hashable, Sendable {
    /// A sound in `/System/Library/Sounds`, by file name without extension.
    case system(String)
    /// A sound in the app bundle's `audio` folder, by file name without extension.
    case bundled(String)
}

/// A sound people can pick for the start or stop of hold-to-talk dictation.
/// Cases are in menu order: None, Muesli's own sounds, then the macOS sounds.
enum DictationSound: String, Codable, CaseIterable, Sendable {
    case none
    case quillActivate = "quill-activate"
    case quillRelease = "quill-release"
    case keycapClick = "keycap-click"
    case basso, blow, bottle, frog, funk, glass, hero, morse, ping, pop, purr, sosumi, submarine, tink

    var title: String {
        switch self {
        case .none: "None"
        case .quillActivate: "Quill activate"
        case .quillRelease: "Quill release"
        case .keycapClick: "Keycap click"
        default: rawValue.capitalized
        }
    }

    /// The sound to play, or nil for None.
    var lifecycleSound: LifecycleSound? {
        switch self {
        case .none: nil
        case .quillActivate, .quillRelease, .keycapClick: .bundled(rawValue)
        default: .system(title)
        }
    }
}
