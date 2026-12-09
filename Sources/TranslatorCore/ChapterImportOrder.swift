import Foundation

public struct ChapterImportOrder: Sendable {
    public struct Chapter: Identifiable, Sendable {
        public let id = UUID()
        public let url: URL
        public let modifiedAt: Date?
        fileprivate let arrival: Int
    }

    public enum Sort: CaseIterable, Sendable {
        case nameAscending, nameDescending, oldestFirst, newestFirst, arrival
    }

    public private(set) var chapters: [Chapter] = []
    /// nil means the user has chosen a manual order.
    public private(set) var sort: Sort? = .nameAscending
    private var nextArrival = 0

    public init() {}

    public mutating func append(_ urls: [URL], modifiedAt: (URL) -> Date?) {
        var paths = Set(chapters.map { $0.url.standardizedFileURL.path })
        for url in urls where url.isFileURL && url.pathExtension.lowercased() == "txt" {
            guard paths.insert(url.standardizedFileURL.path).inserted else { continue }
            chapters.append(Chapter(url: url, modifiedAt: modifiedAt(url), arrival: nextArrival))
            nextArrival += 1
        }
        if let sort { apply(sort) }
    }

    public mutating func apply(_ sort: Sort) {
        self.sort = sort
        chapters.sort { lhs, rhs in
            switch sort {
            case .arrival:
                break
            case .nameAscending, .nameDescending:
                let comparison = lhs.url.lastPathComponent.localizedStandardCompare(rhs.url.lastPathComponent)
                if comparison != .orderedSame {
                    return comparison == (sort == .nameAscending ? .orderedAscending : .orderedDescending)
                }
            case .oldestFirst, .newestFirst:
                switch (lhs.modifiedAt, rhs.modifiedAt) {
                case let (left?, right?) where left != right:
                    return sort == .oldestFirst ? left < right : left > right
                case (_?, nil): return true
                case (nil, _?): return false
                default: break
                }
            }
            return lhs.arrival < rhs.arrival
        }
    }

    @discardableResult
    public mutating func move(_ id: UUID, to targetID: UUID) -> Bool {
        guard id != targetID,
              let origin = chapters.firstIndex(where: { $0.id == id }),
              let target = chapters.firstIndex(where: { $0.id == targetID }) else { return false }
        let chapter = chapters.remove(at: origin)
        chapters.insert(chapter, at: target)
        sort = nil
        return true
    }

    public mutating func remove(_ id: UUID) {
        chapters.removeAll { $0.id == id }
    }
}
