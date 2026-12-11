import BigInt
import Foundation

/// Cosmos Hub transaction history provider backed by standard Cosmos SDK LCD
/// `/cosmos/tx/v1beta1/txs` queries (`transfer.recipient` + `message.sender`)
/// and `/cosmos/tx/v1beta1/txs/{hash}` lookups. Mirrors Android `CosmosHistoryProvider`.
struct CosmosRestHistoryProvider: IHistoryProvider, Sendable {
    private static let orderByDesc = "ORDER_BY_DESC"

    private let baseURLs: [URL]
    private let requestTimeout: TimeInterval
    private let clientId: String?
    private let transport: any IHttpTransport

    init(
        baseURLs: [URL],
        requestTimeout: TimeInterval,
        clientId: String?,
        transport: any IHttpTransport = URLSessionTransport()
    ) {
        self.baseURLs = baseURLs
        self.requestTimeout = requestTimeout
        self.clientId = clientId
        self.transport = transport
    }

    func fetchActions(
        address: String,
        limit: Int = 50,
        nextPageToken: String? = nil,
        transactionID: TransactionID? = nil
    ) async throws -> MidgardActionPage {
        guard Self.isValidQueryAddress(address), (1 ... 50).contains(limit), !baseURLs.isEmpty else {
            throw MidgardProviderError.invalidResponse
        }
        if let transactionID {
            return try await fetchByHash(transactionID: transactionID)
        }

        guard let cursor = Self.parseCursor(nextPageToken) else {
            return MidgardActionPage(actions: [], nextPageToken: nil, rawCount: 0)
        }

        let recvResult: DirectionPage
        if cursor.recvPage > 0 {
            recvResult = try await fetchDirection(
                query: "transfer.recipient='\(address)'",
                limit: limit,
                page: cursor.recvPage
            )
        } else {
            recvResult = .exhausted
        }

        let sentResult: DirectionPage
        if cursor.sentPage > 0 {
            sentResult = try await fetchDirection(
                query: "message.sender='\(address)'",
                limit: limit,
                page: cursor.sentPage
            )
        } else {
            sentResult = .exhausted
        }

        // Deduplicate by uppercase txhash (e.g. self-transfers match both queries).
        var seen = Set<String>()
        var deduped = [ParsedCosmosAction]()
        for item in recvResult.items where seen.insert(item.hash).inserted {
            deduped.append(item)
        }
        for item in sentResult.items where seen.insert(item.hash).inserted {
            deduped.append(item)
        }

        // Sort newest-first: timestamp desc, height desc, hash asc.
        let sorted = deduped.sorted { lhs, rhs in
            if lhs.timestampNanos != rhs.timestampNanos {
                return lhs.timestampNanos > rhs.timestampNanos
            }
            if lhs.height != rhs.height {
                return lhs.height > rhs.height
            }
            return lhs.hash < rhs.hash
        }

        let nextToken = Self.encodeCursor(recvPage: recvResult.nextPage, sentPage: sentResult.nextPage)
        let rawCount = recvResult.rawCount + sentResult.rawCount

        // Each stream is ordered newest-first; a stream that still has more pages has
        // covered down to its oldest raw tx timestamp, while an exhausted stream covers
        // all history (0). The combined watermark bound is the max of both streams.
        let recvCovered = recvResult.nextPage == 0 ? 0 : (recvResult.oldestTimestampNanos ?? 0)
        let sentCovered = sentResult.nextPage == 0 ? 0 : (sentResult.oldestTimestampNanos ?? 0)
        let coveredThrough = max(recvCovered, sentCovered)

        return MidgardActionPage(
            actions: sorted.map(\.action),
            nextPageToken: nextToken,
            rawCount: rawCount,
            coveredThroughNanoseconds: coveredThrough
        )
    }

