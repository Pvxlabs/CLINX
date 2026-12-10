import Foundation

/// A local display preference. It never changes Observer task or execution state.
///
/// `remote == true` marks an entry that mirrors the P620 archive snapshot; local
/// entries keep the historical `UserDefaults` behaviour and are uploaded on the
/// first successful sync.
struct LocalArchiveEntry: Codable, Identifiable, Equatable {
    let id: UUID
    let source: String
    let taskRef: String
    let executionRef: String?
    let title: String
    var archivedAt: String?
    var remote: Bool?

    init(id: UUID, source: String, taskRef: String, executionRef: String?,
         title: String, archivedAt: String? = nil, remote: Bool? = nil) {
        self.id = id
        self.source = source
        self.taskRef = taskRef
        self.executionRef = executionRef
        self.title = title
        self.archivedAt = archivedAt
        self.remote = remote
    }

    func matches(_ task: ObservedTask, source: String) -> Bool {
        self.source == source && taskRef == task.taskRef && executionRef == task.executionRef
    }
}
