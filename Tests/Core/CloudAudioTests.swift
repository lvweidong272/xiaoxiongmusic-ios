import Foundation
import XCTest
#if SWIFT_PACKAGE
@testable import BearCore
#else
@testable import BearMusic
#endif

final class CloudAudioTests: XCTestCase {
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
