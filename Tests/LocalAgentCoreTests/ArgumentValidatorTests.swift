import XCTest

@testable import LocalAgentCore

final class ArgumentValidatorTests: XCTestCase {
    let schema = Schema.object(
        [
            "path": Schema.string("path"),
            "count": Schema.integer("count", minimum: 1, maximum: 10),
            "recursive": Schema.boolean("flag"),
            "ratio": ["type": "number"],
            "mode": ["type": "string", "enum": ["fast", "slow"]],
            "tags": ["type": "array", "items": ["type": "string"]],
            "options": ["type": "object"],
        ],
        required: ["path"])

    func testValidArgumentsPassUnchanged() throws {
        let result = try ArgumentValidator.validate(["path": "a.txt", "count": 3, "recursive": true], schema: schema)
        XCTAssertEqual(result["path"], "a.txt")
        XCTAssertEqual(result["count"], 3)
        XCTAssertEqual(result["recursive"], true)
    }

    func testMissingRequired() {
        XCTAssertThrowsError(try ArgumentValidator.validate(["count": 2], schema: schema)) { error in
            XCTAssertTrue(error.localizedDescription.contains("path"))
        }
        XCTAssertThrowsError(try ArgumentValidator.validate(["path": nil], schema: schema))
    }

    func testCoercesStringsFromSmallModels() throws {
        let result = try ArgumentValidator.validate(
            ["path": 42, "count": "5", "recursive": "true", "ratio": "0.5"], schema: schema)
        XCTAssertEqual(result["path"], "42")
        XCTAssertEqual(result["count"], 5)
        XCTAssertEqual(result["recursive"], true)
        XCTAssertEqual(result["ratio"]?.doubleValue, 0.5)
    }

    func testRangeAndEnum() {
        XCTAssertThrowsError(try ArgumentValidator.validate(["path": "x", "count": 0], schema: schema))
        XCTAssertThrowsError(try ArgumentValidator.validate(["path": "x", "count": 11], schema: schema))
        XCTAssertThrowsError(try ArgumentValidator.validate(["path": "x", "mode": "medium"], schema: schema))
        XCTAssertNoThrow(try ArgumentValidator.validate(["path": "x", "mode": "fast"], schema: schema))
    }

    func testWrongTypesRejected() {
        XCTAssertThrowsError(try ArgumentValidator.validate(["path": ["a"]], schema: schema))
        XCTAssertThrowsError(try ArgumentValidator.validate(["path": "x", "count": "many"], schema: schema))
        XCTAssertThrowsError(try ArgumentValidator.validate(["path": "x", "recursive": "maybe"], schema: schema))
    }

    func testJSONInStringForArraysAndObjects() throws {
        let result = try ArgumentValidator.validate(
            ["path": "x", "tags": "[\"a\", \"b\"]", "options": "{\"k\": 1}"], schema: schema)
        XCTAssertEqual(result["tags"], ["a", "b"])
        XCTAssertEqual(result["options"], ["k": 1])
    }

    func testUnknownKeysDropped() throws {
        let result = try ArgumentValidator.validate(["path": "x", "surprise": "rm -rf /"], schema: schema)
        XCTAssertNil(result["surprise"])
    }
}
