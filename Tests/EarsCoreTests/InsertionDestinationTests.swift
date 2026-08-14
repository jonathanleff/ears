import Foundation
import Testing
@testable import EarsCore

@Test func destinationCatalogKeepsOnlySafeForegroundApplicationsAndSortsThem() {
    // TS-53-10: The chooser excludes Ears, agents, terminated apps, and incomplete identities.
    let descriptors = [
        RunningApplicationDescriptor(processIdentifier: 4, bundleIdentifier: "com.apple.Notes", name: "Notes", isRegular: true, isTerminated: false),
        RunningApplicationDescriptor(processIdentifier: 2, bundleIdentifier: "com.apple.Safari", name: "Safari", isRegular: true, isTerminated: false),
        RunningApplicationDescriptor(processIdentifier: 1, bundleIdentifier: "com.jonathan.ears", name: "Ears", isRegular: true, isTerminated: false),
        RunningApplicationDescriptor(processIdentifier: 3, bundleIdentifier: "agent", name: "Agent", isRegular: false, isTerminated: false),
        RunningApplicationDescriptor(processIdentifier: 5, bundleIdentifier: "gone", name: "Gone", isRegular: true, isTerminated: true),
        RunningApplicationDescriptor(processIdentifier: 6, bundleIdentifier: nil, name: "Unknown", isRegular: true, isTerminated: false),
    ]

    let destinations = InsertionDestinationCatalog.eligibleDestinations(
        from: descriptors,
        ownBundleIdentifier: "com.jonathan.ears"
    )

    #expect(destinations.map(\.name) == ["Notes", "Safari"])
    #expect(destinations.map(\.processIdentifier) == [4, 2])
}

@Test func destinationValidationRejectsPidReuseAndApplicationExit() {
    // TS-53-11: Confirmation revalidates the exact process and bundle before insertion.
    let destination = InsertionDestination(
        processIdentifier: 42,
        bundleIdentifier: "com.apple.Notes",
        name: "Notes"
    )
    let exact = RunningApplicationDescriptor(
        processIdentifier: 42,
        bundleIdentifier: "com.apple.Notes",
        name: "Notes",
        isRegular: true,
        isTerminated: false
    )
    var reusedPID = exact
    reusedPID.bundleIdentifier = "com.example.Imposter"
    var terminated = exact
    terminated.isTerminated = true

    #expect(InsertionDestinationCatalog.isValid(destination, for: exact))
    #expect(!InsertionDestinationCatalog.isValid(destination, for: reusedPID))
    #expect(!InsertionDestinationCatalog.isValid(destination, for: terminated))
    #expect(!InsertionDestinationCatalog.isValid(destination, for: nil))
}

@Test func destinationPreselectionUsesPreviousAppOnlyWhenItIsStillEligible() {
    // TS-53-12: The chooser suggests the detected app but never confirms it implicitly.
    let notes = InsertionDestination(processIdentifier: 10, bundleIdentifier: "com.apple.Notes", name: "Notes")
    let safari = InsertionDestination(processIdentifier: 11, bundleIdentifier: "com.apple.Safari", name: "Safari")
    let stale = InsertionDestination(processIdentifier: 12, bundleIdentifier: "com.example.Gone", name: "Gone")

    #expect(InsertionDestinationCatalog.preselectedID(in: [notes, safari], suggested: safari) == safari.id)
    #expect(InsertionDestinationCatalog.preselectedID(in: [notes, safari], suggested: stale) == notes.id)
    #expect(InsertionDestinationCatalog.preselectedID(in: [], suggested: safari) == nil)
}
