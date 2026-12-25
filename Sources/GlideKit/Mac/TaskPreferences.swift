import Foundation
import Combine

@MainActor public final class TaskPreferences:ObservableObject {
    public static let shared = TaskPreferences()
    private let store:UserDefaults
    @Published public var mode:ApprovalMode {didSet {store.set(mode.rawValue,forKey:"task.approval")}}
    @Published public var allowed:Set<String> {didSet {store.set(Array(allowed),forKey:"task.auto")}}
    @Published public var symbolicHotKeys:Bool {didSet {store.set(symbolicHotKeys,forKey:"task.symbolicHotKeys")}}
    @Published public var warmCapture:Bool {didSet {store.set(warmCapture,forKey:"task.warmCapture")}}
    @Published public var autoTarget:Bool {didSet {store.set(autoTarget,forKey:"task.autoTarget")}}
    @Published public var trusted:[String] {didSet {store.set(trusted,forKey:"task.apps")}}
    var workflows:[String:SavedWorkflow] {
        get {
            guard let data = store.data(forKey:"task.workflows") else {return [:]}
            return (try? JSONDecoder().decode([String:SavedWorkflow].self,from:data)) ?? [:]
        }
        set {store.set(try? JSONEncoder().encode(newValue),forKey:"task.workflows")}
    }
    public init(store:UserDefaults = .standard) {
        self.store = store
        mode = ApprovalMode(rawValue:store.string(forKey:"task.approval") ?? "") ?? .ask
        allowed = Set(store.stringArray(forKey:"task.auto") ?? [])
        symbolicHotKeys = store.bool(forKey:"task.symbolicHotKeys")
        warmCapture = store.bool(forKey:"task.warmCapture")
        autoTarget = store.object(forKey:"task.autoTarget") as? Bool ?? (store === UserDefaults.standard)
        trusted = store.stringArray(forKey:"task.apps") ?? []
    }
}

public typealias GlideAccessPolicy = TaskPreferences
