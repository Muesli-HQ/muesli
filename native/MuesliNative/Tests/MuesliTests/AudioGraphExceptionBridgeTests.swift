import AVFoundation
import AudioGraphExceptionBridge
import AudioGraphTestSupport
import CoreAudio
import Testing
@testable import MuesliNativeApp

@Suite("AVFAudio exception boundary")
struct AudioGraphExceptionBridgeTests {
    @Test("input state reads return a format or a bridged error")
    func inputStateReadIsContained() {
        let state = MuesliAudioGraphReadInputState(AVAudioEngine())

        #expect(state.outputFormat != nil || state.error != nil)
    }

    @Test("invalid input routing returns an error instead of escaping the boundary")
    func invalidInputRouteIsContained() {
        let error = MuesliAudioGraphSetInputDevice(AVAudioEngine(), AudioObjectID.max)

        #expect(error != nil)
    }

    @Test("AudioInputDeviceSelection routes through ObjC exception boundary without aborting")
    func preferredInputDeviceSelectionContainsExceptions() {
        let faultEngine = MuesliFaultInjectingAudioEngine()
        AudioInputDeviceSelection.applyPreferredInputDeviceID(
            AudioObjectID.max,
            to: faultEngine,
            logPrefix: "test"
        )
    }
}