    private func fetchByHash(transactionID: TransactionID) async throws -> MidgardActionPage {
        var lastFailure: MidgardProviderError = .unavailable
        for baseURL in baseURLs {
            do {
                let request = RequestBuilder(
                    baseURL: baseURL,
                    requestTimeout: requestTimeout,
                    clientId: clientId
                ).request(path: ["cosmos", "tx", "v1beta1", "txs", transactionID.hash])
                let (data, response) = try await perform(request)
                switch response.statusCode {
                case 200:
                    guard Self.isJSON(response.value(forHTTPHeaderField: "Content-Type")) else {
                        throw MidgardProviderError.invalidResponse
                    }
                    let envelope: CosmosTxByHashEnvelope
                    do {
                        envelope = try JSONDecoder().decode(CosmosTxByHashEnvelope.self, from: data)
                    } catch {
                        throw MidgardProviderError.invalidResponse
                    }
                    guard let txResponse = envelope.txResponse else {
                        throw MidgardProviderError.invalidResponse
                    }
                    let parsed = try Self.fromCosmosTxResponse(txResponse, fallbackTx: envelope.tx)
                    return MidgardActionPage(
                        actions: parsed.map { [$0.action] } ?? [],
                        nextPageToken: nil
                    )
                case 404:
                    return MidgardActionPage(actions: [], nextPageToken: nil)
                case 429, 500 ... 599:
                    throw MidgardProviderError.unavailable
                case 400 ..< 500:
                    throw MidgardProviderError.clientStatus(response.statusCode)
                default:
                    throw MidgardProviderError.invalidResponse
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch let failure as MidgardProviderError {
                if case .clientStatus = failure { throw failure }
                lastFailure = failure
            } catch {
                lastFailure = .unavailable
            }
        }
        throw lastFailure
    }

    private func fetchDirection(query: String, limit: Int, page: Int) async throws -> DirectionPage {
        var lastFailure: MidgardProviderError = .unavailable
        for baseURL in baseURLs {
            do {
                let request = RequestBuilder(
                    baseURL: baseURL,
                    requestTimeout: requestTimeout,
                    clientId: clientId
                ).request(
                    path: ["cosmos", "tx", "v1beta1", "txs"],
                    queryItems: [
                        URLQueryItem(name: "query", value: query),
                        URLQueryItem(name: "limit", value: String(limit)),
                        URLQueryItem(name: "page", value: String(page)),
                        URLQueryItem(name: "order_by", value: Self.orderByDesc),
                    ]
                )
                let (data, response) = try await perform(request)
                switch response.statusCode {
                case 200:
                    guard Self.isJSON(response.value(forHTTPHeaderField: "Content-Type")) else {
                        throw MidgardProviderError.invalidResponse
                    }
                    let envelope: CosmosTxSearchEnvelope
                    do {
                        envelope = try JSONDecoder().decode(CosmosTxSearchEnvelope.self, from: data)
                    } catch {
                        throw MidgardProviderError.invalidResponse
                    }
                    guard let txResponses = envelope.txResponses else {
                        throw MidgardProviderError.invalidResponse
                    }
                    let parallelTxs = envelope.txs
                    var parsed = [ParsedCosmosAction]()
                    var oldestTimestampNanos: Int64?

                    for (index, txResponse) in txResponses.enumerated() {
                        let rawTs = try Self.parseTimestampNanoseconds(txResponse.timestamp)
                        if let existing = oldestTimestampNanos {
                            if rawTs < existing { oldestTimestampNanos = rawTs }
                        } else {
                            oldestTimestampNanos = rawTs
                        }
                        let fallbackTx = parallelTxs.flatMap { index < $0.count ? $0[index] : nil }
                        if let item = try Self.fromCosmosTxResponse(txResponse, fallbackTx: fallbackTx) {
                            parsed.append(item)
                        }
                    }

                    let count = txResponses.count
                    let total = [envelope.total, envelope.pagination?.total]
                        .compactMap { $0.flatMap(Int64.init) }
                        .first { $0 > 0 }
                    let hasMore: Bool
                    if count == 0 {
                        hasMore = false
                    } else if let total {
                        hasMore = Int64(page) * Int64(limit) < total
                    } else {
                        hasMore = count >= limit
                    }

                    return DirectionPage(
                        items: parsed,
                        rawCount: count,
                        nextPage: hasMore ? page + 1 : 0,
                        oldestTimestampNanos: oldestTimestampNanos
                    )
                case 400 where page > 1 && Self.isPageOutOfRangeErrorBody(data):
                    // CometBFT/Cosmos LCD rejects out-of-range pages (page > maxPage) with 400.
                    // Only treat this stream as exhausted when the body explicitly reports an
                    // out-of-range page; unrelated 400 errors must fail so the backfill cursor
                    // is preserved instead of silently truncating history.
                    return .exhausted
                case 429, 500 ... 599:
                    throw MidgardProviderError.unavailable
                case 400 ..< 500:
                    throw MidgardProviderError.clientStatus(response.statusCode)
                default:
                    throw MidgardProviderError.invalidResponse
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch let failure as MidgardProviderError {
                if case .clientStatus = failure { throw failure }
                lastFailure = failure
            } catch {
                lastFailure = .unavailable
            }
        }
        throw lastFailure
    }

    private func perform(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        do {
            return try await transport.data(for: request)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw MidgardProviderError.unavailable
        }
    }

    private static let pageOutOfRangeMarkers = [
        "page should be within",
        "out of range",
        "exceeds",
        "page number",
        "greater than",
    ]

    static func isPageOutOfRangeErrorBody(_ data: Data) -> Bool {
        guard !data.isEmpty,
              let body = String(data: data, encoding: .utf8)?.lowercased()
        else {
            return false
        }
        return pageOutOfRangeMarkers.contains { body.contains($0) }
    }

    private static func isJSON(_ value: String?) -> Bool {
        guard let value else { return false }
        return value.split(separator: ";", maxSplits: 1).first?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "application/json"
    }

    private static func isValidQueryAddress(_ address: String) -> Bool {
        guard !address.isEmpty,
              address.utf8.allSatisfy({ ($0 >= 0x61 && $0 <= 0x7A) || ($0 >= 0x30 && $0 <= 0x39) }),
              let decoded = try? Bech32Codec.decode(address),
              let payload = try? BitConversion.convert(decoded.words, fromBits: 5, toBits: 8, pad: false),
              payload.count == 20,
              Bech32Codec.encode(hrp: decoded.hrp, words: decoded.words) == address
        else {
            return false
        }
        return true
    }

    struct Cursor: Equatable, Sendable {
        let recvPage: Int
        let sentPage: Int
    }

    private struct DirectionPage: Sendable {
        let items: [ParsedCosmosAction]
        let rawCount: Int
        let nextPage: Int
        let oldestTimestampNanos: Int64?

        static let exhausted = DirectionPage(items: [], rawCount: 0, nextPage: 0, oldestTimestampNanos: nil)
    }

    struct ParsedCosmosAction: Sendable {
        let hash: String
        let height: Int64
        let timestampNanos: Int64
        let action: MidgardAction
    }

    static func parseCursor(_ token: String?) -> Cursor? {
        guard let token else { return Cursor(recvPage: 1, sentPage: 1) }
        let parts = token.split(separator: ",", omittingEmptySubsequences: false)
        guard parts.count == 2,
              parts[0].hasPrefix("r:"),
              parts[1].hasPrefix("s:"),
              let recv = Int(parts[0].dropFirst(2)),
              let sent = Int(parts[1].dropFirst(2)),
              recv >= 0, sent >= 0,
              !(recv == 0 && sent == 0)
        else { return nil }
        return Cursor(recvPage: recv, sentPage: sent)
    }

    static func encodeCursor(recvPage: Int, sentPage: Int) -> String? {
        if recvPage <= 0 && sentPage <= 0 { return nil }
        return "r:\(max(0, recvPage)),s:\(max(0, sentPage))"
    }

    static func fromCosmosTxResponse(
        _ txResponse: CosmosTxResponse,
        fallbackTx: CosmosTx? = nil
    ) throws -> ParsedCosmosAction? {
        guard let rawHash = txResponse.txhash?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawHash.isEmpty,
              let transactionID = TransactionID(hash: rawHash.uppercased())
        else {
            throw MidgardProviderError.invalidResponse
        }
        let hash = transactionID.hash

        guard let heightString = txResponse.height,
              let height = Int64(heightString),
              height >= 0
        else {
            throw MidgardProviderError.invalidResponse
        }

        let timestampNanos = try parseTimestampNanoseconds(txResponse.timestamp)

        guard let code = txResponse.code else {
            throw MidgardProviderError.invalidResponse
        }
        let type = code == 0 ? "send" : "failed"
        let status = code == 0 ? "success" : "failed"

        let body = txResponse.tx?.body ?? fallbackTx?.body
        let authInfo = txResponse.tx?.authInfo ?? fallbackTx?.authInfo
        guard let body,
              let messages = body.messages,
              !messages.isEmpty
        else {
            return nil
        }

        var incoming = [MidgardActionTransaction]()
        var outgoing = [MidgardActionTransaction]()

        for message in messages {
            guard let object = message.object,
                  object["@type"]?.string == DirectSignCodec.cosmosBankMsgSendTypeURL
            else { continue }

            guard let fromAddress = object["from_address"]?.string, !fromAddress.isEmpty,
                  let toAddress = object["to_address"]?.string, !toAddress.isEmpty,
                  let amountArray = object["amount"]?.array
            else {
                throw MidgardProviderError.invalidResponse
            }

            for coinValue in amountArray {
                guard let coinObject = coinValue.object,
                      let denom = coinObject["denom"]?.string,
                      let amountString = coinObject["amount"]?.string,
                      !amountString.isEmpty,
                      amountString.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }),
                      BigUInt(amountString) != nil
                else {
                    throw MidgardProviderError.invalidResponse
                }

                // Unknown / IBC denoms throw AssetError.invalidNotation and are ignored cleanly.
                guard let asset = try? Network.Chain.cosmos.asset(for: denom) else { continue }
                let assetId = asset.description

                // Midgard convention: `in` holds sender spends, `out` holds recipient receives.
                incoming.append(MidgardActionTransaction(
                    address: fromAddress,
                    transactionHash: hash,
                    coins: [MidgardActionCoin(asset: assetId, amount: amountString)]
                ))
                outgoing.append(MidgardActionTransaction(
                    address: toAddress,
                    transactionHash: hash,
                    coins: [MidgardActionCoin(asset: assetId, amount: amountString)]
                ))
            }
        }

        guard !incoming.isEmpty || !outgoing.isEmpty else { return nil }

        var sendMetadata = [String: MidgardJSONValue]()
        if let memo = body.memo, !memo.isEmpty {
            sendMetadata["memo"] = .string(memo)
        }
        if let feeCoins = authInfo?.fee?.amount,
           let uatomFee = feeCoins.first(where: { $0.denom == Denom.uatom.rawValue }),
           let feeAmount = uatomFee.amount,
           !feeAmount.isEmpty,
           feeAmount.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }),
           BigUInt(feeAmount) != nil
        {
            sendMetadata["networkFees"] = .array([
                .object([
                    "asset": .string(Asset.atom.description),
                    "amount": .string(feeAmount),
                ]),
            ])
        }
        let metadata: MidgardJSONValue? = sendMetadata.isEmpty ? nil : .object(["send": .object(sendMetadata)])

        let action = MidgardAction(
            type: type,
            status: status,
            date: timestampNanos,
            height: height,
            incoming: incoming,
            outgoing: outgoing,
            metadata: metadata
        )
        return ParsedCosmosAction(
            hash: hash,
            height: height,
            timestampNanos: timestampNanos,
            action: action
        )
    }

