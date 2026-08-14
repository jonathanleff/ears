import Foundation

public struct RunningApplicationDescriptor: Equatable, Sendable {
    public var processIdentifier: Int32
    public var bundleIdentifier: String?
    public var name: String?
    public var isRegular: Bool
    public var isTerminated: Bool

    public init(
        processIdentifier: Int32,
        bundleIdentifier: String?,
        name: String?,
        isRegular: Bool,
        isTerminated: Bool
    ) {
        self.processIdentifier = processIdentifier
        self.bundleIdentifier = bundleIdentifier
        self.name = name
        self.isRegular = isRegular
        self.isTerminated = isTerminated
    }
}

public struct InsertionDestination: Identifiable, Hashable, Sendable {
    public var id: String { "\(processIdentifier):\(bundleIdentifier)" }
    public let processIdentifier: Int32
    public let bundleIdentifier: String
    public let name: String

    public init(processIdentifier: Int32, bundleIdentifier: String, name: String) {
        self.processIdentifier = processIdentifier
        self.bundleIdentifier = bundleIdentifier
        self.name = name
    }
}

public enum InsertionDestinationCatalog {
    public static func eligibleDestinations(
        from applications: [RunningApplicationDescriptor],
        ownBundleIdentifier: String?
    ) -> [InsertionDestination] {
        applications.compactMap { application in
            guard application.processIdentifier > 0,
                  application.isRegular,
                  !application.isTerminated,
                  let bundleIdentifier = application.bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !bundleIdentifier.isEmpty,
                  bundleIdentifier != ownBundleIdentifier,
                  let name = application.name?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !name.isEmpty else { return nil }
            return InsertionDestination(
                processIdentifier: application.processIdentifier,
                bundleIdentifier: bundleIdentifier,
                name: name
            )
        }
        .sorted { lhs, rhs in
            let comparison = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
            if comparison == .orderedSame { return lhs.bundleIdentifier < rhs.bundleIdentifier }
            return comparison == .orderedAscending
        }
    }

    public static func isValid(
        _ destination: InsertionDestination,
        for application: RunningApplicationDescriptor?
    ) -> Bool {
        guard let application else { return false }
        return application.processIdentifier == destination.processIdentifier
            && application.bundleIdentifier == destination.bundleIdentifier
            && application.isRegular
            && !application.isTerminated
    }

    public static func preselectedID(
        in destinations: [InsertionDestination],
        suggested: InsertionDestination?
    ) -> InsertionDestination.ID? {
        if let suggested, destinations.contains(where: { $0.id == suggested.id }) {
            return suggested.id
        }
        return destinations.first?.id
    }
}
