import Foundation
import Testing
@testable import AgentWakeCore

struct OrderedJSONTests {
    @Test func aDocumentSurvivesARoundTripUnchanged() throws {
        let source = """
        {
          "z": 1,
          "a": 0.1,
          "big": 12345678901234567890,
          "exp": 1.50e+10,
          "text": "tab\\there \\"quoted\\" back\\\\slash / emoji \\ud83d\\ude00 é",
          "nested": {
            "empty": {},
            "list": [
              true,
              false,
              null,
              []
            ]
          }
        }

        """
        let value = try OrderedJSON.parse(Data(source.utf8))
        let output = String(decoding: value.serialized(), as: UTF8.self)

        #expect(output.contains("\"a\": 0.1,"))
        #expect(output.contains("\"big\": 12345678901234567890,"))
        #expect(output.contains("\"exp\": 1.50e+10,"))
        #expect(output.contains("emoji 😀 é"))
        #expect(value.members?.map(\.key) == ["z", "a", "big", "exp", "text", "nested"])
        #expect(try OrderedJSON.parse(Data(output.utf8)) == value)
        #expect(try JSONSerialization.jsonObject(with: Data(output.utf8)) is [String: Any])
        // Already in the canonical layout, so not a single byte moves.
        #expect(try OrderedJSON.parse(value.serialized()).serialized() == value.serialized())
    }

    @Test func editingOneKeyLeavesTheOthersInPlace() throws {
        var value = try OrderedJSON.parse(Data(#"{"first": 1, "second": {"keep": true}, "third": 3}"#.utf8))
        value["second"] = .string("replaced")
        value["added"] = .bool(true)
        value["first"] = nil
        #expect(value.members?.map(\.key) == ["second", "third", "added"])
    }

    @Test func malformedInputIsRejected() {
        for bad in ["", "{", #"{"a":}"#, #"{"a":1,}"#, "[1 2]", #"{"a":01}"#, #"{"a":"unterminated}"#, "{} trailing", #"{'a':1}"#, "// comment\n{}"] {
            #expect(throws: OrderedJSON.ParseError.self) {
                try OrderedJSON.parse(Data(bad.utf8))
            }
        }
    }
}
