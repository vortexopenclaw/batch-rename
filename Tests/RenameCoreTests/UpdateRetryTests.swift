import XCTest
@testable import RenameCore

/// Answers each request with the next scripted reply. The last reply repeats.
final class RetryFixture: URLProtocol {
    enum Reply { case status(Int), failure(URLError.Code), body(Data), cutOff(Data) }
    private static let lock = NSLock()
    private static var replies: [Reply] = [], count = 0
    static func script(_ next: [Reply]) { lock.withLock { replies = next; count = 0 } }
    static var requests: Int { lock.withLock { count } }
    private static func next() -> Reply { lock.withLock { count += 1; return replies.count > 1 ? replies.removeFirst() : replies[0] } }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        func respond(_ status: Int) { client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed) }
        switch Self.next() {
        case .status(let status): respond(status); client?.urlProtocolDidFinishLoading(self)
        case .failure(let code): client?.urlProtocol(self, didFailWithError: URLError(code))
        case .body(let data): respond(200); client?.urlProtocol(self, didLoad: data); client?.urlProtocolDidFinishLoading(self)
        case .cutOff(let data): respond(200); client?.urlProtocol(self, didLoad: data); client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
        }
    }
    override func stopLoading() {}
}

final class UpdateRetryTests: ScratchTestCase {
    private let url = URL(string: "https://example.invalid/update")!, good = Data("fixture".utf8)
    private let unreachable = "The update server could not be reached. Try again in a few minutes."
    private var configuration: URLSessionConfiguration { let c = URLSessionConfiguration.ephemeral; c.protocolClasses = [RetryFixture.self]; return c }
    private func fetcher(_ delays: [TimeInterval] = [0, 0]) -> UpdateFetcher { UpdateFetcher(userAgent: "test", retryDelays: delays) }
    private func fetch(_ replies: [RetryFixture.Reply], limit: Int = 100) async throws -> Data {
        RetryFixture.script(replies)
        return try await fetcher().fetch(url, limit: limit, configuration: configuration)
    }

    func testTransientFailuresAreRetried() async throws {
        let transient: [RetryFixture.Reply] = [.status(500), .status(503), .status(522), .status(429), .failure(.timedOut), .failure(.networkConnectionLost), .failure(.cannotConnectToHost), .cutOff(Data("fix".utf8))]
        for reply in transient {
            let data = try await fetch([reply, reply, .body(good)])
            XCTAssertEqual(data, good, "\(reply)"); XCTAssertEqual(RetryFixture.requests, 3)
        }
    }
    func testRetriesAreBoundedAndExplainedPlainly() async throws {
        for reply in [.status(503), .failure(.timedOut), .failure(.notConnectedToInternet)] as [RetryFixture.Reply] {
            do { _ = try await fetch([reply]); XCTFail("Accepted \(reply)") } catch { XCTAssertEqual(error.localizedDescription, unreachable, "\(reply)") }
            XCTAssertEqual(RetryFixture.requests, 3)
        }
        XCTAssertEqual(UpdateFetcher(userAgent: "test").retryDelays.count, 2)
    }
    func testRejectionsAreNotRetried() async throws {
        for (reply, limit) in [(.status(404), 100), (.status(302), 100), (.status(403), 100), (.body(good), 3), (.failure(.serverCertificateUntrusted), 100)] as [(RetryFixture.Reply, Int)] {
            do { _ = try await fetch([reply, .body(Data("ok".utf8))], limit: limit); XCTFail("Accepted \(reply)") } catch { XCTAssertNotEqual(error.localizedDescription, unreachable, "\(reply)") }
            XCTAssertEqual(RetryFixture.requests, 1, "\(reply)")
        }
    }
    func testArchiveRetryStartsFromAnEmptyFile() async throws {
        let file = root.appendingPathComponent("release.zip")
        RetryFixture.script([.cutOff(Data(repeating: 1, count: 100_000)), .status(502), .body(good)])
        let digest = try await fetcher().download(url, to: file, limit: 200_000, configuration: configuration)
        XCTAssertEqual(digest, sha256Hex(good)); XCTAssertEqual(try Data(contentsOf: file), good); XCTAssertEqual(try posixMode(file), 0o600)
        RetryFixture.script([.status(503)])
        let failed = root.appendingPathComponent("failed.zip")
        do { _ = try await fetcher().download(url, to: failed, limit: 100, configuration: configuration); XCTFail("Accepted") } catch { XCTAssertEqual(error.localizedDescription, unreachable) }
        XCTAssertEqual(RetryFixture.requests, 3); XCTAssertFalse(exists(failed.path))
        // An existing file is never replaced, not even by a retry.
        RetryFixture.script([.body(Data("other".utf8))])
        do { _ = try await fetcher().download(url, to: file, limit: 100, configuration: configuration); XCTFail("Overwrote") } catch {}
        XCTAssertEqual(RetryFixture.requests, 0); XCTAssertEqual(try Data(contentsOf: file), good)
    }
    func testCancellationStopsRetrying() async throws {
        RetryFixture.script([.status(503)])
        let slow = fetcher([30, 30]), configuration = configuration, url = url
        let task = Task { try await slow.fetch(url, limit: 100, configuration: configuration) }
        let deadline = Date().addingTimeInterval(10)
        while RetryFixture.requests == 0, Date() < deadline { try await Task.sleep(nanoseconds: 5_000_000) }
        let start = Date()
        task.cancel()
        let result = await task.result
        XCTAssertThrowsError(try result.get()) { XCTAssertNotEqual($0.localizedDescription, unreachable) }
        XCTAssertLessThan(-start.timeIntervalSinceNow, 10); XCTAssertEqual(RetryFixture.requests, 1)
    }
}
