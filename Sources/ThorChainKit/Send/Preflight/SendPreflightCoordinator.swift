import BigInt
import Foundation

struct SendPreflightAttempt: Sendable, Equatable {
    let clientID: UUID
    let generation: UInt64
    let attemptID: UUID
    let familyID: String?
    let routeID: String?

    func withRoute(_ routeID: String) -> SendPreflightAttempt {
        SendPreflightAttempt(clientID: clientID, generation: generation, attemptID: attemptID, familyID: familyID, routeID: routeID)
    }
}

struct SendQuoteRequest: Sendable {
    let sender: Address
    // Nil for a deposit.
    let recipient: Address?
    let amount: SendAmount
    let memo: String?
    // What is being sent. The network fee is always charged in RUNE, so a non-RUNE
    // denom draws the amount and the fee from two different balances.
    let denom: Denom

    init(sender: Address, recipient: Address?, amount: SendAmount, memo: String? = nil, denom: Denom = .rune) {
        self.sender = sender; self.recipient = recipient; self.amount = amount; self.memo = memo; self.denom = denom
    }
}

struct PreparedQuote: Sendable {
    let quote: SendQuote
    let snapshot: SendSnapshot
}

struct SendSnapshotResult: Sendable {
    let snapshot: SendSnapshot
    let attempt: SendPreflightAttempt
}

protocol ISendPreflightProvider: Sendable {
    func lease(minimumHeight: Int64?) async throws -> EndpointLease
    func estimateFee() async throws -> BigUInt
    func snapshot(request: SendQuoteRequest, lease: EndpointLease, height: Int64, policy: SendPolicy, attempt: SendPreflightAttempt) async throws -> SendSnapshot
    func snapshotResult(request: SendQuoteRequest, lease: EndpointLease, height: Int64, policy: SendPolicy, attempt: SendPreflightAttempt) async throws -> SendSnapshotResult
}

extension ISendPreflightProvider {}

struct SendPreflightFixtureProvider: ISendPreflightProvider {
    let fixture: SendSnapshot
    let leaseValue: EndpointLease

    init(fixture: SendSnapshot, lease: EndpointLease) {
        self.fixture = fixture; leaseValue = lease
    }

    func lease(minimumHeight: Int64?) async throws -> EndpointLease {
        guard minimumHeight.map({ leaseValue.commonReadHeight >= $0 }) ?? true else { throw SendError.heightUnproven }
        return leaseValue
    }

    func estimateFee() async throws -> BigUInt { fixture.nativeFee }

    func snapshot(request: SendQuoteRequest, lease: EndpointLease, height: Int64, policy: SendPolicy, attempt: SendPreflightAttempt) async throws -> SendSnapshot {
        try await snapshotResult(request: request, lease: lease, height: height, policy: policy, attempt: attempt).snapshot
    }

    func snapshotResult(request: SendQuoteRequest, lease: EndpointLease, height: Int64, policy: SendPolicy, attempt: SendPreflightAttempt) async throws -> SendSnapshotResult {
        guard lease.family.id == fixture.familyID, height == fixture.height else { throw SendError.heightUnproven }
        try policy.validate(memo: request.memo)
        return SendSnapshotResult(snapshot: fixture, attempt: attempt.withRoute("recipient-account"))
    }
}

final class SendPreflightCoordinator: @unchecked Sendable {
    private let runtime: TransactionSender
    private let provider: any ISendPreflightProvider
    private let policy: SendPolicy
    private let runner: EndpointOperationRunner

    init(runtime: TransactionSender, provider: any ISendPreflightProvider, policy: SendPolicy? = nil) {
        self.runtime = runtime; self.provider = provider; self.policy = policy ?? .standard
        runner = EndpointOperationRunner()
    }

    func estimateFee() async throws -> BigUInt {
        try await provider.estimateFee()
    }

