import XCTest
@testable import WalkieTalkie

final class ChannelTests: XCTestCase {
    func testKeyIsDeterministic() {
        XCTAssertEqual(Channel.key(for: "family").withUnsafeBytes { Data($0) },
                        Channel.key(for: "family").withUnsafeBytes { Data($0) })
    }

    func testDifferentChannelsGetDifferentKeysAndTopics() {
        XCTAssertNotEqual(Channel.key(for: "family").withUnsafeBytes { Data($0) },
                           Channel.key(for: "office").withUnsafeBytes { Data($0) })
        XCTAssertNotEqual(Channel.topic(for: "family"), Channel.topic(for: "office"))
    }

    func testTopicNeverContainsTheChannelName() {
        let topic = Channel.topic(for: "super-secret-channel")
        XCTAssertFalse(topic.contains("super-secret-channel"))
    }

    func testTopicIsStableAcrossCalls() {
        XCTAssertEqual(Channel.topic(for: "family"), Channel.topic(for: "family"))
    }
}
