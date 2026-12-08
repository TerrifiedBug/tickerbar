import XCTest
@testable import TickerBar

@MainActor
final class TiingoClientTests: XCTestCase {
    private func date(_ iso: String) -> Date {
        ISO8601DateFormatter().date(from: iso)!
    }

    func testSessionsAtEveryBoundaryAndWeekend() {
        let fixtures = [
            ("2026-12-06T19:59:00-05:00", "CLOSED"),
            ("2026-12-06T20:00:00-05:00", "POSTPOST"),
            ("2026-12-07T03:59:00-05:00", "POSTPOST"),
            ("2026-12-07T04:00:00-05:00", "PRE"),
            ("2026-12-07T09:29:00-05:00", "PRE"),
            ("2026-12-07T09:30:00-05:00", "REGULAR"),
            ("2026-12-07T15:59:00-05:00", "REGULAR"),
            ("2026-12-07T16:00:00-05:00", "POST"),
            ("2026-12-07T19:59:00-05:00", "POST"),
            ("2026-12-07T20:00:00-05:00", "POSTPOST"),
            ("2026-12-11T03:00:00-05:00", "POSTPOST"),
            ("2026-12-11T19:59:00-05:00", "POST"),
            ("2026-12-11T20:00:00-05:00", "CLOSED"),
            ("2026-12-12T22:00:00-05:00", "CLOSED")
        ]
        for (timestamp, session) in fixtures {
            XCTAssertEqual(TiingoClient.usMarketState(at: date(timestamp)), session, timestamp)
        }
    }

    func testSessionAndSparklineDatesUseNewYorkDaylightTime() {
        XCTAssertEqual(TiingoClient.usMarketState(at: date("2026-07-06T13:29:00Z")), "PRE")
        XCTAssertEqual(TiingoClient.usMarketState(at: date("2026-07-06T13:30:00Z")), "REGULAR")
        XCTAssertEqual(TiingoClient.sparklineStartDate(at: date("2026-07-06T07:00:00Z")), "2026-07-03")
        XCTAssertEqual(TiingoClient.sparklineStartDate(at: date("2026-07-05T23:00:00Z")), "2026-07-03")
        XCTAssertEqual(TiingoClient.sparklineStartDate(at: date("2026-07-07T06:00:00Z")), "2026-07-06")
        XCTAssertEqual(TiingoClient.sparklineStartDate(at: date("2026-07-07T16:00:00Z")), "2026-07-07")
    }

    func testURLBuildersNormalizeAndEncodeParameters() throws {
        XCTAssertEqual(TiingoClient.batchSnapshotURL(symbols: ["aapl", "MsFt"])?.absoluteString,
                       "https://api.tiingo.com/tiingo/equity/intraday/?tickers=AAPL,MSFT")
        XCTAssertNil(TiingoClient.batchSnapshotURL(symbols: []))
        XCTAssertEqual(TiingoClient.intradayPricesURL(symbol: "a/b?", startDate: "2026-12-07")?.absoluteString,
                       "https://api.tiingo.com/tiingo/equity/intraday/A%2FB%3F/prices?startDate=2026-12-07&resampleFreq=5min")
        XCTAssertEqual(TiingoClient.metadataURL(symbol: "brk-b")?.absoluteString,
                       "https://api.tiingo.com/tiingo/daily/BRK-B")
        let search = try XCTUnwrap(TiingoClient.searchURL(query: "A + B&é"))
        XCTAssertTrue(search.absoluteString.contains("%2B"))
        XCTAssertEqual(URLComponents(url: search, resolvingAgainstBaseURL: false)?.queryItems?.first?.value, "A + B&é")
        XCTAssertEqual(TiingoClient.fxTopURL(pairs: ["GBPUSD", "EURUSD"])?.absoluteString,
                       "https://api.tiingo.com/tiingo/fx/top?tickers=gbpusd,eurusd")
        XCTAssertEqual(TiingoClient.webSocketURL.absoluteString, "wss://api.tiingo.com/equity/intraday")
    }

