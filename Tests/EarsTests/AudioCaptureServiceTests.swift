import ScreenCaptureKit
import Testing
@testable import Ears

@Test func microphoneUsesIndependentCapturePath() {
    let configuration = AudioCaptureService.makeStreamConfiguration()

    #expect(configuration.captureMicrophone == false)
    #expect(AudioCaptureService.screenCaptureOutputTypes == [.audio])
}