    func prepareQuote(request: SendQuoteRequest) async throws -> PreparedQuote {
        try Task.checkCancellation()
        if request.sender.network.isStandardCosmos {
            guard request.recipient != nil, request.denom == .uatom else {
                throw SendError.operationUnavailable
            }
        }
        try policy.validate(memo: request.memo)
        if let recipient = request.recipient, recipient.network != request.sender.network { throw SendError.invalidRecipient }
        var activeAttempt: SendPreflightAttempt?
        do {
            var attempt = try await runtime.beginPreflight()
            activeAttempt = attempt
            let generation = attempt.generation
            let lease = try await runner.run(lifecycle: { !self.runtime.isAdmissionActive(generation: generation) }) { try await self.provider.lease(minimumHeight: nil) }
            attempt = try await runtime.bindFamily(attempt, familyID: lease.family.id)
            try await runtime.guardPreflight(attempt, familyID: lease.family.id)
            guard lease.commonReadHeight > 0 else { throw SendError.policyUnavailable }
            let snapshotAttempt = attempt
            let result = try await runner.run(familyID: lease.family.id, lifecycle: { !self.runtime.isAdmissionActive(generation: generation) }) {
                try await self.provider.snapshotResult(request: request, lease: lease, height: lease.commonReadHeight, policy: self.policy, attempt: snapshotAttempt)
            }
            // A deposit skips the recipient read, so its last route is mimir.
            let lastRoute = request.recipient == nil ? "mimir" : "recipient-account"
            guard result.attempt.routeID == lastRoute,
                  result.attempt.clientID == attempt.clientID,
                  result.attempt.generation == attempt.generation,
                  result.attempt.attemptID == attempt.attemptID,
                  result.attempt.familyID == attempt.familyID else { throw SendError.policyUnavailable }
            attempt = result.attempt
            activeAttempt = attempt
            try await runtime.guardPreflight(attempt, familyID: lease.family.id, routeID: lastRoute)
            let snapshot = result.snapshot
            guard snapshot.familyID == lease.family.id, snapshot.height == lease.commonReadHeight else { throw SendError.heightUnproven }
            guard try HaltEvaluator.evaluate(height: snapshot.height, mimir: snapshot.mimir) == .allowed else { throw SendError.chainHalted }
            guard snapshot.recipientClassification != .module else { throw SendError.recipientIsModule }
            guard snapshot.recipient == (request.recipient?.raw ?? "") else { throw SendError.invalidRecipient }
            try policy.validate(memo: request.memo, maximumBytes: snapshot.memoMaximumBytes)
            let quote = try await runtime.issuePreflightQuote(request: request, snapshot: snapshot)
            await runtime.finishPreflight(attempt)
            return PreparedQuote(quote: quote, snapshot: snapshot)
        } catch {
            if let activeAttempt { await runtime.finishPreflight(activeAttempt) }
            if let error = error as? EndpointOperationError, error == .lifecycleInvalidated { throw SendError.kitNotStarted }
            throw error
        }
    }
}

struct ThorNodeSendPreflightProvider: ISendPreflightProvider {
    let node: ThorNodeSendClient
    let leaseProvider: @Sendable () async throws -> EndpointLease
    let network: Network
    let runtime: TransactionSender?
    let runner: EndpointOperationRunner

    init(node: ThorNodeSendClient, leaseProvider: @escaping @Sendable () async throws -> EndpointLease, network: Network = .mainnet, runtime: TransactionSender? = nil, operationDeadline: TimeInterval? = nil) {
        self.node = node; self.leaseProvider = leaseProvider; self.network = network; self.runtime = runtime; runner = EndpointOperationRunner(deadline: operationDeadline)
    }

    func lease(minimumHeight: Int64?) async throws -> EndpointLease {
        let lease = try await leaseProvider()
        guard minimumHeight.map({ lease.commonReadHeight >= $0 }) ?? true else { throw SendError.policyUnavailable }
        return lease
    }