    func testBatchSnapshotNormalizesUsesCachesAndSkipsBadRows() throws {
        let data = Data("""
        [null, {"ticker":"aapl","tngoLast":110,"last":108,"prevClose":100,"high":112,"low":95},
         {"ticker":"MSFT","tngoLast":null,"last":90,"open":75},
         {"ticker":"TSLA","last":50}, {"ticker":"ZERO","last":0},
         {"ticker":"BOOL","last":true}, {"ticker":"TEXT","last":"5"}, {"last":20}, {"ticker":" ","last":20}]
        """.utf8)
        let quotes = try TiingoClient.parseBatchSnapshot(
            data: data, at: date("2026-12-07T02:15:00-05:00"),
            cachedNames: ["AAPL": "Apple Inc."], cachedSparklines: ["AAPL": [100, 105]]
        )
        XCTAssertEqual(quotes.map(\.symbol), ["AAPL", "MSFT", "TSLA"])
        let apple = try XCTUnwrap(quotes.first)
        XCTAssertEqual(apple.name, "Apple Inc.")
        XCTAssertEqual(apple.currency, "USD")
        XCTAssertEqual(apple.exchangeTimezoneName, "America/New_York")
        XCTAssertEqual(apple.intradayPrices, [100, 105])
        XCTAssertEqual(apple.dayHigh, 112)
        XCTAssertEqual(apple.dayLow, 95)
        XCTAssertEqual(apple.extendedMarketPrice, 110)
        XCTAssertEqual(apple.extendedMarketChange, 10)
        XCTAssertEqual(apple.extendedMarketChangePercent, 10)
        XCTAssertNil(apple.preMarketPrice)
        XCTAssertNil(apple.postMarketPrice)
        XCTAssertEqual(apple.displayQuote(includeExtendedHours: true).session, .overnight)
        XCTAssertEqual(quotes[1].previousClose, 75)
        XCTAssertEqual(quotes[2].previousClose, 50)
        XCTAssertEqual(quotes[2].name, "TSLA")
        XCTAssertThrowsError(try TiingoClient.parseBatchSnapshot(data: Data("{}".utf8))) {
            XCTAssertEqual($0 as? TiingoError, .parseError)
        }
    }

