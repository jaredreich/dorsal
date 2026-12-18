import Foundation
import Testing
@testable import MusicClient

struct LoggingTests {
    @Test func redactionDropsQueryAndCredentials() throws {
        let url = try #require(URL(string: "https://user:secret@music.example.com:4533/rest/stream?u=me&t=token&s=salt#frag"))
        #expect(url.redactedForLogging == "https://music.example.com:4533/rest/stream?<redacted>")
    }

    @Test func redactionKeepsPlainURL() throws {
        let url = try #require(URL(string: "http://192.168.1.5:8096/Audio/abc/stream"))
        #expect(url.redactedForLogging == "http://192.168.1.5:8096/Audio/abc/stream")
    }
}
