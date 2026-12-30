import Foundation
import CursusCore

// Read the existing preference keys in place. Retired engine, preset and
// cleanup switches are deliberately absent from the launch configuration.
@MainActor struct MacPreferences {
    let defaults: UserDefaults
    var binding: Binding {
        guard let raw = defaults.string(forKey: "binding"), Policy.validateBinding(raw) else { return .fn }
        return Binding(rawValue: raw) ?? .fn
    }
    var languages: SpeechLanguageChoice {
        SpeechLanguageChoice(chosen: defaults.stringArray(forKey: "speechLanguages") ?? [],
                             active: defaults.string(forKey: "speechLanguage"))
    }
    var dictionary: HomePanel.DictionaryValues {
        (defaults.stringArray(forKey: "dictionaryTerms") ?? [],
         defaults.dictionary(forKey: "dictionaryReplacements") as? [String:String] ?? [:])
    }
    var opensAtLogin: Bool { defaults.object(forKey: "openAtLogin") as? Bool ?? AppIdentity.current.opensAtLoginByDefault }
    var polish: Bool { defaults.bool(forKey: LocalPolish.setting) }
    func setupRequired(granted: (Grant) -> Bool) -> Bool {
        SetupSession.shouldOpen(defaults, allowed: SetupSession.order.allSatisfy(granted))
    }
}