    func testSnapshotPopulatesOnlyTheMatchingSessionFields() throws {
        let data = Data(#"[{"ticker":"AAPL","last":101,"prevClose":0}]"#.utf8)
        let pre = try XCTUnwrap(TiingoClient.parseBatchSnapshot(data: data, at: date("2026-12-07T04:00:00-05:00")).first)
        XCTAssertEqual(pre.preMarketPrice, 101)
        XCTAssertEqual(pre.preMarketChangePercent, 0)
        XCTAssertNil(pre.postMarketPrice)
        let post = try XCTUnwrap(TiingoClient.parseBatchSnapshot(data: data, at: date("2026-12-07T16:00:00-05:00")).first)
        XCTAssertEqual(post.postMarketPrice, 101)
        XCTAssertNil(post.preMarketPrice)
        let regular = try XCTUnwrap(TiingoClient.parseBatchSnapshot(data: data, at: date("2026-12-07T09:30:00-05:00")).first)
        XCTAssertEqual(regular.marketState, "REGULAR")
        XCTAssertNil(regular.extendedMarketPrice)
    }

    func testSupplementalParsers() {
        XCTAssertEqual(TiingoClient.parseIntradayPrices(data: Data(#"[{"close":10},{"close":null},42,{"close":11.5}]"#.utf8)), [10, 11.5])
        XCTAssertEqual(TiingoClient.parseMetadataName(data: Data(#"{"name":" Apple Inc. "}"#.utf8)), "Apple Inc.")
        XCTAssertNil(TiingoClient.parseMetadataName(data: Data(#"{"name":" "}"#.utf8)))
        let results = TiingoClient.parseSearchResults(data: Data("""
        [{"ticker":"inactive","name":"Inactive","isActive":false},{"ticker":"bad"},
         {"ticker":"a","name":"Alpha","assetType":"Stock"},{"ticker":"b","name":"B"},
         {"ticker":"c","name":"C"},{"ticker":"d","name":"D"},{"ticker":"e","name":"E"},
         {"ticker":"f","name":"F"},{"ticker":"g","name":"G"}]
        """.utf8))
        XCTAssertEqual(results.map(\.symbol), ["A", "B", "C", "D", "E", "F"])
        XCTAssertEqual(results.first?.exchange, "Stock")
        XCTAssertEqual(results.last?.exchange, "")
        let rates = TiingoClient.parseFXTop(data: Data("""
        [{"ticker":"gbpusd","midPrice":1.25,"bidPrice":1,"askPrice":2},
         {"ticker":"eurusd","bidPrice":1,"askPrice":1.2},
         {"ticker":"jpyusd","bidPrice":1},{"ticker":"bad","midPrice":2},{"ticker":"cadusd","midPrice":true}]
        """.utf8))
        XCTAssertEqual(rates, ["GBP": 1.25, "EUR": 1.1])
    }

    func testSubscriptionAndTickPayloads() throws {
        let payload = try TiingoClient.subscribePayload(apiKey: " fixture ", symbols: ["AAPL", "MsFt"])
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any])
        let subscription = try XCTUnwrap(object["eventData"] as? [String: Any])
        XCTAssertEqual(object["eventName"] as? String, "subscribe")
        XCTAssertEqual(object["authorization"] as? String, "fixture")
        XCTAssertEqual(subscription["thresholdLevel"] as? Int, 6)
        XCTAssertEqual(subscription["tickers"] as? [String], ["aapl", "msft"])

        let first = TiingoClient.StreamTick(symbol: "AAPL", price: 189.5, timestamp: "2026-12-07T02:00:00Z")
        let second = TiingoClient.StreamTick(symbol: "MSFT", price: 200, timestamp: nil)
        let timestamp = "2026-12-07T02:00:00Z"
        for value in [
            "[\"\(timestamp)\",\"aapl\",189.5]",
            "[\"T\",\"\(timestamp)\",\"aapl\",189.5]",
            "[[\"\(timestamp)\",\"aapl\",189.5],[\"T\",\"\(timestamp)\",\"bad\",0]]"
        ] {
            let message = Data("{\"service\":\"cons\",\"messageType\":\"A\",\"data\":\(value)}".utf8)
            XCTAssertEqual(TiingoClient.parseWebSocketMessage(data: message), .ticks([first]))
        }
        let rows = Data("""
        {"messageType":"A","data":[null,{"ticker":"aapl","tngoLast":189.5,"timestamp":"\(timestamp)"},
         {"ticker":"msft","tngoLast":null,"last":200},{"ticker":"BOOL","last":true},{"ticker":"ZERO","last":0}]}
        """.utf8)
        XCTAssertEqual(TiingoClient.parseWebSocketMessage(data: rows), .ticks([first, second]))
    }

    func testSocketControlAndMalformedMessages() {
        let cases: [(String, TiingoClient.WebSocketEvent?)] = [
            (#"{"messageType":"H"}"#, .heartbeat),
            (#"{"messageType":"I","response":{"message":"Success","code":200}}"#, .info("Success")),
            (#"{"messageType":"I","data":{"subscriptionId":14}}"#, .info(nil)),
            (#"{"messageType":"E","data":"Invalid token"}"#, .error("Invalid token")),
            (#"{"messageType":"E","response":{"code":403}}"#, .error("Unauthorized")),
            (#"{"messageType":"A","data":["T"]}"#, nil),
            (#"{"messageType":"A","data":["date","ticker",1,2,3,4,5,6]}"#, nil),
            (#"{"messageType":"A","data":{"ticker":"aapl","last":10}}"#, nil),
            (#"{"messageType":"U"}"#, nil),
            ("not json", nil)
        ]
        for (message, expected) in cases {
            XCTAssertEqual(TiingoClient.parseWebSocketMessage(data: Data(message.utf8)), expected, message)
        }
    }

    func testRESTAuthenticationAndStatusMapping() async {
        @MainActor final class ResponseState {
            var status = 401
            var calls = 0
        }
        let state = ResponseState()
        let client = TiingoClient(transport: { request in
            state.calls += 1
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Token fixture")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
            let response = self.response(for: request, status: state.status)
            return (Data("[]".utf8), response)
        })
        let cases: [(Int, TiingoError)] = [(401, .unauthorized), (403, .unauthorized), (500, .httpError(500)), (429, .rateLimited)]
        for (code, expected) in cases {
            state.status = code
            do {
                _ = try await client.fetchSnapshots(symbols: ["AAPL"], apiKey: " fixture\n")
                XCTFail("Expected HTTP \(code) to fail")
            } catch {
                XCTAssertEqual(error as? TiingoError, expected)
            }
        }
        XCTAssertNotNil(client.restRetryAt)
        do {
            _ = try await client.fetchSnapshots(symbols: ["AAPL"], apiKey: " ")
            XCTFail("Expected the missing token to fail")
        } catch {
            XCTAssertEqual(error as? TiingoError, .missingAPIKey)
        }
        XCTAssertEqual(state.calls, 4)
    }

    func testMetadataAndSparklineCachesAcrossRefreshes() async throws {
        var now = date("2026-12-07T16:00:00Z")
        var paths: [String] = []
        let client = TiingoClient(transport: { request in
            let path = request.url!.path
            paths.append(path)
            let json: String
            switch path {
            case "/tiingo/equity/intraday": json = #"[{"ticker":"aapl","tngoLast":100}]"#
            case "/tiingo/daily/AAPL": json = #"{"name":"Apple Inc."}"#
            default: json = #"[{"close":99},{"close":100}]"#
            }
            return (Data(json.utf8), self.response(for: request))
        }, now: { now })
        let first = try await client.fetchSnapshots(symbols: ["AAPL"], apiKey: "fixture")
        now.addTimeInterval(1799)
        let cached = try await client.fetchSnapshots(symbols: ["AAPL"], apiKey: "fixture")
        XCTAssertEqual(first, cached)
        XCTAssertEqual(cached.first?.name, "Apple Inc.")
        XCTAssertEqual(cached.first?.intradayPrices, [99, 100])
        XCTAssertEqual(paths.count, 4)
        now.addTimeInterval(1)
        _ = try await client.fetchSnapshots(symbols: ["AAPL"], apiKey: "fixture")
        XCTAssertEqual(paths.filter { $0 == "/tiingo/daily/AAPL" }.count, 1)
        XCTAssertEqual(paths.filter { $0.hasSuffix("/prices") }.count, 2)
    }

    func testSupplementalErrorsKeepSnapshotsAndRateLimitStopsEnrichment() async throws {
        var paths: [String] = []
        let client = TiingoClient(transport: { request in
            let path = request.url!.path
            paths.append(path)
            switch path {
            case "/tiingo/equity/intraday":
                return (Data(#"[{"ticker":"AAPL","tngoLast":100},{"ticker":"MSFT","tngoLast":200}]"#.utf8),
                        self.response(for: request))
            case "/tiingo/daily/AAPL":
                return (Data(), self.response(for: request, status: 500))
            default:
                return (Data(), self.response(for: request, status: 429))
            }
        })
        let stocks = try await client.fetchSnapshots(symbols: ["AAPL", "MSFT"], apiKey: "fixture")
        XCTAssertEqual(stocks.map(\.name), ["AAPL", "MSFT"])
        XCTAssertEqual(paths, ["/tiingo/equity/intraday", "/tiingo/daily/AAPL", "/tiingo/equity/intraday/AAPL/prices"])
        XCTAssertNotNil(client.restRetryAt)
    }

    func testFXRatesCacheUsesFullPairAndSearchUsesTiingo() async throws {
        var queries: [String] = []
        let client = TiingoClient(transport: { request in
            let url = request.url!
            queries.append(url.query ?? "")
            let json: String
            switch url.query {
            case "tickers=usdgbp": json = #"[{"ticker":"usdgbp","midPrice":0.8}]"#
            case "tickers=usdeur": json = #"[{"ticker":"usdeur","midPrice":0.9}]"#
            default: json = #"[{"ticker":"AAPL","name":"Apple"}]"#
            }
            return (Data(json.utf8), self.response(for: request))
        })
        let gbp = try await client.fetchFXRates(pairs: ["USDGBP"], apiKey: "fixture")
        let eur = try await client.fetchFXRates(pairs: ["USDEUR"], apiKey: "fixture")
        let gbpAgain = try await client.fetchFXRates(pairs: ["USDGBP"], apiKey: "fixture")
        let search = try await client.search("apple", apiKey: "fixture")
        XCTAssertEqual(gbp, ["USD": 0.8])
        XCTAssertEqual(eur, ["USD": 0.9])
        XCTAssertEqual(gbpAgain, gbp)
        XCTAssertEqual(search.map(\.symbol), ["AAPL"])
        XCTAssertEqual(queries, ["tickers=usdgbp", "tickers=usdeur", "query=apple"])
    }

    func testRESTHourlyBudgetRecoversAfterOneHour() async throws {
        var now = date("2026-12-07T16:00:00Z")
        var requests = 0
        let client = TiingoClient(transport: { request in
            requests += 1
            return (Data("[]".utf8), self.response(for: request))
        }, now: { now })
        for _ in 0..<50 {
            _ = try await client.search("apple", apiKey: "fixture")
        }
        do {
            _ = try await client.search("apple", apiKey: "fixture")
            XCTFail("The next request should exceed the hourly budget")
        } catch {
            XCTAssertEqual(error as? TiingoError, .rateLimited)
        }
        XCTAssertEqual(requests, 50)
        now.addTimeInterval(3600)
        _ = try await client.search("apple", apiKey: "fixture")
        XCTAssertEqual(requests, 51)
    }

    func testWebSocketDeliversTicksAndStopsAfterBoundedReconnects() async {
        let fixture = SocketFixture()
        let client = TiingoClient(openSocket: { url in
            XCTAssertEqual(url, TiingoClient.webSocketURL)
            fixture.opens += 1
            return SocketStub(messages: fixture.opens == 1 ? [
                .data(Data(#"{"messageType":"I","data":{"subscriptionId":14}}"#.utf8)),
                .string(#"{"messageType":"A","data":["time","aapl",123]}"#)
            ] : [])
        }, sleepBeforeReconnect: { seconds in
            await MainActor.run { fixture.delays.append(seconds) }
        })
        client.connectStream(apiKey: "fixture", symbols: ["AAPL"], onStateChange: { fixture.states.append($0) },
                             onTicks: { fixture.ticks += $0 }, onError: { fixture.error = $0 })
        await waitUntil { fixture.error != nil }
        XCTAssertEqual(fixture.opens, 5)
        XCTAssertEqual(fixture.delays, [5, 15, 30, 60])
        XCTAssertEqual(Array(fixture.states.prefix(3)), [.connecting, .connected, .disconnected])
        XCTAssertEqual(fixture.states.last, .disconnected)
        XCTAssertEqual(fixture.ticks, [.init(symbol: "AAPL", price: 123, timestamp: "time")])
        XCTAssertEqual(fixture.error, "Tiingo live stream disconnected. REST polling continues.")
    }

    func testWebSocketAuthenticationFailureNeverRetriesOrExposesServerMessage() async {
        let fixture = SocketFixture()
        let client = TiingoClient(openSocket: { _ in
            fixture.opens += 1
            return SocketStub(messages: [.string(#"{"messageType":"E","response":{"message":"Invalid token fixture"}}"#)])
        }, sleepBeforeReconnect: { seconds in
            await MainActor.run { fixture.delays.append(seconds) }
        })
        client.connectStream(apiKey: "fixture", symbols: ["AAPL"], onStateChange: { fixture.states.append($0) },
                             onTicks: { fixture.ticks += $0 }, onError: { fixture.error = $0 })
        await waitUntil { fixture.error != nil }
        XCTAssertEqual(fixture.opens, 1)
        XCTAssertTrue(fixture.delays.isEmpty)
        XCTAssertEqual(fixture.states, [.connecting, .disconnected])
        XCTAssertEqual(fixture.error, TiingoError.unauthorized.userMessage)
    }

    func testDisconnectCancelsPendingReconnect() async {
        let fixture = SocketFixture()
        let client = TiingoClient(openSocket: { _ in
            fixture.opens += 1
            return SocketStub(messages: [])
        }, sleepBeforeReconnect: { seconds in
            await MainActor.run { fixture.delays.append(seconds) }
            do {
                try await Task.sleep(for: .seconds(60))
            } catch {
                await MainActor.run { fixture.cancelled = true }
                throw error
            }
        })
        client.connectStream(apiKey: "fixture", symbols: ["AAPL"], onStateChange: { fixture.states.append($0) },
                             onTicks: { fixture.ticks += $0 }, onError: { fixture.error = $0 })
        await waitUntil { !fixture.delays.isEmpty }
        client.disconnectStream()
        await waitUntil { fixture.cancelled }
        XCTAssertTrue(fixture.cancelled)
        XCTAssertEqual(fixture.opens, 1)
        XCTAssertEqual(fixture.delays, [5])
        XCTAssertEqual(fixture.states.last, .disconnected)
        XCTAssertNil(fixture.error)
    }

    private func response(for request: URLRequest, status: Int = 200) -> HTTPURLResponse {
        HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
    }

    private func waitUntil(_ ready: () -> Bool) async {
        for _ in 0..<200 {
            if ready() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    @MainActor
    private final class SocketFixture {
        var opens = 0
        var delays: [Int] = []
        var states: [StockService.StreamConnectionState] = []
        var ticks: [TiingoClient.StreamTick] = []
        var error: String?
        var cancelled = false
    }

    private final class SocketStub: TiingoClient.StreamSocket, @unchecked Sendable {
        private let lock = NSLock()
        private var messages: [URLSessionWebSocketTask.Message]

        init(messages: [URLSessionWebSocketTask.Message]) { self.messages = messages }

        var rejectedAuthentication: Bool { false }
        func resume() {}
        func closeTiingoStream() {}
        func send(_ message: URLSessionWebSocketTask.Message) async throws {}

        func receive() async throws -> URLSessionWebSocketTask.Message {
            try lock.withLock {
                guard !messages.isEmpty else { throw URLError(.networkConnectionLost) }
                return messages.removeFirst()
            }
        }
    }
}
