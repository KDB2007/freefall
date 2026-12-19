import XCTest
@testable import FreefallCore

final class VoiceIntentTests: XCTestCase {

    func testStopPhrasesAbort() {
        for text in ["stop", "Stop!", "stop it", "stop it.", "cancel", "abort", "quit",
                     "never mind", "Never mind.", "nevermind", "forget it", "forget it!"] {
            XCTAssertEqual(VoiceIntent.classify(text), .abort, text)
        }
    }

    func testShortAbortWithTrailingFillerStillAborts() {
        XCTAssertEqual(VoiceIntent.classify("stop now"), .abort)
        XCTAssertEqual(VoiceIntent.classify("stop that please"), .abort)
        XCTAssertEqual(VoiceIntent.classify("never mind, cancel it"), .abort)
    }

    func testLongRequestStartingWithStopIsNotAnAbort() {
        XCTAssertEqual(VoiceIntent.classify("stop the music and open Mail"), .instruction)
        XCTAssertEqual(VoiceIntent.classify("stop the music and open Mail please"), .instruction)
    }

    func testRequestWithContentAfterStopIsNotAnAbort() {
        XCTAssertEqual(VoiceIntent.classify("stop the music"), .instruction)
        XCTAssertEqual(VoiceIntent.classify("cancel all my meetings"), .instruction)
        XCTAssertEqual(VoiceIntent.classify("stop now"), .abort)
        XCTAssertEqual(VoiceIntent.classify("stop it please"), .abort)
    }

    func testSteerPhrases() {
        for text in ["no, instead open Safari", "no instead open Safari", "actually open Mail",
                     "Actually, scroll down", "wait, open Notes", "Wait!"] {
            XCTAssertEqual(VoiceIntent.classify(text), .steer, text)
        }
    }

    func testOtherAndEmptyUtterancesAreInstructions() {
        for text in ["", "   ", "open Safari", "please stop", "no, open Safari", "stopwatch time"] {
            XCTAssertEqual(VoiceIntent.classify(text), .instruction, text)
        }
    }
}
