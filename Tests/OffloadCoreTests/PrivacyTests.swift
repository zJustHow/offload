import XCTest
@testable import OffloadCore

final class PrivacyTests: XCTestCase {
    func testPIIDetectsRealIdentifiersAndIgnoresLookalikes() {
        XCTAssertTrue(PIIScan.findings(in: "SSN 123-45-6789 on file").contains(.usSSN))
        XCTAssertFalse(PIIScan.containsHighRiskPII("call 000-12-3456 or 666-12-3456"), "invalid SSN areas are not SSNs")
        XCTAssertTrue(PIIScan.findings(in: "card 4111 1111 1111 1111 exp 12/29").contains(.cardNumber))
        XCTAssertFalse(PIIScan.containsHighRiskPII("order 4111 1111 1111 1112"), "fails Luhn, so not a card")
        XCTAssertTrue(PIIScan.findings(in: "身份证 11010519491231002X").contains(.chineseID))
        XCTAssertFalse(PIIScan.containsHighRiskPII("id 110105194912310021"), "bad checksum")
        XCTAssertTrue(PIIScan.findings(in: "My passport number is E12345678").contains(.passport))
        XCTAssertTrue(PIIScan.findings(in: "key sk-abcdefghijklmnopqrstuvwxyz123456").contains(.secretKey))
        XCTAssertTrue(PIIScan.findings(in: "password: hunter2hunter2").contains(.password))
        XCTAssertTrue(PIIScan.findings(in: "银行卡号 6222 0212 3456 7890 123").contains(.bankAccount))
        XCTAssertTrue(PIIScan.findings(in: "The meeting is at 3pm on 2026-03-14, room 4021").isEmpty)
    }

    func testRedactionKeepsContextAndRemovesValues() {
        let (out, kinds) = PIIScan.redact("Pay with card 4111 1111 1111 1111 and passport E12345678, SSN 123-45-6789.")
        XCTAssertFalse(out.contains("4111"))
        XCTAssertFalse(out.contains("E12345678"))
        XCTAssertFalse(out.contains("6789"))
        XCTAssertTrue(out.contains("Pay with card"))
        XCTAssertTrue(out.contains("passport [REDACTED:passport]"), out)
        XCTAssertEqual(kinds, [.cardNumber, .passport, .usSSN])
        XCTAssertEqual(PIIScan.redact("nothing private here").text, "nothing private here")
    }

    func testJSONExtractionHandlesFencesProseAndBracesInStrings() {
        let text = "Here you go:\n```json\n{\"a\": \"has } brace\", \"b\": [1,2]}\n```\nhope that helps {not json}"
        let obj = JSONExtract.firstObject(in: text)
        XCTAssertEqual(obj?["a"] as? String, "has } brace")
        XCTAssertNil(JSONExtract.firstObject(in: "no json {oops"))
    }
}
