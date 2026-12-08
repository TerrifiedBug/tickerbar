import CoreFoundation
import Foundation

enum MarketDataSource: String, Codable, CaseIterable, Sendable {
    case yahoo
    case tiingo

    var displayName: String {
        switch self {
        case .yahoo: "Yahoo Finance"
        case .tiingo: "Tiingo"
        }
    }
}

enum TiingoError: Error, Equatable {
    case missingAPIKey, unauthorized, rateLimited, httpError(Int), parseError, networkError

    var userMessage: String {
        switch self {
        case .missingAPIKey: "Add your free Tiingo API token in Settings"
        case .unauthorized: "Tiingo rejected the API token. Check it in Settings."
        case .rateLimited: "Tiingo REST limit reached. Quotes will retry automatically."
        case .httpError(let status): "Tiingo could not refresh quotes (HTTP \(status))."
        case .parseError: "Tiingo returned an unreadable quote response."
        case .networkError: "Couldn't connect to Tiingo."
        }
    }
}

@MainActor
final class TiingoClient {
    struct StreamTick: Equatable, Sendable {
        let symbol: String
        let price: Double
        let timestamp: String?
    }

    enum WebSocketEvent: Equatable, Sendable {
        case ticks([StreamTick]), heartbeat, info(String?), error(String)
    }

    typealias RESTTransport = @MainActor (URLRequest) async throws -> (Data, URLResponse)

    private let transport: RESTTransport
    protocol StreamSocket: Sendable {
        func resume()
        func send(_ message: URLSessionWebSocketTask.Message) async throws
        func receive() async throws -> URLSessionWebSocketTask.Message
        func closeTiingoStream()
        var rejectedAuthentication: Bool { get }
    }

    private let openSocket: @MainActor (URL) -> any StreamSocket
    private let sleepBeforeReconnect: @Sendable (Int) async throws -> Void
    private let now: @MainActor () -> Date
    private var names: [String: String] = [:]
    private var metadataAttempts: [String: Date] = [:]
    private var sparklines: [String: (prices: [Double], fetchedAt: Date)] = [:]
    private var fxRates: [String: (rate: Double, fetchedAt: Date)] = [:]
    private var recentRequests: [(date: Date, supplemental: Bool)] = []
    private var serverRetryAt: Date?
    private var streamTask: Task<Void, Never>?
    private var streamStateChanged: (@MainActor (StockService.StreamConnectionState) -> Void)?

    private static let cacheTTL: TimeInterval = 30 * 60
    nonisolated static let reconnectBackoff = [5, 15, 30, 60]
    nonisolated static let webSocketURL = URL(string: "wss://api.tiingo.com/equity/intraday")!

    init(
        session: URLSession = .shared,
        transport: RESTTransport? = nil,
        now: @escaping @MainActor () -> Date = { Date() },
        openSocket: (@MainActor (URL) -> any StreamSocket)? = nil,
        sleepBeforeReconnect: @escaping @Sendable (Int) async throws -> Void = {
            try await Task.sleep(for: .seconds($0))
        }
    ) {
        self.transport = transport ?? { try await session.data(for: $0) }
        self.now = now
        self.openSocket = openSocket ?? { url in
            let socket = session.webSocketTask(with: url)
            socket.maximumMessageSize = 256 * 1024
            return socket
        }
        self.sleepBeforeReconnect = sleepBeforeReconnect
    }

    deinit {
        streamTask?.cancel()
    }

