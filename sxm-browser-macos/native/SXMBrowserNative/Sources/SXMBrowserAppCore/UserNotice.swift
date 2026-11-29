import Foundation

public enum NoticeSeverity: String, Equatable, Hashable, Comparable, Sendable {
    case information
    case success
    case warning
    case error

    public var priority: Int {
        switch self {
        case .success:
            0
        case .information:
            1
        case .warning:
            2
        case .error:
            3
        }
    }

    public static func < (lhs: NoticeSeverity, rhs: NoticeSeverity) -> Bool {
        lhs.priority < rhs.priority
    }
}

public enum NoticeAction: String, Equatable, Hashable, Sendable {
    case retryFolder
    case retryRender
    case showInFinder
    case showScanIssues
    case showMetadataDetails
    case revealCorruptBackup
    case undoLastDeletion = "undoLastDeletion"
}

public struct UserNotice: Identifiable, Equatable, Sendable {
    fileprivate enum DeduplicationIdentifier: Hashable {
        case category(String)
        case title(String)
    }

    public let id: UUID
    public let title: String
    public let message: String
    public let severity: NoticeSeverity
    public let actions: [NoticeAction]
    public let category: String?

    public var deduplicationKey: String {
        category ?? title
    }

    fileprivate var deduplicationIdentifier: DeduplicationIdentifier {
        if let category {
            return .category(category)
        }
        return .title(title)
    }

    public init(
        id: UUID = UUID(),
        title: String,
        message: String,
        severity: NoticeSeverity,
        actions: [NoticeAction] = [],
        category: String? = nil
    ) {
        let trimmedCategory = category?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.id = id
        self.title = title
        self.message = message
        self.severity = severity
        self.actions = actions
        self.category = (trimmedCategory?.isEmpty == false)
            ? trimmedCategory
            : nil
    }
}

public struct NoticePresentationState: Equatable, Sendable {
    public private(set) var bannerQueue: [UserNotice]
    public private(set) var toast: UserNotice?

    public var banner: UserNotice? {
        bannerQueue.first
    }

    public init(
        banner: UserNotice? = nil,
        toast: UserNotice? = nil
    ) {
        self.bannerQueue = banner.map { [$0] } ?? []
        self.toast = toast
    }

    public init(
        bannerQueue: [UserNotice],
        toast: UserNotice? = nil
    ) {
        self.bannerQueue = []
        self.toast = toast
        for notice in bannerQueue {
            presentBanner(notice)
        }
    }

    public mutating func presentBanner(_ notice: UserNotice) {
        let identifier = notice.deduplicationIdentifier
        bannerQueue.removeAll {
            $0.id == notice.id || $0.deduplicationIdentifier == identifier
        }
        let insertionIndex = bannerQueue.firstIndex {
            $0.severity < notice.severity
        } ?? bannerQueue.endIndex
        bannerQueue.insert(notice, at: insertionIndex)
    }

    public mutating func presentToast(_ notice: UserNotice) {
        toast = notice
    }

    @discardableResult
    public mutating func dismissBanner(id: UUID) -> Bool {
        guard let index = bannerQueue.firstIndex(where: { $0.id == id }) else {
            return false
        }
        bannerQueue.remove(at: index)
        return true
    }

    @discardableResult
    public mutating func dismissToast(id: UUID) -> Bool {
        guard toast?.id == id else { return false }
        toast = nil
        return true
    }

    public mutating func clearBanner() {
        bannerQueue.removeAll()
    }

    public mutating func clearToast() {
        toast = nil
    }

    public mutating func clear() {
        bannerQueue.removeAll()
        toast = nil
    }
}
