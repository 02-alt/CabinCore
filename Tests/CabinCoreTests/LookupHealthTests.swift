import XCTest
@testable import CabinCore

final class LookupHealthTests: XCTestCase {
    private func response(_ code: Int) -> URLResponse {
        HTTPURLResponse(url: URL(string: "https://example.org")!, statusCode: code, httpVersion: nil, headerFields: nil)!
    }

    func testTransientResponses() {
        XCTAssertTrue(CabinHTTP.isTransient(nil))               // offline / timeout
        XCTAssertTrue(CabinHTTP.isTransient(response(429)))
        XCTAssertTrue(CabinHTTP.isTransient(response(503)))
        XCTAssertFalse(CabinHTTP.isTransient(response(200)))
        XCTAssertFalse(CabinHTTP.isTransient(response(404)))    // a definite "not there"
    }

    func testFailureIsScopedToItsLookup() async {
        let a = LookupHealth(), b = LookupHealth()
        await LookupHealth.$current.withValue(a) {
            // Reaches child tasks too (async let / task groups inside a lookup).
            async let child: Void = { LookupHealth.current?.markFailed() }()
            await child
        }
        await LookupHealth.$current.withValue(b) { _ = LookupHealth.current }
        XCTAssertTrue(a.failed)
        XCTAssertFalse(b.failed)
        XCTAssertNil(LookupHealth.current)
    }
}
