import XCTest
@testable import LLimit

final class AntigravityUsageTests: XCTestCase {
    private let sample = #"""
    {"conversation_id":"","status":"SUCCESS","response":"Gemini Models\tWeekly Limit Remaining\t68%\t2026-12-08T06:08:56Z\n",
     "duration_seconds":0,"num_turns":0,"usage":{"input_tokens":0,"output_tokens":0,"total_tokens":0},
     "command":{"name":"usage","data":{"description":"Within each group, models share a weekly limit and a 5-hour limit.",
      "groups":[
       {"name":"Gemini Models","description":"Models within this group: Gemini 4 Neon",
        "buckets":[
         {"id":"gemini-weekly","name":"Weekly Limit Remaining","window":"weekly","remaining_fraction":0.6820973753929138,"reset_time":"2026-12-08T06:08:56Z"},
         {"id":"gemini-5h","name":"Five Hour Limit Remaining","window":"5h","remaining_fraction":0.9415825605392456,"reset_time":"2026-12-03T14:04:50Z"}]},
       {"name":"Claude and GPT models","description":"Models within this group: Claude Opus 5.5",
        "buckets":[
         {"id":"3p-weekly","name":"Weekly Limit Remaining","window":"weekly","remaining_fraction":1,"reset_time":"1970-01-01T00:00:00Z"},
         {"id":"3p-5h","name":"Five Hour Limit Remaining","window":"5h","remaining_fraction":1,"reset_time":"1970-01-01T00:00:00Z"}]}]}}}
    """#

    func testGroupsBecomeLabeledWindows() throws {
        let snapshot = try AntigravityUsageAPI.parse(Data(sample.utf8))
        XCTAssertEqual(snapshot.windows.map(\.label), ["Gemini 7d", "Gemini 5h", "Claude/GPT 7d", "Claude/GPT 5h"])
        XCTAssertEqual(try XCTUnwrap(snapshot.windows[0].usedPercent), 1 - 0.6820973753929138, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(snapshot.windows[2].usedPercent), 0, accuracy: 1e-9)
    }

    func testEpochResetMeansNoReset() throws {
        let snapshot = try AntigravityUsageAPI.parse(Data(sample.utf8))
        XCTAssertNotNil(snapshot.windows[0].resetsAt)
        XCTAssertNil(snapshot.windows[2].resetsAt)
        XCTAssertNil(snapshot.windows[3].resetsAt)
    }

    func testWeeklyWindowsFeedTheHistoryChart() {
        XCTAssertEqual(UsageHistory.seriesName(for: "Gemini 7d"), "Gemini")
        XCTAssertNil(UsageHistory.seriesName(for: "Gemini 5h"))
    }

    func testFailureStatusSurfacesSignInError() {
        let json = #"{"status":"ERROR","response":"You are not signed in. Run agy to log in."}"#
        XCTAssertThrowsError(try AntigravityUsageAPI.parse(Data(json.utf8))) { error in
            XCTAssertEqual(error.localizedDescription, "Not signed in — run `agy` in Terminal")
        }
    }

    func testNonJSONOutputIsReportedAsFailure() {
        XCTAssertThrowsError(try AntigravityUsageAPI.parse(Data("network unreachable\n".utf8))) { error in
            XCTAssertEqual(error.localizedDescription, "Antigravity: network unreachable")
        }
    }
}
