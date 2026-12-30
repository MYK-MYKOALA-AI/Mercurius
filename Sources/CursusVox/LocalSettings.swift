import Foundation

@MainActor final class LocalSettings<Value: Codable> {
    var value: Value
    private(set) var problem: String?
    private let key: String
    private let defaults: UserDefaults
    init(key: String, initial: Value, defaults: UserDefaults = .standard) {
        self.key = key; self.defaults = defaults
        if let data = defaults.data(forKey: key) {
            do { value = try JSONDecoder().decode(Value.self,from: data) }
            catch { value = initial; problem = "Saved settings could not be read. Existing data preserved." }
        } else { value = initial }
    }
    // Publish the proposed value only if the settings store accepted it.
    // Readback checks the current defaults domain, not a disk flush.
    func commit(_ proposed: Value) -> Bool {
        guard problem == nil, let data = try? JSONEncoder().encode(proposed) else { return false }
        defaults.set(data, forKey: key)
        guard defaults.data(forKey: key) == data else { return false }
        value = proposed
        return true
    }

    @discardableResult func save() -> Bool {
        guard problem == nil else { return false }
        do { defaults.set(try JSONEncoder().encode(value),forKey: key); return true }
        catch { problem = "Settings could not be saved."; return false }
    }
}