    // The fee is fixed chain-wide, so it needs one read and no send lifecycle: this is a
    // display value, not the fee a quote is signed against.
    func estimateFee() async throws -> BigUInt {
        let lease = try await lease(minimumHeight: nil)
        let route = try SendRoutes.route("network-fee", family: lease.family, chain: network.chain)
        let height = lease.commonReadHeight
        switch network.chain {
        case .thor:
            let response = try await node.read(
                route: route, using: lease, height: height,
                requestData: CosmosQueryCodec.networkRequest(height: height)
            )
            return try SendRouteDecoders.networkFee(response.value)
        case .maya:
            // mayanode serves no Network query; constants carry the default and a
            // non-negative mimir NATIVETRANSACTIONFEE overrides it (GetConfigInt64).
            let response = try await node.read(route: route, using: lease, height: height, requestData: Data())
            let constantsFee = try SendRouteDecoders.constantsNativeFee(response.value)
            let mimirRoute = try SendRoutes.route("mimir", family: lease.family, chain: network.chain)
            let mimirValues = try SendRouteDecoders.mimir(await node.read(route: mimirRoute, using: lease, height: height, requestData: Data()).value)
            return Self.nativeFee(constantsFee: constantsFee, mimirValues: mimirValues)
        case .cosmos:
            do {
                let response = try await node.read(route: route, using: lease, height: height, requestData: Data())
                return try SendRouteDecoders.feemarketGasPriceFee(response.value)
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as EndpointOperationError where error == .cancelled || error == .lifecycleInvalidated {
                throw error
            } catch {
                return SendRouteDecoders.cosmosDefaultFeeUatom
            }
        }
    }

    // GetConfigInt64 on the node: a non-negative mimir value overrides the constant.
    static func nativeFee(constantsFee: BigUInt, mimirValues: [String: Int64]) -> BigUInt {
        if let override = mimirValues["NATIVETRANSACTIONFEE"], override >= 0 {
            return BigUInt(override)
        }
        return constantsFee
    }

    func snapshot(request: SendQuoteRequest, lease: EndpointLease, height: Int64, policy: SendPolicy, attempt: SendPreflightAttempt) async throws -> SendSnapshot {
        try await snapshotResult(request: request, lease: lease, height: height, policy: policy, attempt: attempt).snapshot
    }

    func snapshotResult(request: SendQuoteRequest, lease: EndpointLease, height: Int64, policy: SendPolicy, attempt: SendPreflightAttempt) async throws -> SendSnapshotResult {
        guard height == lease.commonReadHeight else { throw SendError.heightUnproven }
        guard lease.verifiedChainId == network.expectedChainId else { throw SendError.policyUnavailable }
        let chain = network.chain
        if chain.isStandardCosmos {
            guard request.recipient != nil, request.denom == .uatom else {
                throw SendError.operationUnavailable
            }
        }
        let family = lease.family
        let route: @Sendable (String) throws -> SendManifestRoute = { name in
            try SendRoutes.route(name, family: family, chain: chain)
        }
        var routeAttempt = attempt
        func read(_ name: String, address: String? = nil, requestData: Data = Data(), queryParameterValue: String? = nil) async throws -> SendRouteResponse {
            if let runtime { routeAttempt = try await runtime.bindRoute(routeAttempt, routeID: name); try await runtime.guardPreflight(routeAttempt, familyID: lease.family.id, routeID: name) }
            let lifecycleGeneration = routeAttempt.generation
            let response = try await runner.run(familyID: lease.family.id, lifecycle: {
                if let runtime { return !runtime.isAdmissionActive(generation: lifecycleGeneration) }
                return false
            }) {
                try await self.node.read(route: route(name), using: lease, height: height, address: address, requestData: requestData, queryParameterValue: queryParameterValue)
            }
            if let runtime { try await runtime.guardPreflight(routeAttempt, familyID: lease.family.id, routeID: name) }
            return response
        }
        let accountRequest = try CosmosQueryCodec.accountRequest(address: request.sender.raw)
        let recipientRequest = try request.recipient.map { try CosmosQueryCodec.accountRequest(address: $0.raw) }
        // Only THOR's fee route takes an ABCI protobuf payload; Maya and Cosmos use REST.
        let feeRequest = network.chain == .thor ? try CosmosQueryCodec.networkRequest(height: height) : Data()
        let account = try await read("account", address: request.sender.raw, requestData: accountRequest)
        let fee: SendRouteResponse?
        if network.chain == .cosmos {
            do {
                fee = try await read("network-fee", requestData: feeRequest)
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as EndpointOperationError where error == .cancelled || error == .lifecycleInvalidated {
                throw error
            } catch let error as SendError where error == .kitNotStarted {
                throw error
            } catch {
                // Node may not expose x/feemarket (404/400/501) or return an invalid payload;
                // fall back to cosmosDefaultFeeUatom (5_000 uatom) after re-checking lifecycle.
                if let runtime {
                    try await runtime.guardPreflight(routeAttempt, familyID: lease.family.id, routeID: "network-fee")
                }
                fee = nil
            }
        } else {
            fee = try await read("network-fee", requestData: feeRequest)
        }
        let mimirValues: [String: Int64]
        if network.chain == .cosmos {
            mimirValues = [:]
        } else {
            mimirValues = try SendRouteDecoders.mimir(await read("mimir").value)
        }
        // A deposit has no recipient, so this read and its classification are skipped.
        var recipient: SendRouteResponse?
        if let requested = request.recipient {
            recipient = try await read("recipient-account", address: requested.raw, requestData: recipientRequest ?? Data())
        }
        guard account.code == 0 else { throw SendError.accountUnavailable }
        guard let accountValue = try CosmosQueryCodec.decodeAccountPayload(account.value),
              accountValue.typeURL != "/cosmos.auth.v1beta1.ModuleAccount",
              accountValue.address == request.sender.raw
        else {
            throw SendError.accountUnavailable
        }
        let nativeFee: BigUInt
        switch network.chain {
        case .thor:
            guard let fee else { throw SendError.providerUnavailable }
            nativeFee = try SendRouteDecoders.networkFee(fee.value)
        case .maya:
            guard let fee else { throw SendError.providerUnavailable }
            nativeFee = try Self.nativeFee(constantsFee: SendRouteDecoders.constantsNativeFee(fee.value), mimirValues: mimirValues)
        case .cosmos:
            if let fee, let parsed = try? SendRouteDecoders.feemarketGasPriceFee(fee.value) {
                nativeFee = parsed
            } else {
                nativeFee = SendRouteDecoders.cosmosDefaultFeeUatom
            }
        }
        // The native halt pair is keyed by the chain tag: HaltTHORChain halts THOR's own
        // sends, HaltMAYAChain halts Maya's — on Maya, HaltTHORChain refers to THORChain
        // as an observed external L1 and must not gate native sends. Cosmos Hub has no
        // mimir module, so all four flags remain -1 (unhalted).
        let mimirSnapshot: MimirSnapshot
        if network.chain == .cosmos {
            mimirSnapshot = MimirSnapshot(
                haltChainGlobal: -1,
                nodePauseChainGlobal: -1,
                haltNativeChain: -1,
                solvencyHaltNativeChain: -1
            )
        } else {
            let chainTag = network.chain.assetChainTag
            mimirSnapshot = MimirSnapshot(
                haltChainGlobal: Self.mimirValue(mimirValues, key: "HaltChainGlobal"),
                nodePauseChainGlobal: Self.mimirValue(mimirValues, key: "NodePauseChainGlobal"),
                haltNativeChain: Self.mimirValue(mimirValues, key: "Halt\(chainTag)Chain"),
                solvencyHaltNativeChain: Self.mimirValue(mimirValues, key: "SolvencyHalt\(chainTag)Chain")
            )
        }
        let memoMaximum = policy.memoMaximumBytes
        let forbidden = try ForbiddenModuleAddressSet(network: network)
        let classification: RecipientAccountClassification
        if let recipient, let requested = request.recipient {
            let recipientPayload = try CosmosQueryCodec.decodeAccountPayload(recipient.value, requireSecp256k1PublicKey: false)
            let recipientResponse = RecipientAccountResponse(height: height, code: recipient.code, codespace: recipient.codespace, type: recipientPayload?.typeURL, address: recipientPayload?.address, value: recipient.value)
            classification = try RecipientAccountClassifier.classify(recipientResponse, expectedHeight: height, recipient: requested.raw, forbidden: forbidden)
        } else {
            classification = .user
        }
        let allowZeroAmount = request.recipient == nil && !network.isStandardCosmos
        let amount = try policy.resolve(amount: request.amount, allowZero: allowZeroAmount)
        try policy.validate(memo: request.memo)
        return try SendSnapshotResult(snapshot: SendSnapshot(familyID: lease.family.id, chainID: lease.verifiedChainId, height: height, sender: request.sender.raw, recipient: request.recipient?.raw ?? "", accountNumber: accountValue.accountNumber, sequence: accountValue.sequence, amount: amount, nativeFee: nativeFee, denom: request.denom, mimir: mimirSnapshot, memoMaximumBytes: memoMaximum, recipientClassification: classification, policyRevision: forbidden.revision, accountPublicKey: accountValue.publicKeyTypeURL, accountPublicKeyData: accountValue.publicKeyData, restEndpoint: lease.family.cosmosRestURL.absoluteString, rpcEndpoint: lease.family.cometBftURL.absoluteString, manifestRevision: SendRoutes.manifestRevision(chain: chain)), attempt: routeAttempt)
    }

    // The map omits keys that were never set; the per-key route reported those as -1.
    private static func mimirValue(_ values: [String: Int64], key: String) -> Int64 {
        values[key.uppercased()] ?? -1
    }
}

enum SendRouteDecoders {
    static func balance(_ data: Data, expecting expected: String) throws -> (denom: String, amount: String) {
        let envelope = try exactObject(data, keys: ["balance"])
        guard let balance = envelope["balance"] as? [String: Any], Set(balance.keys) == ["denom", "amount"],
              let denom = balance["denom"] as? String, denom == expected,
              let amount = canonicalUnsigned(balance["amount"]) else { throw SendError.insufficientBalance }
        return (denom, amount)
    }

    static func networkFee(_ data: Data) throws -> BigUInt {
        let response = try Types_QueryNetworkResponse(serializedBytes: data)
        guard try response.serializedData() == data else { throw SendError.providerUnavailable }
        guard canonicalUnsigned(response.nativeTxFeeRune) != nil,
              let fee = BigUInt(response.nativeTxFeeRune), fee <= BigUInt(UInt64.max)
        else {
            throw SendError.providerUnavailable
        }
        return fee
    }

    // mayanode /{protocol}/constants: the native fee lives under int_64_values with the
    // same NativeTransactionFee key on both chains (in the chain's base units). Zero is
    // accepted to agree with the mimir override: GetConfigInt64 on the node treats any
    // non-negative value as the effective fee.
    static func constantsNativeFee(_ data: Data) throws -> BigUInt {
        guard JSONDuplicateKeyGuard.hasNoDuplicates(data) else { throw SendError.providerUnavailable }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let int64Values = object["int_64_values"] as? [String: Any],
              let fee = canonicalInt64(int64Values["NativeTransactionFee"]), fee >= 0
        else { throw SendError.providerUnavailable }
        return BigUInt(fee)
    }

    // Cosmos Hub fee bounds and gas parameters (uatom, 6 decimals), matching Android ThornodeApiProvider.
    static let cosmosGasLimit: UInt64 = DirectSignCodec.cosmosGasLimit
    static let cosmosMinFeeUatom: BigUInt = 1_500
    static let cosmosDefaultFeeUatom: BigUInt = 5_000
    static let cosmosMaxFeeUatom: BigUInt = 500_000

    static func feemarketGasPriceFee(_ data: Data) throws -> BigUInt {
        guard JSONDuplicateKeyGuard.hasNoDuplicates(data) else { throw SendError.providerUnavailable }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let prices = object["prices"] as? [[String: Any]],
              let entry = prices.first(where: { ($0["denom"] as? String) == Denom.uatom.rawValue }),
              let amount = entry["amount"] as? String,
              let fee = computeCosmosFee(amount)
        else {
            throw SendError.providerUnavailable
        }
        return fee
    }

    // Exact parity with Android ThornodeApiProvider.computeCosmosFee:
    //   fee = ceil(gasPrice * 1.5 * 200_000), floor-clamped to 1_500 uatom, and REJECTED
    //   (returning nil so callers fall back to cosmosDefaultFeeUatom = 5_000 uatom) whenever
    //   the computed fee exceeds cosmosMaxFeeUatom (500_000 uatom).
    // Parses decimal / scientific notation using exact integer arithmetic (no floating-point
    // precision loss) and checks bounds BEFORE scaling so extreme exponents cannot cause
    // excessive allocation or DoS.
    static func computeCosmosFee(_ gasPriceString: String?) -> BigUInt? {
        guard let trimmed = gasPriceString?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              trimmed.utf8.count <= 128
        else { return nil }

        let bytes = Array(trimmed.utf8)
        guard bytes.allSatisfy({ $0 >= 0x20 && $0 <= 0x7E }) else { return nil }

        var cursor = 0
        if bytes[cursor] == 0x2D { // '-' -> non-positive
            return nil
        }
        if bytes[cursor] == 0x2B { // '+'
            cursor += 1
            guard cursor < bytes.count else { return nil }
        }

        var expSplit: Int?
        for index in cursor ..< bytes.count {
            if bytes[index] == 0x65 || bytes[index] == 0x45 { // 'e' or 'E'
                guard expSplit == nil else { return nil }
                expSplit = index
            }
        }
        let mantissaEnd = expSplit ?? bytes.count
        guard mantissaEnd > cursor else { return nil }

        var intDigits = [UInt8]()
        var fracDigits = [UInt8]()
        var sawDot = false
        for index in cursor ..< mantissaEnd {
            let byte = bytes[index]
            if byte == 0x2E { // '.'
                guard !sawDot else { return nil }
                sawDot = true
            } else if byte >= 0x30 && byte <= 0x39 {
                if sawDot {
                    fracDigits.append(byte)
                } else {
                    intDigits.append(byte)
                }
            } else {
                return nil
            }
        }
        guard !intDigits.isEmpty || !fracDigits.isEmpty else { return nil }

        var parsedExp: Int64 = 0
        var expClampedHigh = false
        var expClampedLow = false
        if let eIndex = expSplit {
            var eCursor = eIndex + 1
            guard eCursor < bytes.count else { return nil }
            var expNegative = false
            if bytes[eCursor] == 0x2D {
                expNegative = true
                eCursor += 1
            } else if bytes[eCursor] == 0x2B {
                eCursor += 1
            }
            guard eCursor < bytes.count else { return nil }
            let expLimit: Int64 = 1_000_000
            for index in eCursor ..< bytes.count {
                let byte = bytes[index]
                guard byte >= 0x30 && byte <= 0x39 else { return nil }
                if !expClampedHigh && !expClampedLow {
                    let digit = Int64(byte - 0x30)
                    let next = parsedExp * 10 + digit
                    if next > expLimit {
                        if expNegative {
                            expClampedLow = true
                        } else {
                            expClampedHigh = true
                        }
                    } else {
                        parsedExp = next
                    }
                }
            }
            if expNegative && !expClampedLow {
                parsedExp = -parsedExp
            }
        }

        let combined = intDigits + fracDigits
        guard let firstNonZero = combined.firstIndex(where: { $0 != 0x30 }) else {
            return nil
        }

        if expClampedHigh { return nil }
        if expClampedLow { return cosmosMinFeeUatom }

        let sigString = String(decoding: combined[firstNonZero...], as: UTF8.self)
        guard let sigValue = BigUInt(sigString) else { return nil }

        // price = sigValue * 10^(parsedExp - fracDigits.count)
        // estimated = price * 1.5 * 200_000 = (sigValue * 3) * 10^(parsedExp - fracDigits.count + 5)
        let scaled = sigValue * 3
        let scaleExp = parsedExp - Int64(fracDigits.count) + 5
        let digitCount = Int64(String(scaled).count)

        if digitCount - 1 + scaleExp >= 6 { // >= 1_000_000 > 500_000
            return nil
        }
        if digitCount + scaleExp <= 3 { // < 1_000 < 1_500
            return cosmosMinFeeUatom
        }

        let estimatedCeiling: BigUInt
        if scaleExp >= 0 {
            estimatedCeiling = scaled * BigUInt(10).power(Int(scaleExp))
        } else {
            let denominator = BigUInt(10).power(Int(-scaleExp))
            estimatedCeiling = (scaled + denominator - 1) / denominator
        }

        if estimatedCeiling > cosmosMaxFeeUatom { return nil }
        if estimatedCeiling <= cosmosMinFeeUatom { return cosmosMinFeeUatom }
        return estimatedCeiling
    }

    static func mimir(_ data: Data) throws -> [String: Int64] {
        guard JSONDuplicateKeyGuard.hasNoDuplicates(data) else { throw SendError.policyUnavailable }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any], !object.isEmpty else {
            throw SendError.policyUnavailable
        }
        var values = [String: Int64]()
        for (key, raw) in object {
            guard let number = raw as? NSNumber, let value = Int64(exactly: number), value >= -1 else {
                throw SendError.policyUnavailable
            }
            values[key] = value
        }
        return values
    }

    private static func exactObject(_ data: Data, keys: Set<String>) throws -> [String: Any] {
        guard JSONDuplicateKeyGuard.hasNoDuplicates(data) else { throw SendError.providerUnavailable }
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any], Set(object.keys) == keys else {
            throw SendError.providerUnavailable
        }
        return object
    }

    private static func canonicalUnsigned(_ value: Any?) -> String? {
        guard let string = value as? String, !string.isEmpty,
              string == "0" || (string.first != "0" && string.allSatisfy { $0.isNumber }) else { return nil }
        return string
    }

    private static func canonicalInt64(_ value: Any?) -> Int64? {
        if let number = value as? NSNumber { return Int64(exactly: number) }
        if let string = value as? String, !string.isEmpty, string == "0" || string.first != "0" { return Int64(string) }
        return nil
    }
}
