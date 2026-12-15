import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
#if SWIFT_PACKAGE
@testable import BearCore
#else
@testable import BearMusic
#endif

private final class CloudOfferFixture: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let body = """
        {"code":200,"data":[{"id":42,"code":200,"url":"https://m801.music.126.net/\(UUID()).mp3","br":320000}]}
        """
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

final class CloudAudioTests: XCTestCase {
    func testRetryRefreshesCloudOfferBeforeItsNormalExpiry() async {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CloudOfferFixture.self]
        let lookup = CloudAudioLookup(configuration: config)
        let first = await lookup.get("42", standard: false)
        let cached = await lookup.get("42", standard: false)
        let refreshed = await lookup.get("42", standard: false, refresh: true)
        let current = await lookup.get("42", standard: false)
        guard case .available = first, case .available = refreshed else { return XCTFail("Missing offers") }
        XCTAssertEqual(first, cached)
        XCTAssertNotEqual(first, refreshed)
        XCTAssertEqual(current, refreshed)
    }

    func testPublicQualityRequestBatchesIDsWithoutAccountData() throws {
        for limited in [true, false] {
            let request = try XCTUnwrap(CloudAudio.request(["42", "123"], standard: limited))
            let url = try XCTUnwrap(request.url)
            XCTAssertEqual(url.scheme, "https")
            XCTAssertEqual(url.host, "music.163.com")
            let fields = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
            XCTAssertEqual(fields.map(\.name), ["ids", "br"])
            XCTAssertEqual(fields.map(\.value), ["[42,123]", limited ? "128000" : "320000"])
            XCTAssertFalse(request.httpShouldHandleCookies)
        }
        for invalid in ["1,2", "", "-1", "１２３", "123&br=1"] {
            XCTAssertNil(CloudAudio.request([invalid], standard: false))
        }
        XCTAssertNil(CloudAudio.request(Array(repeating: "5", count: 51), standard: false))
    }

    func testActualQualityAndTLSOnlyForRequestedRecordings() throws {
        let payload = Data(#"""
        {"code":200,"data":[
            {"id":42,"code":200,"url":"http://m801.music.126.net/track.mp3","br":128002,"freeTrialInfo":null},
            {"id":43,"code":200,"url":"https://m701.music.126.net/track.mp3","br":320000},
            {"id":44,"code":200,"url":"https://m701.music.126.net/album.flac","type":"flac","br":750000},
            {"id":45,"code":200,"url":"https://m801.music.126.net.unrelated.invalid/track.mp3","br":128000},
            {"id":46,"code":200,"url":"https://m10.music.126.net/other.mp3","br":320000}
        ]}
        """#.utf8)
        let result = CloudAudio.decode(payload, requested: ["42", "43", "44", "45"])
        XCTAssertEqual(result.count, 3)
        XCTAssertEqual(result["42"], .available(try XCTUnwrap(URL(string: "https://m801.music.126.net/track.mp3")), .standard))
        XCTAssertEqual(result["43"], .available(try XCTUnwrap(URL(string: "https://m701.music.126.net/track.mp3")), .exhigh))
        XCTAssertEqual(result["44"], .available(try XCTUnwrap(URL(string: "https://m701.music.126.net/album.flac")), .lossless))
    }

    func testPreviewsAndExplicitDenialsAreNotFullStreams() {
        let payload = Data(#"""
        {"code":200,"data":[
            {"id":42,"code":-110,"url":null},
            {"id":43,"code":200,"url":"https://m701.music.126.net/preview.mp3","br":320000,"freeTrialInfo":{"end":30}},
            {"id":44,"code":200,"url":null}
        ]}
        """#.utf8)
        let result = CloudAudio.decode(payload, requested: ["42", "43", "44"])
        XCTAssertEqual(result, ["42": .restricted, "43": .restricted, "44": .restricted])
        XCTAssertTrue(CloudAudio.decode(Data("bad response".utf8), requested: ["42"]).isEmpty)
    }
}
