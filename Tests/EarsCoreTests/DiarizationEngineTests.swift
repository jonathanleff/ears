import Foundation
import Testing
@testable import EarsCore

// TS-B10: Existing sessions keep decoding after the engine case rename, and Sortformer is the default.
@Test func diarizationEngineRawValuesRemainStable() {
    #expect(DiarizationEngine.sortformerHybrid.rawValue == "experimentalSortformerHybrid")
    #expect(DiarizationEngine.fluidAudioVBx.rawValue == "fluidAudioVBx")
    #expect(DiarizationEngine(rawValue: "experimentalSortformerHybrid") == .sortformerHybrid)
    #expect(DiarizationEngine.defaultPreference == .sortformerHybrid)
    #expect(DiarizationEngine.allCases.map(\.displayName) == ["Sortformer hybrid", "Standard VBx"])
}