    // Exact RFC-3339 / ISO-8601 UTC timestamp parser preserving nanosecond precision
    // without Foundation formatter or Double rounding limitations.
    static func parseTimestampNanoseconds(_ raw: String?) throws -> Int64 {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty
        else {
            throw MidgardProviderError.invalidResponse
        }
        let bytes = Array(trimmed.utf8)
        guard bytes.count >= 20 else { throw MidgardProviderError.invalidResponse }

        func parseDigits(_ start: Int, count: Int) throws -> Int64 {
            guard start + count <= bytes.count else { throw MidgardProviderError.invalidResponse }
            var value: Int64 = 0
            for index in start ..< (start + count) {
                let byte = bytes[index]
                guard byte >= 0x30 && byte <= 0x39 else { throw MidgardProviderError.invalidResponse }
                value = value * 10 + Int64(byte - 0x30)
            }
            return value
        }

        guard bytes[4] == 0x2D, // '-'
              bytes[7] == 0x2D, // '-'
              bytes[10] == 0x54 || bytes[10] == 0x74, // 'T' or 't'
              bytes[13] == 0x3A, // ':'
              bytes[16] == 0x3A // ':'
        else {
            throw MidgardProviderError.invalidResponse
        }

        let year = try parseDigits(0, count: 4)
        let month = try parseDigits(5, count: 2)
        let day = try parseDigits(8, count: 2)
        let hour = try parseDigits(11, count: 2)
        let minute = try parseDigits(14, count: 2)
        let second = try parseDigits(17, count: 2)

        guard (1 ... 12).contains(month),
              (0 ... 23).contains(hour),
              (0 ... 59).contains(minute),
              (0 ... 59).contains(second)
        else {
            throw MidgardProviderError.invalidResponse
        }
        let maxDay = Self.daysInMonth(year: year, month: month)
        guard (1 ... maxDay).contains(day) else {
            throw MidgardProviderError.invalidResponse
        }

        var cursor = 19
        var nanos: Int64 = 0
        if cursor < bytes.count && bytes[cursor] == 0x2E { // '.'
            cursor += 1
            let fracStart = cursor
            var multiplier: Int64 = 100_000_000
            while cursor < bytes.count && bytes[cursor] >= 0x30 && bytes[cursor] <= 0x39 {
                if multiplier > 0 {
                    nanos += Int64(bytes[cursor] - 0x30) * multiplier
                    multiplier /= 10
                }
                cursor += 1
            }
            guard cursor > fracStart else { throw MidgardProviderError.invalidResponse }
        }

        guard cursor < bytes.count else { throw MidgardProviderError.invalidResponse }
        let offsetSeconds: Int64
        if bytes[cursor] == 0x5A || bytes[cursor] == 0x7A { // 'Z' or 'z'
            cursor += 1
            offsetSeconds = 0
        } else if bytes[cursor] == 0x2B || bytes[cursor] == 0x2D { // '+' or '-'
            let sign: Int64 = bytes[cursor] == 0x2B ? 1 : -1
            cursor += 1
            guard cursor + 5 == bytes.count, bytes[cursor + 2] == 0x3A else {
                throw MidgardProviderError.invalidResponse
            }
            let tzHour = try parseDigits(cursor, count: 2)
            let tzMin = try parseDigits(cursor + 3, count: 2)
            guard (0 ... 23).contains(tzHour), (0 ... 59).contains(tzMin) else {
                throw MidgardProviderError.invalidResponse
            }
            offsetSeconds = sign * (tzHour * 3_600 + tzMin * 60)
            cursor += 5
        } else {
            throw MidgardProviderError.invalidResponse
        }
        guard cursor == bytes.count else { throw MidgardProviderError.invalidResponse }

        let days = Self.daysFromCivil(year: year, month: month, day: day)
        let seconds = days * 86_400 + hour * 3_600 + minute * 60 + second - offsetSeconds
        guard seconds > 0 else { throw MidgardProviderError.invalidResponse }

        let (secNanos, mulOverflow) = seconds.multipliedReportingOverflow(by: 1_000_000_000)
        guard !mulOverflow else { throw MidgardProviderError.invalidResponse }
        let (totalNanos, addOverflow) = secNanos.addingReportingOverflow(nanos)
        guard !addOverflow, totalNanos > 0 else { throw MidgardProviderError.invalidResponse }
        return totalNanos
    }

