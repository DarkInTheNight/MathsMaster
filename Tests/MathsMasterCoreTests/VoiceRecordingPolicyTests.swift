import XCTest
@testable import MathsMasterCore

final class VoiceRecordingPolicyTests: XCTestCase {
    func testFormatting() {
        XCTAssertEqual(VoiceRecordingPolicy.formatElapsed(0), "0:00")
        XCTAssertEqual(VoiceRecordingPolicy.formatElapsed(7), "0:07")
        XCTAssertEqual(VoiceRecordingPolicy.formatElapsed(65), "1:05")
        XCTAssertEqual(VoiceRecordingPolicy.formatElapsed(754), "12:34")
        XCTAssertEqual(VoiceRecordingPolicy.formatElapsed(-3), "0:00")
    }

    func testNoTwoMinuteCap() {
        XCTAssertFalse(VoiceRecordingPolicy.shouldAutoStop(elapsedSeconds: 120))
        XCTAssertFalse(VoiceRecordingPolicy.shouldAutoStop(elapsedSeconds: 600))
        XCTAssertEqual(VoiceRecordingPolicy.maxRecordingSeconds, 1800)
        XCTAssertTrue(VoiceRecordingPolicy.shouldAutoStop(elapsedSeconds: 1800))
        XCTAssertGreaterThanOrEqual(VoiceRecordingPolicy.transcribeTimeout, 300)
    }
}
