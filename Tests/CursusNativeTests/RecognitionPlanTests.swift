import Testing
import CursusCore
@testable import CursusVox

// Grok is the default; on-device Apple speech is the backup.
@Test func cloudFirstFallsBackToOnDeviceWhenItIsReady() {
    #expect(RecognitionPlan.engines(selected: .cloud, cloudKey: true, appleReady: true) == [.cloud, .apple])
    #expect(RecognitionPlan.engines(selected: .cloud, cloudKey: true, appleReady: false) == [.cloud])
}
@Test func missingCloudKeyGoesStraightToOnDevice() {
    #expect(RecognitionPlan.engines(selected: .cloud, cloudKey: false, appleReady: true) == [.apple])
    #expect(RecognitionPlan.engines(selected: .cloud, cloudKey: false, appleReady: false).isEmpty)
}
@Test func choosingAppleNeverSendsAudioToTheCloud() {
    #expect(RecognitionPlan.engines(selected: .apple, cloudKey: true, appleReady: true) == [.apple])
    #expect(RecognitionPlan.engines(selected: .apple, cloudKey: true, appleReady: false).isEmpty)
}
@Test func cloudLeavesTimeForAnOnDeviceRetryInsideTheFinalizationDeadline() {
    #expect(CloudSpeech.requestTimeout < 15)
}

@Test func localSpeechReadinessReflectsAuthorizationAndAssets() {
    let allowed = Availability(frameworkAvailable: true, localeSupported: true, assetsInstalled: true,
                               microphone: .authorized, speech: .authorized)
    let ready = LocalSpeechReadiness(availability: allowed)
    #expect(ready.status == .ready)
    #expect(LocalSpeechReadiness.homeStatus(nil) == "Checking speech…")
    #expect(LocalSpeechReadiness.homeStatus(ready) == nil)
    #expect(ready.message == "On-device speech ready")
    var microphoneDenied = allowed
    microphoneDenied.microphone = .denied
    let mic = LocalSpeechReadiness(availability: microphoneDenied)
    #expect(mic.status == .needsAttention)
    #expect(LocalSpeechReadiness.homeStatus(mic) == "Needs setup")
    #expect(mic.message == "Microphone authorization unavailable")
    var speechDenied = allowed
    speechDenied.speech = .denied
    let speech = LocalSpeechReadiness(availability: speechDenied)
    #expect(speech.status == .needsAttention)
    #expect(speech.message == "Speech authorization unavailable")
    var missingAssets = allowed
    missingAssets.assetsInstalled = false
    let assets = LocalSpeechReadiness(availability: missingAssets)
    #expect(assets.status == .needsAttention)
    #expect(assets.message == missingAssets.explanation)
}