    private static func daysInMonth(year: Int64, month: Int64) -> Int64 {
        switch month {
        case 1, 3, 5, 7, 8, 10, 12: return 31
        case 4, 6, 9, 11: return 30
        case 2:
            let leap = (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0)
            return leap ? 29 : 28
        default: return 0
        }
    }

    private static func daysFromCivil(year: Int64, month: Int64, day: Int64) -> Int64 {
        let adjYear = month <= 2 ? year - 1 : year
        let era = (adjYear >= 0 ? adjYear : adjYear - 399) / 400
        let yoe = adjYear - era * 400
        let doy = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        return era * 146_097 + doe - 719_468
    }
}

struct CosmosTxSearchEnvelope: Decodable, Sendable {
    let txs: [CosmosTx]?
    let txResponses: [CosmosTxResponse]?
    let pagination: CosmosTxPagination?
    let total: String?

    enum CodingKeys: String, CodingKey {
        case txs
        case txResponses = "tx_responses"
        case pagination
        case total
    }
}

struct CosmosTxByHashEnvelope: Decodable, Sendable {
    let tx: CosmosTx?
    let txResponse: CosmosTxResponse?

    enum CodingKeys: String, CodingKey {
        case tx
        case txResponse = "tx_response"
    }
}

struct CosmosTxPagination: Decodable, Sendable {
    let nextKey: String?
    let total: String?

    enum CodingKeys: String, CodingKey {
        case nextKey = "next_key"
        case total
    }
}

struct CosmosTxResponse: Decodable, Sendable {
    let height: String?
    let txhash: String?
    let code: Int?
    let timestamp: String?
    let tx: CosmosTx?
}

struct CosmosTx: Decodable, Sendable {
    let body: CosmosTxBody?
    let authInfo: CosmosTxAuthInfo?

    enum CodingKeys: String, CodingKey {
        case body
        case authInfo = "auth_info"
    }
}

struct CosmosTxBody: Decodable, Sendable {
    let messages: [MidgardJSONValue]?
    let memo: String?
}

struct CosmosTxAuthInfo: Decodable, Sendable {
    let fee: CosmosTxFee?
}

struct CosmosTxFee: Decodable, Sendable {
    let amount: [CosmosTxCoin]?
}

struct CosmosTxCoin: Decodable, Sendable {
    let denom: String?
    let amount: String?
}