    nonisolated private static var marketCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/New_York")!
        return calendar
    }

    nonisolated static func usMarketState(at date: Date = Date()) -> String {
        let local = marketCalendar.dateComponents([.weekday, .hour, .minute], from: date)
        let minute = local.hour! * 60 + local.minute!
        switch local.weekday! {
        case 7: return "CLOSED"
        case 1: return minute >= 20 * 60 ? "POSTPOST" : "CLOSED"
        default:
            switch minute {
            case ..<(4 * 60): return "POSTPOST"
            case ..<(9 * 60 + 30): return "PRE"
            case ..<(16 * 60): return "REGULAR"
            case ..<(20 * 60): return "POST"
            default: return local.weekday == 6 ? "CLOSED" : "POSTPOST"
            }
        }
    }

    nonisolated static func sparklineStartDate(at date: Date) -> String {
        let calendar = marketCalendar
        let local = calendar.dateComponents([.weekday, .hour], from: date)
        let daysBack: Int
        switch local.weekday {
        case 7: daysBack = 1
        case 1: daysBack = 2
        case 2 where local.hour! < 9: daysBack = 3
        default: daysBack = local.hour! < 4 ? 1 : 0
        }
        let start = calendar.date(byAdding: .day, value: -daysBack, to: date) ?? date
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: start)
    }

    nonisolated static func batchSnapshotURL(symbols: [String]) -> URL? {
        guard !symbols.isEmpty else { return nil }
        return restURL(path: "/tiingo/equity/intraday/", query: [
            URLQueryItem(name: "tickers", value: symbols.map { $0.uppercased() }.joined(separator: ","))
        ])
    }

    nonisolated static func intradayPricesURL(
        symbol: String, startDate: String, resampleFreq: String = "5min"
    ) -> URL? {
        guard let ticker = pathSymbol(symbol) else { return nil }
        return restURL(path: "/tiingo/equity/intraday/\(ticker)/prices", query: [
            URLQueryItem(name: "startDate", value: startDate),
            URLQueryItem(name: "resampleFreq", value: resampleFreq)
        ])
    }

    nonisolated static func metadataURL(symbol: String) -> URL? {
        guard let ticker = pathSymbol(symbol) else { return nil }
        return restURL(path: "/tiingo/daily/\(ticker)")
    }

    nonisolated static func searchURL(query: String) -> URL? {
        restURL(path: "/tiingo/utilities/search", query: [URLQueryItem(name: "query", value: query)])
    }

    nonisolated static func fxTopURL(pairs: [String]) -> URL? {
        guard !pairs.isEmpty else { return nil }
        return restURL(path: "/tiingo/fx/top", query: [
            URLQueryItem(name: "tickers", value: pairs.map { $0.lowercased() }.joined(separator: ","))
        ])
    }

    nonisolated private static func pathSymbol(_ symbol: String) -> String? {
        guard !symbol.isEmpty, symbol != ".", symbol != ".." else { return nil }
        return symbol.uppercased().addingPercentEncoding(
            withAllowedCharacters: CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        )
    }

    nonisolated private static func restURL(path: String, query: [URLQueryItem] = []) -> URL? {
        var url = URLComponents()
        url.scheme = "https"
        url.host = "api.tiingo.com"
        url.percentEncodedPath = path
        if !query.isEmpty {
            url.queryItems = query
            url.percentEncodedQuery = url.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        }
        return url.url
    }

    nonisolated static func parseBatchSnapshot(
        data: Data, at date: Date = Date(), cachedNames: [String: String] = [:],
        cachedSparklines: [String: [Double]] = [:]
    ) throws -> [StockItem] {
        guard let rows = try? JSONSerialization.jsonObject(with: data) as? [Any] else {
            throw TiingoError.parseError
        }
        let state = usMarketState(at: date)
        return rows.compactMap { row in
            guard let fields = row as? [String: Any],
                  let ticker = cleanString(fields["ticker"])?.uppercased(),
                  let last = number(fields["tngoLast"]) ?? number(fields["last"]), last > 0 else { return nil }
            var item = StockItem(
                symbol: ticker, name: cachedNames[ticker] ?? ticker, price: last,
                previousClose: number(fields["prevClose"]) ?? number(fields["open"]) ?? last,
                exchangeTimezoneName: "America/New_York", currency: "USD",
                intradayPrices: cachedSparklines[ticker] ?? [],
                dayHigh: number(fields["high"]), dayLow: number(fields["low"])
            )
            applySession(state, to: &item)
            return item
        }
    }

    nonisolated static func applySession(_ state: String, to item: inout StockItem) {
        item.marketState = state
        let extendedPrice = item.hasExtendedTradingSession ? item.price : nil
        let change = extendedPrice.map { $0 - item.previousClose }
        let percent = change.map { item.previousClose != 0 ? $0 / item.previousClose * 100 : 0 }
        item.extendedMarketPrice = extendedPrice
        item.extendedMarketChange = change
        item.extendedMarketChangePercent = percent
        item.preMarketPrice = state == "PRE" ? extendedPrice : nil
        item.preMarketChange = state == "PRE" ? change : nil
        item.preMarketChangePercent = state == "PRE" ? percent : nil
        item.postMarketPrice = state == "POST" ? extendedPrice : nil
        item.postMarketChange = state == "POST" ? change : nil
        item.postMarketChangePercent = state == "POST" ? percent : nil
    }

    nonisolated static func parseIntradayPrices(data: Data) -> [Double] {
        dictionaries(in: data).compactMap {
            guard let close = number($0["close"]), close > 0 else { return nil }
            return close
        }
    }

    nonisolated static func parseMetadataName(data: Data) -> String? {
        guard let fields = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return cleanString(fields["name"])
    }

    nonisolated static func parseSearchResults(data: Data) -> [(symbol: String, name: String, exchange: String)] {
        let results = dictionaries(in: data).lazy.compactMap { row -> (String, String, String)? in
            guard (row["isActive"] as? Bool) != false,
                  let ticker = cleanString(row["ticker"]), let name = cleanString(row["name"]) else { return nil }
            return (ticker.uppercased(), name, cleanString(row["assetType"]) ?? "")
        }
        return Array(results.prefix(6))
    }

    nonisolated static func parseFXTop(data: Data) -> [String: Double] {
        var rates: [String: Double] = [:]
        for row in dictionaries(in: data) {
            guard let pair = cleanString(row["ticker"]), pair.count == 6 else { continue }
            let midpoint = number(row["midPrice"])
            if let midpoint, midpoint > 0 {
                rates[String(pair.prefix(3)).uppercased()] = midpoint
            } else if let bid = number(row["bidPrice"]), let ask = number(row["askPrice"]),
                      bid > 0, ask >= bid {
                rates[String(pair.prefix(3)).uppercased()] = bid + (ask - bid) / 2
            }
        }
        return rates
    }

    nonisolated private static func dictionaries(in data: Data) -> [[String: Any]] {
        let rows = (try? JSONSerialization.jsonObject(with: data)) as? [Any] ?? []
        return rows.compactMap { $0 as? [String: Any] }
    }

    nonisolated private static func cleanString(_ value: Any?) -> String? {
        guard let trimmed = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else { return nil }
        return trimmed
    }

    nonisolated private static func number(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite else { return nil }
        return number.doubleValue
    }

    // Reserve most of the hourly allowance for price snapshots.
    var restRetryAt: Date? {
        let date = now()
        let hour = recentRequests.filter { date.timeIntervalSince($0.date) < 3600 }
        let hourlyLimit = hour.count >= 50 ? hour.first?.date.addingTimeInterval(3600) : nil
        let dailyLimit = recentRequests.count >= 1000
            ? recentRequests.first?.date.addingTimeInterval(86400) : nil
        return [hourlyLimit, dailyLimit, serverRetryAt].compactMap { $0 }.filter { $0 > date }.max()
    }

    private func request(_ url: URL?, apiKey: String, supplemental: Bool = false) async throws -> Data {
        try Task.checkCancellation()
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw TiingoError.missingAPIKey }
        guard let url else { throw TiingoError.parseError }
        let date = now()
        recentRequests.removeAll { date.timeIntervalSince($0.date) >= 86400 }
        guard restRetryAt == nil else { throw TiingoError.rateLimited }
        if supplemental {
            let supplementalCount = recentRequests.count { $0.supplemental && date.timeIntervalSince($0.date) < 3600 }
            guard supplementalCount < 20 else { throw TiingoError.rateLimited }
        }

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue("Token \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        recentRequests.append((date, supplemental))
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await transport(request)
            try Task.checkCancellation()
        } catch {
            if Task.isCancelled || error is CancellationError { throw CancellationError() }
            throw TiingoError.networkError
        }
        guard let http = response as? HTTPURLResponse else { throw TiingoError.networkError }
        switch http.statusCode {
        case 200..<300: return data
        case 401, 403: throw TiingoError.unauthorized
        case 429:
            let retry = http.value(forHTTPHeaderField: "Retry-After")
            let seconds = retry.flatMap(Double.init).flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
            serverRetryAt = now().addingTimeInterval(seconds ?? 120)
            throw TiingoError.rateLimited
        default: throw TiingoError.httpError(http.statusCode)
        }
    }

    func fetchSnapshots(symbols: [String], apiKey: String, enrich: Bool = true) async throws -> [StockItem] {
        guard !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw TiingoError.missingAPIKey
        }
        guard !symbols.isEmpty else { return [] }
        let data = try await request(Self.batchSnapshotURL(symbols: symbols), apiKey: apiKey)
        let requested = Set(symbols.map { $0.uppercased() })
        let snapshots = try Self.parseBatchSnapshot(data: data, at: now())
            .filter { requested.contains($0.symbol) }
        guard enrich, !snapshots.isEmpty else { return snapshots }

        await enrichSnapshots(symbols: snapshots.map(\.symbol), apiKey: apiKey)
        try Task.checkCancellation()
        return try Self.parseBatchSnapshot(
            data: data, at: now(), cachedNames: names, cachedSparklines: sparklines.mapValues(\.prices)
        ).filter { requested.contains($0.symbol) }
    }

    private func enrichSnapshots(symbols: [String], apiKey: String) async {
        let date = now()
        let start = Self.sparklineStartDate(at: date)
        for symbol in symbols {
            if names[symbol] == nil, date.timeIntervalSince(metadataAttempts[symbol] ?? .distantPast) >= Self.cacheTTL {
                do {
                    let data = try await request(Self.metadataURL(symbol: symbol), apiKey: apiKey, supplemental: true)
                    names[symbol] = Self.parseMetadataName(data: data)
                    metadataAttempts[symbol] = now()
                } catch TiingoError.rateLimited {
                    return
                } catch {
                    if Task.isCancelled { return }
                    metadataAttempts[symbol] = now()
                }
            }

            let previous = sparklines[symbol]
            if date.timeIntervalSince(previous?.fetchedAt ?? .distantPast) >= Self.cacheTTL {
                do {
                    let url = Self.intradayPricesURL(symbol: symbol, startDate: start)
                    let data = try await request(url, apiKey: apiKey, supplemental: true)
                    let prices = Self.parseIntradayPrices(data: data)
                    sparklines[symbol] = (prices.isEmpty ? previous?.prices ?? [] : Array(prices.suffix(120)), now())
                } catch TiingoError.rateLimited {
                    // If the server refused this request, give this symbol the same TTL as a failed bar fetch.
                    if let serverRetryAt, serverRetryAt > now() {
                        sparklines[symbol] = (previous?.prices ?? [], now())
                    }
                    return
                } catch {
                    if Task.isCancelled { return }
                    sparklines[symbol] = (previous?.prices ?? [], now())
                }
            }
        }
    }

    func search(_ query: String, apiKey: String) async throws -> [(symbol: String, name: String, exchange: String)] {
        let data = try await request(Self.searchURL(query: query), apiKey: apiKey)
        return Self.parseSearchResults(data: data)
    }

    func fetchFXRates(pairs: [String], apiKey: String) async throws -> [String: Double] {
        guard !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw TiingoError.missingAPIKey
        }
        let normalized = pairs.map { $0.uppercased() }.filter { $0.count == 6 }
        let date = now()
        let stale = normalized.filter {
            date.timeIntervalSince(fxRates[$0]?.fetchedAt ?? .distantPast) >= Self.cacheTTL
        }
        if !stale.isEmpty {
            let data = try await request(Self.fxTopURL(pairs: stale), apiKey: apiKey, supplemental: true)
            let rates = Self.parseFXTop(data: data)
            for pair in stale {
                if let rate = rates[String(pair.prefix(3))] {
                    fxRates[pair] = (rate, now())
                }
            }
        }
        var result: [String: Double] = [:]
        for pair in normalized {
            result[String(pair.prefix(3))] = fxRates[pair]?.rate
        }
        return result
    }

    nonisolated static func subscribePayload(apiKey: String, symbols: [String], thresholdLevel: Int = 6) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: [
            "eventName": "subscribe",
            "authorization": apiKey.trimmingCharacters(in: .whitespacesAndNewlines),
            "eventData": ["thresholdLevel": thresholdLevel, "tickers": symbols.map { $0.lowercased() }]
        ])
        return String(decoding: data, as: UTF8.self)
    }

    nonisolated static func parseWebSocketMessage(data: Data) -> WebSocketEvent? {
        guard let envelope = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = envelope["messageType"] as? String else { return nil }
        let response = envelope["response"] as? [String: Any]
        let payload = envelope["data"] as? [String: Any]
        let message = cleanString(response?["message"]) ?? cleanString(envelope["message"])
            ?? cleanString(payload?["message"]) ?? cleanString(envelope["data"]) ?? cleanString(envelope["response"])
        if number(response?["code"] ?? envelope["code"] ?? payload?["code"]).map({ [401, 403].contains($0) }) == true {
            return .error("Unauthorized")
        }
        switch type {
        case "H": return .heartbeat
        case "I": return .info(message)
        case "E": return .error(message ?? "Tiingo streaming error")
        case "A":
            guard let values = envelope["data"] as? [Any] else { return nil }
            let ticks: [StreamTick]
            if let flat = parseTick(values) {
                ticks = [flat]
            } else {
                ticks = values.compactMap { value in
                    if let row = value as? [Any] { return parseTick(row) }
                    guard let row = value as? [String: Any] else { return nil }
                    return makeTick(symbol: row["ticker"], price: row["tngoLast"] ?? row["last"],
                                    timestamp: cleanString(row["timestamp"]),
                                    fallbackPrice: row["last"])
                }
            }
            return ticks.isEmpty ? nil : .ticks(ticks)
        default: return nil
        }
    }

    nonisolated private static func parseTick(_ row: [Any]) -> StreamTick? {
        let offset = row.first as? String == "T" ? 1 : 0
        guard row.count == offset + 3, let timestamp = cleanString(row[offset]) else { return nil }
        return makeTick(symbol: row[offset + 1], price: row[offset + 2], timestamp: timestamp)
    }

    nonisolated private static func makeTick(
        symbol: Any?, price: Any?, timestamp: String?, fallbackPrice: Any? = nil
    ) -> StreamTick? {
        guard let ticker = cleanString(symbol)?.uppercased(),
              let price = number(price) ?? number(fallbackPrice), price > 0 else { return nil }
        return StreamTick(symbol: ticker, price: price, timestamp: timestamp)
    }

    func connectStream(
        apiKey: String, symbols: [String],
        onStateChange: @escaping @MainActor (StockService.StreamConnectionState) -> Void,
        onTicks: @escaping @MainActor ([StreamTick]) -> Void,
        onError: @escaping @MainActor (String) -> Void
    ) {
        disconnectStream()
        guard !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !symbols.isEmpty else {
            onStateChange(.disconnected)
            return
        }
        guard let payload = try? Self.subscribePayload(apiKey: apiKey, symbols: symbols) else {
            onError("Couldn't prepare the Tiingo WebSocket subscription.")
            return
        }
        let openSocket = openSocket
        let sleepBeforeReconnect = sleepBeforeReconnect
        streamStateChanged = onStateChange
        streamTask = Task { @MainActor in
            await Self.runStream(openSocket: openSocket, sleepBeforeReconnect: sleepBeforeReconnect,
                                 payload: payload, onStateChange: onStateChange, onTicks: onTicks, onError: onError)
        }
    }

    func disconnectStream() {
        streamTask?.cancel()
        streamTask = nil
        let notify = streamStateChanged
        streamStateChanged = nil
        notify?(.disconnected)
    }

    private static func runStream(
        openSocket: @MainActor (URL) -> any StreamSocket,
        sleepBeforeReconnect: @Sendable (Int) async throws -> Void, payload: String,
        onStateChange: @MainActor (StockService.StreamConnectionState) -> Void,
        onTicks: @MainActor ([StreamTick]) -> Void, onError: @MainActor (String) -> Void
    ) async {
        var retry = 0
        while !Task.isCancelled {
            onStateChange(.connecting)
            guard !Task.isCancelled else { return }
            let socket = openSocket(webSocketURL)
            let result = await withTaskCancellationHandler {
                await receiveStream(socket, payload: payload, onStateChange: onStateChange, onTicks: onTicks)
            } onCancel: {
                socket.closeTiingoStream()
            }
            guard !Task.isCancelled else { return }
            onStateChange(.disconnected)
            if result.unauthorized {
                onError(TiingoError.unauthorized.userMessage)
                return
            }
            if result.wasStable { retry = 0 }
            guard retry < reconnectBackoff.count else {
                onError("Tiingo live stream disconnected. REST polling continues.")
                return
            }
            let delay = reconnectBackoff[retry]
            retry += 1
            do {
                try await sleepBeforeReconnect(delay)
            } catch {
                return
            }
        }
    }

    private static func receiveStream(
        _ socket: any StreamSocket, payload: String,
        onStateChange: @MainActor (StockService.StreamConnectionState) -> Void,
        onTicks: @MainActor ([StreamTick]) -> Void
    ) async -> (unauthorized: Bool, wasStable: Bool) {
        defer { socket.closeTiingoStream() }
        var connectedAt: ContinuousClock.Instant?
        do {
            try Task.checkCancellation()
            socket.resume()
            try await socket.send(.string(payload))
            while !Task.isCancelled {
                let message = try await socket.receive()
                try Task.checkCancellation()
                let data: Data
                switch message {
                case .data(let binary): data = binary
                case .string(let text): data = Data(text.utf8)
                @unknown default: continue
                }
                let event = parseWebSocketMessage(data: data)
                switch event {
                case .info, .ticks:
                    if connectedAt == nil {
                        connectedAt = .now
                        onStateChange(.connected)
                    }
                    if case .ticks(let ticks) = event, !Task.isCancelled {
                        onTicks(ticks)
                    }
                case .error(let reason):
                    return (isAuthenticationError(reason), false)
                default:
                    continue
                }
            }
        } catch {
            let denied = socket.rejectedAuthentication || (error as? URLError)?.code == .userAuthenticationRequired
            return (denied, connectedAt.map { $0.duration(to: .now) >= .seconds(60) } ?? false)
        }
        return (false, false)
    }

    nonisolated static func isAuthenticationError(_ message: String) -> Bool {
        let message = message.lowercased()
        return ["auth", "api key", "api token", "invalid token", "forbidden", "permission", "credential"].contains {
            message.contains($0)
        }
    }
}

extension URLSessionWebSocketTask: TiingoClient.StreamSocket {
    func closeTiingoStream() {
        cancel(with: .goingAway, reason: nil)
    }

    var rejectedAuthentication: Bool {
        let status = (response as? HTTPURLResponse)?.statusCode
        let reason = closeReason.map { String(decoding: $0, as: UTF8.self) } ?? ""
        return status == 401 || status == 403 || closeCode == .policyViolation
            || TiingoClient.isAuthenticationError(reason)
    }
}
