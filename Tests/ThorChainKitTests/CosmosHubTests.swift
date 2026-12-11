import BigInt
import Foundation
import HdWalletKit
import SwiftProtobuf
@testable import ThorChainKit
import XCTest

final class CosmosHubTests: XCTestCase {
    // Standard BIP-39 12-word test mnemonic; golden values match Android CosmosMainnetTest
    // at m/44'/118'/0'/0/0.
    private let goldenMnemonic = "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about"
    private let expectedPrivateKeyHex = "c4a48e2fce1481cd3294b4490f6678090ea98d3d0e5cd984558ab0968741b104"
    private let expectedPublicKeyHex = "024f4e2ad99c34d60b9ba6283c9431a8418af8673212961f97a77b6377fcd05b62"
    private let expectedAddress = "cosmos19rl4cm2hmr8afy4kldpxz3fka4jguq0auqdal4"
    private let recipientAddress = "cosmos1qqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqnrql8a"

    // MARK: - Golden BIP-39 / SLIP-44 Coin Type 118 Derivation

    func testGoldenMnemonicDerivesExactCosmosHubKeyAndAddress() throws {
        let seed = try XCTUnwrap(Mnemonic.seed(mnemonic: goldenMnemonic.split(separator: " ").map(String.init)))

        let privateKey = try Signer.privateKey(seed: seed, network: .cosmosMainnet)
        XCTAssertEqual(privateKey.hexString, expectedPrivateKeyHex)

        let signer = try Signer.instance(seed: seed, network: .cosmosMainnet)
        XCTAssertEqual(signer.compressedPublicKey.hexString, expectedPublicKeyHex)

        let address = try Signer.address(seed: seed, network: .cosmosMainnet)
        XCTAssertEqual(address.raw, expectedAddress)
        XCTAssertEqual(address.network, .cosmosMainnet)

        // THORChain and MayaChain still derive coin type 931, distinct from Cosmos Hub 118.
        let thorKey = try Signer.privateKey(seed: seed, network: .mainnet)
        let mayaKey = try Signer.privateKey(seed: seed, network: .mayaMainnet)
        XCTAssertEqual(thorKey, mayaKey)
        XCTAssertNotEqual(thorKey, privateKey)
    }

    func testDerivationPathRespectsNetworkCoinType() throws {
        XCTAssertEqual(DerivationPath.defaultAccount.rawValue, "m/44'/931'/0'/0/0")
        XCTAssertEqual(DerivationPath.defaultAccount(for: .mainnet).rawValue, "m/44'/931'/0'/0/0")
        XCTAssertEqual(DerivationPath.defaultAccount(for: .mayaMainnet).rawValue, "m/44'/931'/0'/0/0")
        XCTAssertEqual(DerivationPath.defaultAccount(for: .cosmosMainnet).rawValue, "m/44'/118'/0'/0/0")

        XCTAssertEqual(
            try DerivationPath("m/44'/118'/0'/0/0", network: .cosmosMainnet),
            DerivationPath.defaultAccount(for: .cosmosMainnet)
        )
        XCTAssertThrowsError(try DerivationPath("m/44'/931'/0'/0/0", network: .cosmosMainnet)) { error in
            XCTAssertEqual(error as? DerivationPathError, .invalidCoinType)
        }
        XCTAssertThrowsError(try DerivationPath("m/44'/118'/0'/0/0")) { error in
            XCTAssertEqual(error as? DerivationPathError, .invalidCoinType)
        }
    }

    // MARK: - Network, Denom, Asset, Address & Module Addresses

    func testCosmosMainnetConstantsAndAssetResolver() throws {
        let network = Network.cosmosMainnet
        XCTAssertEqual(network.environment, .mainnet)
        XCTAssertEqual(network.expectedChainId, "cosmoshub-4")
        XCTAssertEqual(network.accountHrp, "cosmos")
        XCTAssertEqual(network.coinType, 118)
        XCTAssertEqual(network.chain, .cosmos)
        XCTAssertEqual(network.nativeDenom, .uatom)
        XCTAssertEqual(network.chain.nativeAsset, .atom)
        XCTAssertEqual(network.decimals, 6)
        XCTAssertEqual(network.protocolPath, "cosmos")
        XCTAssertEqual(network.chain.assetChainTag, "GAIA")
        XCTAssertTrue(network.isStandardCosmos)
        XCTAssertTrue(network.chain.isStandardCosmos)
        XCTAssertFalse(Network.mainnet.isStandardCosmos)
        XCTAssertFalse(Network.mayaMainnet.isStandardCosmos)
        XCTAssertEqual(Asset.atom.description, "GAIA.ATOM")
        XCTAssertEqual(Denom.uatom.rawValue, "uatom")
        XCTAssertNotEqual(network.persistenceKey, Network.mainnet.persistenceKey)
        XCTAssertNotEqual(network.persistenceKey, Network.mayaMainnet.persistenceKey)

        // Denom <-> Asset resolution for Cosmos Hub
        XCTAssertEqual(try Network.Chain.cosmos.asset(for: "uatom"), .atom)
        XCTAssertEqual(try Network.Chain.cosmos.asset(for: "UATOM"), .atom)
        XCTAssertEqual(try Network.Chain.cosmos.asset(for: "GAIA.ATOM"), .atom)
        XCTAssertEqual(try Network.Chain.cosmos.asset(for: "gaia.atom"), .atom)
        XCTAssertEqual(Network.Chain.cosmos.denom(for: .atom), "uatom")

        // IBC and unknown denoms throw cleanly rather than producing bogus assets
        for unknown in [
            "ibc/27394FB092D2ECCD56123C74F36E4C1F926001CEADA9CA97EA622B25F41E5EB2",
            "factory/cosmos1abc/token",
            "uosmo",
            "atom",
            "rune",
            "cacao",
            "BTC.BTC",
            "",
        ] {
            XCTAssertThrowsError(try Network.Chain.cosmos.asset(for: unknown), unknown)
        }
    }

    func testAddressAcceptsCosmosOnlyForCosmosMainnet() throws {
        let addr = try Address(expectedAddress, network: .cosmosMainnet)
        XCTAssertEqual(addr.raw, expectedAddress)
        XCTAssertEqual(try Address(expectedAddress.uppercased(), network: .cosmosMainnet).raw, expectedAddress)

        // Cross-network HRP mismatches must be rejected
        XCTAssertThrowsError(try Address(expectedAddress, network: .mainnet)) { error in
            XCTAssertEqual(error as? AddressError, .wrongHrp(expected: "thor", actual: "cosmos"))
        }
        XCTAssertThrowsError(try Address(expectedAddress, network: .mayaMainnet)) { error in
            XCTAssertEqual(error as? AddressError, .wrongHrp(expected: "maya", actual: "cosmos"))
        }
        XCTAssertThrowsError(try Address("thor1x0jkvqdh2hlpeztd5zyyk70n3efx6mhudkmnn2", network: .cosmosMainnet)) { error in
            XCTAssertEqual(error as? AddressError, .wrongHrp(expected: "cosmos", actual: "thor"))
        }
        XCTAssertThrowsError(try Address("maya10sy79jhw9hw9sqwdgu0k4mw4qawzl7czewzs47", network: .cosmosMainnet)) { error in
            XCTAssertEqual(error as? AddressError, .wrongHrp(expected: "cosmos", actual: "maya"))
        }
    }

    func testForbiddenModuleAddressesDeriveAndMatchAllSevenCosmosHubModules() throws {
        let cosmosSet = try ForbiddenModuleAddressSet(network: .cosmosMainnet)
        XCTAssertEqual(cosmosSet.revision, "cosmoshub-4-module-addresses-v1")
        XCTAssertEqual(ForbiddenModuleAddressSet.cosmosPinnedModuleVectors.count, 7)
        for (_, address) in ForbiddenModuleAddressSet.cosmosPinnedModuleVectors {
            XCTAssertTrue(cosmosSet.contains(address), "missing module address: \(address)")
            XCTAssertTrue(cosmosSet.contains(address.uppercased()))
        }
        XCTAssertFalse(cosmosSet.contains(expectedAddress))
        XCTAssertFalse(cosmosSet.contains("thor1g98cy3n9mmjrpn0sxmn63lztelera37n8n67c0"))
        XCTAssertFalse(cosmosSet.contains("maya1g98cy3n9mmjrpn0sxmn63lztelera37n8yyjwl"))
    }

    // MARK: - DirectSignCodec (/cosmos.bank.v1beta1.MsgSend & MsgDeposit rejection)

    func testDirectSignCodecBuildsStandardCosmosBankMsgSendWithFeeAndPinnedChainID() async throws {
        let seed = try XCTUnwrap(Mnemonic.seed(mnemonic: goldenMnemonic.split(separator: " ").map(String.init)))
        let signer = try Signer.instance(seed: seed, network: .cosmosMainnet)
        let sender = try Address(expectedAddress, network: .cosmosMainnet)
        let recipient = try Address(recipientAddress, network: .cosmosMainnet)

        let snapshot = try makeCosmosSnapshot(
            sender: sender.raw,
            recipient: recipient.raw,
            amount: 1_500_000,
            nativeFee: 7_500,
            publicKey: signer.compressedPublicKey
        )
        let quote = try makeCosmosQuote(
            sender: sender,
            recipient: recipient,
            amount: 1_500_000,
            nativeFee: 7_500,
            memo: "cosmos-hub-memo",
            snapshot: snapshot
        )

        let payload = try DirectSignCodec.makeSignPayload(
            snapshot: snapshot,
            quote: PreparedQuote(quote: quote, snapshot: snapshot),
            publicKey: signer.compressedPublicKey,
            sequence: 42
        )

        let signDoc = try Cosmos_Tx_V1beta1_SignDoc(serializedBytes: payload.signDocBytes)
        XCTAssertEqual(signDoc.chainID, "cosmoshub-4")
        XCTAssertEqual(signDoc.accountNumber, 98765)

        let body = try Cosmos_Tx_V1beta1_TxBody(serializedBytes: signDoc.bodyBytes)
        XCTAssertEqual(body.memo, "cosmos-hub-memo")
        XCTAssertEqual(body.messages.count, 1)
        XCTAssertEqual(body.messages[0].typeURL, "/cosmos.bank.v1beta1.MsgSend")

        let msgSend = try Cosmos_Bank_V1beta1_MsgSend(serializedBytes: body.messages[0].value)
        XCTAssertEqual(msgSend.fromAddress, expectedAddress)
        XCTAssertEqual(msgSend.toAddress, recipientAddress)
        XCTAssertEqual(msgSend.amount.count, 1)
        XCTAssertEqual(msgSend.amount[0].denom, "uatom")
        XCTAssertEqual(msgSend.amount[0].amount, "1500000")

        let authInfo = try Cosmos_Tx_V1beta1_AuthInfo(serializedBytes: signDoc.authInfoBytes)
        XCTAssertEqual(authInfo.signerInfos.first?.sequence, 42)
        XCTAssertEqual(authInfo.fee.gasLimit, 200_000)
        XCTAssertEqual(authInfo.fee.amount.count, 1)
        XCTAssertEqual(authInfo.fee.amount[0].denom, "uatom")
        XCTAssertEqual(authInfo.fee.amount[0].amount, "7500")

        // End-to-end signature verification and TxRaw assembly
        let sig = try await signer.sign(digest: payload.digest)
        let compact = try SignerVerifier().verify(signature: sig, digest: payload.digest, publicKey: signer.compressedPublicKey)
        let txRaw = try DirectSignCodec.makeTxRaw(payload: payload, compactSignature: compact.rawValue)
        XCTAssertEqual(txRaw.transactionID.hash.count, 64)
        let decodedRaw = try Cosmos_Tx_V1beta1_TxRaw(serializedBytes: txRaw.txRaw)
        XCTAssertEqual(decodedRaw.bodyBytes, payload.bodyBytes)
        XCTAssertEqual(decodedRaw.authInfoBytes, payload.authInfoBytes)
        XCTAssertEqual(decodedRaw.signatures, [compact.rawValue])
    }

    func testDirectSignCodecRejectsZeroFeeWrongChainIDWrongPrefixAndDepositsOnCosmos() throws {
        let seed = try XCTUnwrap(Mnemonic.seed(mnemonic: goldenMnemonic.split(separator: " ").map(String.init)))
        let signer = try Signer.instance(seed: seed, network: .cosmosMainnet)
        let sender = try Address(expectedAddress, network: .cosmosMainnet)
        let recipient = try Address(recipientAddress, network: .cosmosMainnet)

        // Zero fee must fail closed on Cosmos Hub
        let zeroFeeSnapshot = try makeCosmosSnapshot(
            sender: sender.raw,
            recipient: recipient.raw,
            amount: 100,
            nativeFee: 0,
            publicKey: signer.compressedPublicKey
        )
        let zeroFeeQuote = try makeCosmosQuote(
            sender: sender,
            recipient: recipient,
            amount: 100,
            nativeFee: 0,
            snapshot: zeroFeeSnapshot
        )
        XCTAssertThrowsError(try DirectSignCodec.makeSignPayload(
            snapshot: zeroFeeSnapshot,
            quote: PreparedQuote(quote: zeroFeeQuote, snapshot: zeroFeeSnapshot),
            publicKey: signer.compressedPublicKey,
            sequence: 1
        )) { error in
            XCTAssertEqual(error as? SendError, .operationUnavailable)
        }

        // Wrong chainID with cosmos sender must fail closed
        let wrongChainSnapshot = try makeCosmosSnapshot(
            chainID: "thorchain-1",
            sender: sender.raw,
            recipient: recipient.raw,
            amount: 100,
            nativeFee: 5_000,
            publicKey: signer.compressedPublicKey
        )
        let wrongChainQuote = try makeCosmosQuote(
            sender: sender,
            recipient: recipient,
            amount: 100,
            nativeFee: 5_000,
            snapshot: wrongChainSnapshot
        )
        XCTAssertThrowsError(try DirectSignCodec.makeSignPayload(
            snapshot: wrongChainSnapshot,
            quote: PreparedQuote(quote: wrongChainQuote, snapshot: wrongChainSnapshot),
            publicKey: signer.compressedPublicKey,
            sequence: 1
        )) { error in
            XCTAssertEqual(error as? SendError, .operationUnavailable)
        }

        // MsgDeposit must be rejected on Cosmos Hub
        let depositContext = DepositContext(
            sender: expectedAddress,
            chainID: "cosmoshub-4",
            accountNumber: 1,
            sequence: 1
        )
        XCTAssertThrowsError(try DirectSignCodec.makeDepositSignPayload(
            context: depositContext,
            asset: .atom,
            amount: 100,
            memo: "=:THOR.RUNE:thor1...",
            publicKey: signer.compressedPublicKey
        )) { error in
            XCTAssertEqual(error as? SendError, .operationUnavailable)
        }
    }

    // MARK: - Feemarket Fee Policy

    func testFeemarketFeeMathBoundsScientificNotationAndValidation() throws {
        // Default Cosmos Hub gas price: 0.005 * 1.5 * 200_000 = 1_500 uatom
        XCTAssertEqual(SendRouteDecoders.computeCosmosFee("0.005000000000000000"), 1_500)
        // Busy gas price: 0.025 * 1.5 * 200_000 = 7_500 uatom
        XCTAssertEqual(SendRouteDecoders.computeCosmosFee("0.025"), 7_500)
        // Fractional ceiling rounding: 0.0050001 * 300_000 = 1500.03 -> 1_501 uatom
        XCTAssertEqual(SendRouteDecoders.computeCosmosFee("0.0050001"), 1_501)
        // Floor clamp to 1_500 uatom
        XCTAssertEqual(SendRouteDecoders.computeCosmosFee("0.0001"), 1_500)
        XCTAssertEqual(SendRouteDecoders.computeCosmosFee("1e-2147483647"), 1_500)
        XCTAssertEqual(SendRouteDecoders.computeCosmosFee("1e-99999999999999999999"), 1_500)
        // Exact upper boundary 500_000 uatom (ceil(1.666666... * 300_000) == 500_000) is accepted
        XCTAssertEqual(SendRouteDecoders.computeCosmosFee("1.666666"), 500_000)
        XCTAssertEqual(SendRouteDecoders.computeCosmosFee("1.666666666666666666"), 500_000)
        // Above upper boundary or absurd/DoS gas prices MUST return nil (so callers fall back to 5_000 uatom)
        for excessive in [
            "1.666667",
            "5.0",
            "100",
            "1e9999999",
            "1e999999999999999999999999",
            "9.99e100000",
        ] {
            XCTAssertNil(SendRouteDecoders.computeCosmosFee(excessive), "should reject excessive gas price: \(excessive)")
            let excessiveJSON = Data(#"{"prices":[{"denom":"uatom","amount":"\#(excessive)"}]}"#.utf8)
            XCTAssertThrowsError(try SendRouteDecoders.feemarketGasPriceFee(excessiveJSON), "feemarketGasPriceFee should throw for: \(excessive)")
        }

        // Rejected inputs
        for invalid in [
            nil,
            "",
            "   ",
            "0",
            "0.00000000",
            "0e999999999",
            "-0.005",
            "NaN",
            "Infinity",
            "0.005abc",
            "1e",
            "1e+",
            ".",
            String(repeating: "9", count: 129),
        ] {
            XCTAssertNil(SendRouteDecoders.computeCosmosFee(invalid), "should reject: \(String(describing: invalid))")
        }

        // Full JSON envelope decoding (multi-denom picks uatom)
        let json = Data(#"{"prices":[{"denom":"ibc/ABCD","amount":"1.0"},{"denom":"uatom","amount":"0.025000000000000000"}]}"#.utf8)
        XCTAssertEqual(try SendRouteDecoders.feemarketGasPriceFee(json), 7_500)

        // Duplicate keys or missing uatom rejected
        let dup = Data(#"{"prices":[{"denom":"uatom","amount":"0.025"}],"prices":[]}"#.utf8)
        XCTAssertThrowsError(try SendRouteDecoders.feemarketGasPriceFee(dup))
        let missing = Data(#"{"prices":[{"denom":"uosmo","amount":"0.025"}]}"#.utf8)
        XCTAssertThrowsError(try SendRouteDecoders.feemarketGasPriceFee(missing))
    }

    // MARK: - Cosmos Send Routes & Preflight (skips mimir, module rejection, fee fallback)

    func testCosmosSendRoutesOmitMimirAndUseFeemarket() throws {
        let templates = SendRoutes.templates(chain: .cosmos)
        XCTAssertEqual(templates.map(\.route), ["account", "network-fee", "recipient-account"])
        XCTAssertEqual(SendRoutes.manifestRevision(chain: .cosmos), "cosmos-manifest-v1")
        XCTAssertEqual(SendRoutes.schemaRevision(chain: .cosmos), "cosmos-s1-v1")
        XCTAssertEqual(SendRoutes.nodeRevision(chain: .cosmos), "gaia-v22")

        let fee = try XCTUnwrap(templates.first { $0.route == "network-fee" })
        XCTAssertEqual(fee.path, "/feemarket/v1/gas_prices")
        XCTAssertEqual(fee.decoder, .feemarketGasPrices)
        XCTAssertEqual(fee.requestEncoding, .jsonREST)
        XCTAssertEqual(fee.proofMode, .restHeader)
        XCTAssertEqual(fee.role, .rest)
        XCTAssertNil(fee.historicalHeightParameter)
    }

    func testCosmosPreflightSkipsMimirComputesFeeFallsBackOn404AndRejectsModuleRecipient() async throws {
        let sender = try Address(expectedAddress, network: .cosmosMainnet)
        let recipient = try Address(recipientAddress, network: .cosmosMainnet)
        let moduleRecipient = try Address("cosmos17xpfvakm2amg962yls6f84z3kell8c5lserqta", network: .cosmosMainnet)
        let family = try EndpointFamilyDescriptor(
            id: "PublicNode",
            cosmosRestURL: URL(string: "https://cosmos-rest.publicnode.com")!,
            cometBftURL: URL(string: "https://cosmos-rpc.publicnode.com")!
        )
        let lease = EndpointLease(
            family: family,
            verifiedChainId: "cosmoshub-4",
            cosmosReadHeight: 24_000_000,
            cometReferenceHeight: 24_000_000,
            poolGeneration: 1
        )

        var senderAccount = Cosmos_Auth_V1beta1_BaseAccount()
        senderAccount.address = sender.raw
        senderAccount.accountNumber = 123
        senderAccount.sequence = 7
        var senderResp = Cosmos_Auth_V1beta1_QueryAccountResponse()
        senderResp.account.typeURL = "/cosmos.auth.v1beta1.BaseAccount"
        senderResp.account.value = try senderAccount.serializedData()

        var recipientAccount = Cosmos_Auth_V1beta1_BaseAccount()
        recipientAccount.address = recipient.raw
        recipientAccount.accountNumber = 456
        recipientAccount.sequence = 0
        var recipientResp = Cosmos_Auth_V1beta1_QueryAccountResponse()
        recipientResp.account.typeURL = "/cosmos.auth.v1beta1.BaseAccount"
        recipientResp.account.value = try recipientAccount.serializedData()

        // 1. Live feemarket price -> 7_500 uatom, no mimir request made
        let transport = try CosmosPreflightTransport(
            height: 24_000_000,
            account: senderResp.serializedData(),
            recipient: recipientResp.serializedData(),
            feemarketStatus: 200,
            feemarketBody: #"{"prices":[{"denom":"uatom","amount":"0.025000000000000000"}]}"#
        )
        let runtime = TransactionSender(address: sender)
        await runtime.activate(generation: 1)
        let provider = ThorNodeSendPreflightProvider(
            node: ThorNodeSendClient(transport: transport),
            leaseProvider: { lease },
            network: .cosmosMainnet,
            runtime: runtime
        )
        let coordinator = SendPreflightCoordinator(runtime: runtime, provider: provider)
        let prepared = try await coordinator.prepareQuote(
            request: SendQuoteRequest(sender: sender, recipient: recipient, amount: .exact(1_000_000), denom: .uatom)
        )
        XCTAssertEqual(prepared.quote.nativeFee, 7_500)
        XCTAssertEqual(prepared.snapshot.chainID, "cosmoshub-4")
        XCTAssertEqual(prepared.snapshot.manifestRevision, "cosmos-manifest-v1")
        XCTAssertEqual(prepared.snapshot.policyRevision, "cosmoshub-4-module-addresses-v1")
        let preflightRoutes = await transport.routes
        let preflightRequests = await transport.requests
        XCTAssertEqual(preflightRoutes, ["account", "network-fee", "recipient-account"])
        XCTAssertFalse(preflightRequests.contains { $0.url?.path.contains("mimir") == true })
        XCTAssertFalse(preflightRequests.contains { $0.url?.path.contains("thorchain") == true })
        let estimatedFee = try await coordinator.estimateFee()
        XCTAssertEqual(estimatedFee, 7_500)

        // 2. Feemarket 404 -> safely falls back to 5_000 uatom instead of failing send
        let fallbackTransport = try CosmosPreflightTransport(
            height: 24_000_000,
            account: senderResp.serializedData(),
            recipient: recipientResp.serializedData(),
            feemarketStatus: 404,
            feemarketBody: #"{"code":12,"message":"not implemented"}"#
        )
        let fallbackProvider = ThorNodeSendPreflightProvider(
            node: ThorNodeSendClient(transport: fallbackTransport),
            leaseProvider: { lease },
            network: .cosmosMainnet,
            runtime: runtime
        )
        let fallbackCoordinator = SendPreflightCoordinator(runtime: runtime, provider: fallbackProvider)
        let fallbackPrepared = try await fallbackCoordinator.prepareQuote(
            request: SendQuoteRequest(sender: sender, recipient: recipient, amount: .exact(1_000_000), denom: .uatom)
        )
        XCTAssertEqual(fallbackPrepared.quote.nativeFee, 5_000)
        let fallbackEstimatedFee = try await fallbackCoordinator.estimateFee()
        XCTAssertEqual(fallbackEstimatedFee, 5_000)

        // 2b. Adversarial/absurd feemarket gas prices ("5.0", "100", "1e9999999") -> fall back to 5_000 uatom
        for absurdPrice in ["5.0", "100", "1e9999999"] {
            let absurdTransport = try CosmosPreflightTransport(
                height: 24_000_000,
                account: senderResp.serializedData(),
                recipient: recipientResp.serializedData(),
                feemarketStatus: 200,
                feemarketBody: #"{"prices":[{"denom":"uatom","amount":"\#(absurdPrice)"}]}"#
            )
            let absurdProvider = ThorNodeSendPreflightProvider(
                node: ThorNodeSendClient(transport: absurdTransport),
                leaseProvider: { lease },
                network: .cosmosMainnet,
                runtime: runtime
            )
            let absurdCoordinator = SendPreflightCoordinator(runtime: runtime, provider: absurdProvider)
            let absurdPrepared = try await absurdCoordinator.prepareQuote(
                request: SendQuoteRequest(sender: sender, recipient: recipient, amount: .exact(1_000_000), denom: .uatom)
            )
            XCTAssertEqual(absurdPrepared.quote.nativeFee, 5_000, "prepareQuote should fall back for \(absurdPrice)")
            let absurdEstimatedFee = try await absurdCoordinator.estimateFee()
            XCTAssertEqual(absurdEstimatedFee, 5_000, "estimateFee should fall back for \(absurdPrice)")
        }

        // 3. Pinned Cosmos Hub module recipient (fee_collector) rejected with recipientIsModule
        var moduleBase = Cosmos_Auth_V1beta1_BaseAccount()
        moduleBase.address = moduleRecipient.raw
        var moduleAcc = Cosmos_Auth_V1beta1_ModuleAccount()
        moduleAcc.baseAccount = moduleBase
        moduleAcc.name = "fee_collector"
        var moduleResp = Cosmos_Auth_V1beta1_QueryAccountResponse()
        moduleResp.account.typeURL = "/cosmos.auth.v1beta1.ModuleAccount"
        moduleResp.account.value = try moduleAcc.serializedData()

        let moduleTransport = try CosmosPreflightTransport(
            height: 24_000_000,
            account: senderResp.serializedData(),
            recipient: moduleResp.serializedData(),
            feemarketStatus: 200,
            feemarketBody: #"{"prices":[{"denom":"uatom","amount":"0.005"}]}"#
        )
        let moduleProvider = ThorNodeSendPreflightProvider(
            node: ThorNodeSendClient(transport: moduleTransport),
            leaseProvider: { lease },
            network: .cosmosMainnet,
            runtime: runtime
        )
        let moduleCoordinator = SendPreflightCoordinator(runtime: runtime, provider: moduleProvider)
        do {
            _ = try await moduleCoordinator.prepareQuote(
                request: SendQuoteRequest(sender: sender, recipient: moduleRecipient, amount: .exact(100), denom: .uatom)
            )
            XCTFail("Expected module recipient rejection")
        } catch let error as SendError {
            XCTAssertEqual(error, .recipientIsModule)
        }

        // 4. Deposit (nil recipient) rejected immediately on Cosmos Hub
        do {
            _ = try await coordinator.prepareQuote(
                request: SendQuoteRequest(sender: sender, recipient: nil, amount: .exact(100), memo: "swap", denom: .uatom)
            )
            XCTFail("Expected deposit rejection on Cosmos Hub")
        } catch let error as SendError {
            XCTAssertEqual(error, .operationUnavailable)
        }
    }

    // MARK: - CosmosRestHistoryProvider (parsing, dedup, IBC ignore, pagination, 400 handling, hash lookup)

    func testCosmosRestHistoryProviderParsesSuccessFailedMemoFeeDedupAndIgnoresIBC() async throws {
        let hashSuccess = String(repeating: "A", count: 64)
        let hashFailed = String(repeating: "B", count: 64)
        let hashSelf = String(repeating: "C", count: 64)
        let hashIBC = String(repeating: "D", count: 64)

        let recvBody = """
        {
          "tx_responses": [
            {
              "height": "24000010",
              "txhash": "\(hashSelf.lowercased())",
              "code": 0,
              "timestamp": "2026-12-11T06:00:05.123456789Z",
              "tx": {
                "body": {
                  "messages": [{
                    "@type": "/cosmos.bank.v1beta1.MsgSend",
                    "from_address": "\(expectedAddress)",
                    "to_address": "\(expectedAddress)",
                    "amount": [{"denom": "uatom", "amount": "500000"}]
                  }],
                  "memo": "self-transfer"
                },
                "auth_info": {"fee": {"amount": [{"denom": "uatom", "amount": "5000"}]}}
              }
            },
            {
              "height": "24000008",
              "txhash": "\(hashIBC)",
              "code": 0,
              "timestamp": "2026-12-11T06:00:02Z",
              "tx": {
                "body": {
                  "messages": [{
                    "@type": "/cosmos.bank.v1beta1.MsgSend",
                    "from_address": "\(recipientAddress)",
                    "to_address": "\(expectedAddress)",
                    "amount": [{"denom": "ibc/27394FB092D2ECCD56123C74F36E4C1F926001CEADA9CA97EA622B25F41E5EB2", "amount": "999"}]
                  }]
                }
              }
            }
          ],
          "total": "2"
        }
        """

        let sentBody = """
        {
          "tx_responses": [
            {
              "height": "24000010",
              "txhash": "\(hashSelf)",
              "code": 0,
              "timestamp": "2026-12-11T06:00:05.123456789Z",
              "tx": {
                "body": {
                  "messages": [{
                    "@type": "/cosmos.bank.v1beta1.MsgSend",
                    "from_address": "\(expectedAddress)",
                    "to_address": "\(expectedAddress)",
                    "amount": [{"denom": "uatom", "amount": "500000"}]
                  }],
                  "memo": "self-transfer"
                },
                "auth_info": {"fee": {"amount": [{"denom": "uatom", "amount": "5000"}]}}
              }
            },
            {
              "height": "24000009",
              "txhash": "\(hashFailed)",
              "code": 5,
              "timestamp": "2026-12-11T06:00:03.5Z",
              "tx": {
                "body": {
                  "messages": [{
                    "@type": "/cosmos.bank.v1beta1.MsgSend",
                    "from_address": "\(expectedAddress)",
                    "to_address": "\(recipientAddress)",
                    "amount": [{"denom": "uatom", "amount": "123456"}]
                  }],
                  "memo": "failed-send"
                }
              }
            },
            {
              "height": "24000007",
              "txhash": "\(hashSuccess)",
              "code": 0,
              "timestamp": "2026-12-11T06:00:00Z",
              "tx": {
                "body": {
                  "messages": [
                    {"@type": "/cosmos.staking.v1beta1.MsgDelegate", "delegator_address": "\(expectedAddress)"},
                    {
                      "@type": "/cosmos.bank.v1beta1.MsgSend",
                      "from_address": "\(expectedAddress)",
                      "to_address": "\(recipientAddress)",
                      "amount": [{"denom": "uatom", "amount": "2000000"}]
                    }
                  ],
                  "memo": "hello"
                }
              }
            }
          ],
          "total": "3"
        }
        """

        let transport = ScriptedCosmosHistoryTransport { request in
            let components = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!
            let query = components.queryItems?.first(where: { $0.name == "query" })?.value ?? ""
            if query.contains("transfer.recipient") {
                return (200, recvBody)
            }
            return (200, sentBody)
        }
        let provider = CosmosRestHistoryProvider(
            baseURLs: [URL(string: "https://cosmos-rest.publicnode.com")!],
            requestTimeout: 10,
            clientId: nil,
            transport: transport
        )

        let page = try await provider.fetchActions(address: expectedAddress, limit: 50, nextPageToken: nil, transactionID: nil)
        XCTAssertNil(page.nextPageToken)
        XCTAssertEqual(page.rawCount, 5)
        // 3 unique MsgSend uatom txs (self deduped, IBC ignored cleanly)
        let txs = try page.actions.compactMap(TransactionSyncer.transaction)
        XCTAssertEqual(txs.map { $0.transactionId.hash }, [hashSelf, hashFailed, hashSuccess])

        // Verify self-transfer (nanosecond precision + fee + memo)
        XCTAssertEqual(txs[0].type, "send")
        XCTAssertEqual(txs[0].status, "success")
        XCTAssertEqual(txs[0].memo, "self-transfer")
        XCTAssertEqual(txs[0].fee, 5_000)
        XCTAssertEqual(txs[0].timestampNanoseconds, 1_796_968_805_123_456_789)
        XCTAssertEqual(txs[0].incoming, [CoinTransfer(address: expectedAddress, asset: "GAIA.ATOM", amount: 500_000)])
        XCTAssertEqual(txs[0].outgoing, [CoinTransfer(address: expectedAddress, asset: "GAIA.ATOM", amount: 500_000)])

        // Verify failed tx
        XCTAssertEqual(txs[1].type, "failed")
        XCTAssertEqual(txs[1].status, "failed")
        XCTAssertTrue(txs[1].isTerminal)
        XCTAssertEqual(txs[1].memo, "failed-send")
        XCTAssertEqual(txs[1].timestampNanoseconds, 1_796_968_803_500_000_000)

        // Verify success tx
        XCTAssertEqual(txs[2].type, "send")
        XCTAssertEqual(txs[2].status, "success")
        XCTAssertEqual(txs[2].memo, "hello")
        XCTAssertEqual(txs[2].timestampNanoseconds, 1_796_968_800_000_000_000)
        XCTAssertEqual(txs[2].incoming.first?.address, expectedAddress)
        XCTAssertEqual(txs[2].outgoing.first?.address, recipientAddress)
    }

    func testCosmosRestHistoryProviderIndependentDirectionPaginationAnd400Termination() async throws {
        let hash1 = String(repeating: "1", count: 64)
        let hash2 = String(repeating: "2", count: 64)
        let transport = ScriptedCosmosHistoryTransport { request in
            let components = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!
            let query = components.queryItems?.first(where: { $0.name == "query" })?.value ?? ""
            let page = components.queryItems?.first(where: { $0.name == "page" })?.value ?? "1"
            if query.contains("message.sender") {
                // Sender stream finishes on page 1 (empty)
                return (200, #"{"tx_responses":[],"total":"0"}"#)
            }
            if page == "1" {
                return (200, """
                {"tx_responses":[{"height":"100","txhash":"\(hash1)","code":0,"timestamp":"2026-12-11T06:00:02Z","tx":{"body":{"messages":[{"@type":"/cosmos.bank.v1beta1.MsgSend","from_address":"\(self.recipientAddress)","to_address":"\(self.expectedAddress)","amount":[{"denom":"uatom","amount":"10"}]}]}}}],"total":"2"}
                """)
            }
            if page == "2" {
                // Simulate CometBFT HTTP 400 out-of-range page on page > 1
                return (400, #"{"code":3,"message":"page should be within [1, 1]"}"#)
            }
            return (200, #"{"tx_responses":[],"total":"2"}"#)
        }

        let provider = CosmosRestHistoryProvider(
            baseURLs: [URL(string: "https://cosmos-rest.publicnode.com")!],
            requestTimeout: 10,
            clientId: nil,
            transport: transport
        )

        let page1 = try await provider.fetchActions(address: expectedAddress, limit: 1, nextPageToken: nil, transactionID: nil)
        XCTAssertEqual(page1.actions.count, 1)
        XCTAssertEqual(page1.nextPageToken, "r:2,s:0")

        // Page 2 MUST only query transfer.recipient (not message.sender) and terminate cleanly on HTTP 400
        let page2 = try await provider.fetchActions(address: expectedAddress, limit: 1, nextPageToken: page1.nextPageToken, transactionID: nil)
        XCTAssertTrue(page2.actions.isEmpty)
        XCTAssertNil(page2.nextPageToken)

        let requests = await transport.requests
        XCTAssertEqual(requests.count, 3)
        let thirdQuery = URLComponents(url: requests[2].url!, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "query" })?.value
        XCTAssertEqual(thirdQuery, "transfer.recipient='\(expectedAddress)'")
        _ = hash2
    }

    func testCosmosRestHistoryProviderHashLookupAndFailover() async throws {
        let txHash = String(repeating: "E", count: 64)
        let txID = try XCTUnwrap(TransactionID(hash: txHash))
        let transport = ScriptedCosmosHistoryTransport { request in
            if request.url?.host == "primary.cosmos.example" {
                return (503, #"{"error":"unavailable"}"#)
            }
            return (200, """
            {
              "tx_response": {
                "height": "24000100",
                "txhash": "\(txHash)",
                "code": 0,
                "timestamp": "2026-12-11T06:01:00Z",
                "tx": {
                  "body": {
                    "messages": [{
                      "@type": "/cosmos.bank.v1beta1.MsgSend",
                      "from_address": "\(self.expectedAddress)",
                      "to_address": "\(self.recipientAddress)",
                      "amount": [{"denom": "uatom", "amount": "777"}]
                    }],
                    "memo": "lookup-ok"
                  }
                }
              }
            }
            """)
        }
        let provider = CosmosRestHistoryProvider(
            baseURLs: [
                URL(string: "https://primary.cosmos.example")!,
                URL(string: "https://secondary.cosmos.example")!,
            ],
            requestTimeout: 10,
            clientId: nil,
            transport: transport
        )
        let page = try await provider.fetchActions(address: expectedAddress, limit: 10, nextPageToken: nil, transactionID: txID)
        XCTAssertEqual(page.actions.count, 1)
        let tx = try XCTUnwrap(TransactionSyncer.transaction(page.actions[0]))
        XCTAssertEqual(tx.transactionId, txID)
        XCTAssertEqual(tx.status, "success")
        XCTAssertEqual(tx.memo, "lookup-ok")
    }

    // MARK: - Probe & Balance Sync on Cosmos Hub (IBC balances, sdk_block, vesting account)

    func testCosmosProbeAndClientSyncBalancesWithIBCAndVestingAccount() async throws {
        let address = try Address(expectedAddress, network: .cosmosMainnet)
        let family = try EndpointFamilyDescriptor(
            id: "PublicNode",
            cosmosRestURL: URL(string: "https://cosmos-rest.publicnode.com")!,
            cometBftURL: URL(string: "https://cosmos-rpc.publicnode.com")!
        )

        // Probe accepts Cosmos SDK v0.50 sdk_block envelope
        let probeTransport = ScriptedCosmosHistoryTransport { request in
            let path = request.url?.path ?? ""
            if path.hasSuffix("/node_info") {
                return (200, #"{"default_node_info":{"network":"cosmoshub-4"}}"#)
            }
            if path.hasSuffix("/blocks/latest") {
                return (200, #"{"sdk_block":{"header":{"chain_id":"cosmoshub-4","height":"24000500"}}}"#)
            }
            if path.hasSuffix("/status") {
                return (200, #"{"result":{"node_info":{"network":"cosmoshub-4"},"sync_info":{"latest_block_height":"24000500","catching_up":false}}}"#)
            }
            return (404, "{}")
        }
        let probe = LiveNodeProbe(transport: probeTransport)
        let outcomes = await probe.probe(index: 0, family: family)
        XCTAssertEqual(outcomes.map(\.result), [
            .cosmosNodeInfo(.success(.init(chainId: "cosmoshub-4"))),
            .cosmosLatestBlock(.success(.init(chainId: "cosmoshub-4", latestHeight: 24_000_500))),
            .cometStatus(.success(.init(chainId: "cosmoshub-4", latestHeight: 24_000_500, catchingUp: false))),
        ])

        // Balance sync with IBC denom + uatom, plus ContinuousVestingAccount
        let lease = EndpointLease(
            family: family,
            verifiedChainId: "cosmoshub-4",
            cosmosReadHeight: 24_000_500,
            cometReferenceHeight: 24_000_500,
            poolGeneration: 1
        )
        let clientTransport = ScriptedCosmosHistoryTransport(heightHeader: "24000500") { request in
            let path = request.url?.path ?? ""
            if path.contains("/cosmos/auth/v1beta1/accounts/") {
                return (200, """
                {"account":{"@type":"/cosmos.vesting.v1beta1.ContinuousVestingAccount","base_vesting_account":{"base_account":{"address":"\(self.expectedAddress)","account_number":"42","sequence":"9"}}}}
                """)
            }
            if path.contains("/cosmos/bank/v1beta1/balances/") {
                return (200, """
                {"balances":[{"denom":"uatom","amount":"1500000"},{"denom":"ibc/27394FB092D2ECCD56123C74F36E4C1F926001CEADA9CA97EA622B25F41E5EB2","amount":"500000"}],"pagination":{"next_key":null,"total":"2"}}
                """)
            }
            return (404, "{}")
        }
        let client = LiveThorNodeClient(transport: clientTransport)
        let account = try await client.account(address: address, using: lease)
        XCTAssertEqual(account, AccountTransport(accountNumber: 42, sequence: 9))
        let balances = try await client.balances(address: address, using: lease)
        XCTAssertEqual(balances.count, 2)
        XCTAssertEqual(balances.first { $0.denom == .uatom }?.amountDecimal, "1500000")
    }

    func testKitFixtureOnCosmosMainnetWiresHistoryWithoutMidgardAndRejectsDeposits() async throws {
        let address = try Address(expectedAddress, network: .cosmosMainnet)
        let family = try EndpointFamilyDescriptor(
            id: "PublicNode",
            cosmosRestURL: URL(string: "https://cosmos-rest.publicnode.com")!,
            cometBftURL: URL(string: "https://cosmos-rpc.publicnode.com")!
        )
        let endpoints = try EndpointConfiguration(families: [family], midgardURLs: [])
        let txHash = String(repeating: "F", count: 64)
        let transport = CosmosKitFixtureTransport(address: expectedAddress, recipient: recipientAddress, txHash: txHash)
        let dbPath = FileManager.default.temporaryDirectory
            .appendingPathComponent("cosmos-kit-\(UUID().uuidString).sqlite").path

        let kit = try Kit.fixture(
            address: address,
            walletId: "cosmos-wallet-1",
            endpoints: endpoints,
            transport: transport,
            databasePath: dbPath,
            observedAt: Date(timeIntervalSince1970: 1_796_968_800)
        )
        XCTAssertEqual(kit.decimals, 6)
        XCTAssertEqual(kit.network, .cosmosMainnet)

        // Deposit quote is rejected on Cosmos Hub even before network access
        do {
            _ = try await kit.depositQuote(asset: .atom, denom: .uatom, amount: .exact(100), memo: "=:THOR.RUNE:thor1...")
            XCTFail("Expected depositQuote rejection on Cosmos Hub")
        } catch let error as SendError {
            XCTAssertEqual(error, .operationUnavailable)
        }

        // Start sync and wait for both balance sync AND Cosmos REST history sync (with midgardURLs: [])
        kit.start()
        defer { kit.stop() }
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if case .synced = kit.syncState, kit.transactionsSyncState == .synced {
                break
            }
            try await Task.sleep(nanoseconds: 25_000_000)
        }

        XCTAssertEqual(kit.nativeBalance, 2_500_000)
        XCTAssertEqual(kit.transactionsSyncState, .synced)
        let txs = kit.transactions()
        XCTAssertEqual(txs.count, 1)
        XCTAssertEqual(txs[0].transactionId.hash, txHash)
        XCTAssertEqual(txs[0].status, "success")
        XCTAssertEqual(txs[0].incoming.first?.asset, "GAIA.ATOM")
        let requestedPaths = await transport.paths
        XCTAssertFalse(requestedPaths.contains { $0.contains("/thorchain/") || $0.contains("/mayachain/") })
    }

    // MARK: - Security Audit Hardening Tests

    func testDirectSignCodecEnforcesExactCosmosFeeBounds() throws {
        let seed = try XCTUnwrap(Mnemonic.seed(mnemonic: goldenMnemonic.split(separator: " ").map(String.init)))
        let signer = try Signer.instance(seed: seed, network: .cosmosMainnet)
        let sender = try Address(expectedAddress, network: .cosmosMainnet)
        let recipient = try Address(recipientAddress, network: .cosmosMainnet)

        // Exact lower and upper bounds succeed
        for validFee: BigUInt in [SendRouteDecoders.cosmosMinFeeUatom, SendRouteDecoders.cosmosMaxFeeUatom] {
            let snapshot = try makeCosmosSnapshot(
                sender: sender.raw,
                recipient: recipient.raw,
                amount: 100,
                nativeFee: validFee,
                publicKey: signer.compressedPublicKey
            )
            let quote = try makeCosmosQuote(
                sender: sender,
                recipient: recipient,
                amount: 100,
                nativeFee: validFee,
                snapshot: snapshot
            )
            let payload = try DirectSignCodec.makeSignPayload(
                snapshot: snapshot,
                quote: PreparedQuote(quote: quote, snapshot: snapshot),
                publicKey: signer.compressedPublicKey,
                sequence: 1
            )
            let authInfo = try Cosmos_Tx_V1beta1_AuthInfo(serializedBytes: payload.authInfoBytes)
            XCTAssertEqual(authInfo.fee.amount.first?.amount, String(validFee))
        }

        // Just below lower bound (1_499) and just above upper bound (500_001) fail closed
        for invalidFee: BigUInt in [SendRouteDecoders.cosmosMinFeeUatom - 1, SendRouteDecoders.cosmosMaxFeeUatom + 1] {
            let snapshot = try makeCosmosSnapshot(
                sender: sender.raw,
                recipient: recipient.raw,
                amount: 100,
                nativeFee: invalidFee,
                publicKey: signer.compressedPublicKey
            )
            let quote = try makeCosmosQuote(
                sender: sender,
                recipient: recipient,
                amount: 100,
                nativeFee: invalidFee,
                snapshot: snapshot
            )
            XCTAssertThrowsError(try DirectSignCodec.makeSignPayload(
                snapshot: snapshot,
                quote: PreparedQuote(quote: quote, snapshot: snapshot),
                publicKey: signer.compressedPublicKey,
                sequence: 1
            )) { error in
                XCTAssertEqual(error as? SendError, .operationUnavailable)
            }
        }
    }

    func testCosmosAccountClientStrictTypeAllowlistAndCanonicalUInt64() async throws {
        func fetch(_ body: String) async throws -> SendAccountInfo {
            let transport = ScriptedCosmosHistoryTransport { _ in (200, body) }
            let client = CosmosAccountClient(baseURL: URL(string: "https://cosmos-rest.example")!, transport: transport)
            return try await client.fetchAccount(address: expectedAddress)
        }

        // Allowed: BaseAccount, BaseVestingAccount, and the 4 concrete vesting types
        let base = try await fetch(#"{"account":{"@type":"/cosmos.auth.v1beta1.BaseAccount","address":"\#(expectedAddress)","account_number":"0","sequence":"0"}}"#)
        XCTAssertEqual(base, SendAccountInfo(accountNumber: 0, sequence: 0))

        let baseVesting = try await fetch(#"{"account":{"@type":"/cosmos.vesting.v1beta1.BaseVestingAccount","base_account":{"address":"\#(expectedAddress)","account_number":"12","sequence":"34"}}}"#)
        XCTAssertEqual(baseVesting, SendAccountInfo(accountNumber: 12, sequence: 34))

        for type in [
            "/cosmos.vesting.v1beta1.ContinuousVestingAccount",
            "/cosmos.vesting.v1beta1.DelayedVestingAccount",
            "/cosmos.vesting.v1beta1.PeriodicVestingAccount",
            "/cosmos.vesting.v1beta1.PermanentLockedAccount",
        ] {
            let info = try await fetch(#"{"account":{"@type":"\#(type)","base_vesting_account":{"base_account":{"address":"\#(expectedAddress)","account_number":"99","sequence":"5"}}}}"#)
            XCTAssertEqual(info, SendAccountInfo(accountNumber: 99, sequence: 5), type)
        }

        // Rejected: ModuleAccount, InterchainAccount, EthAccount, missing/empty/whitespace @type, wrong nesting, non-canonical numbers
        let rejected = [
            #"{"account":{"@type":"/cosmos.auth.v1beta1.ModuleAccount","base_account":{"address":"\#(expectedAddress)","account_number":"1","sequence":"1"}}}"#,
            #"{"account":{"@type":"/ibc.applications.interchain_accounts.v1.InterchainAccount","base_account":{"address":"\#(expectedAddress)","account_number":"1","sequence":"1"}}}"#,
            #"{"account":{"@type":"/ethermint.types.v1.EthAccount","base_account":{"address":"\#(expectedAddress)","account_number":"1","sequence":"1"}}}"#,
            #"{"account":{"address":"\#(expectedAddress)","account_number":"1","sequence":"1"}}"#,
            #"{"account":{"@type":"","address":"\#(expectedAddress)","account_number":"1","sequence":"1"}}"#,
            #"{"account":{"@type":" ","address":"\#(expectedAddress)","account_number":"1","sequence":"1"}}"#,
            #"{"account":{"@type":"/cosmos.vesting.v1beta1.BaseVestingAccount","base_vesting_account":{"base_account":{"address":"\#(expectedAddress)","account_number":"1","sequence":"1"}}}}"#,
            #"{"account":{"@type":"/cosmos.vesting.v1beta1.DelayedVestingAccount","base_account":{"address":"\#(expectedAddress)","account_number":"1","sequence":"1"}}}"#,
            #"{"account":{"@type":"/cosmos.auth.v1beta1.BaseAccount","address":"\#(expectedAddress)","account_number":"+1","sequence":"1"}}"#,
            #"{"account":{"@type":"/cosmos.auth.v1beta1.BaseAccount","address":"\#(expectedAddress)","account_number":"0001","sequence":"1"}}"#,
            #"{"account":{"@type":"/cosmos.auth.v1beta1.BaseAccount","address":"\#(expectedAddress)","account_number":"1","sequence":"-1"}}"#,
            #"{"account":{"@type":"/cosmos.auth.v1beta1.BaseAccount","address":"\#(expectedAddress)","account_number":"1","sequence":" 1"}}"#,
        ]
        for body in rejected {
            do {
                _ = try await fetch(body)
                XCTFail("Expected accountUnavailable for \(body)")
            } catch let error as SendError {
                XCTAssertEqual(error, .accountUnavailable, body)
            }
        }
    }

    func testLiveThorNodeClientRequiresCosmosAddressAndExactVestingSchema() async throws {
        let address = try Address(expectedAddress, network: .cosmosMainnet)
        let family = try EndpointFamilyDescriptor(
            id: "PublicNode",
            cosmosRestURL: URL(string: "https://cosmos-rest.publicnode.com")!,
            cometBftURL: URL(string: "https://cosmos-rpc.publicnode.com")!
        )
        let lease = EndpointLease(
            family: family,
            verifiedChainId: "cosmoshub-4",
            cosmosReadHeight: 24_000_500,
            cometReferenceHeight: 24_000_500,
            poolGeneration: 1
        )

        func query(_ body: String) async throws -> AccountTransport? {
            let transport = ScriptedCosmosHistoryTransport(heightHeader: "24000500") { _ in (200, body) }
            return try await LiveThorNodeClient(transport: transport).account(address: address, using: lease)
        }

        // BaseVestingAccount accepts direct base_account with matching address
        let baseVesting = try await query(#"{"account":{"@type":"/cosmos.vesting.v1beta1.BaseVestingAccount","base_account":{"address":"\#(expectedAddress)","account_number":"11","sequence":"2"}}}"#)
        XCTAssertEqual(baseVesting, AccountTransport(accountNumber: 11, sequence: 2))

        // BaseAccount with missing or mismatched address must fail with .invalidAccount
        for badAddrBody in [
            #"{"account":{"@type":"/cosmos.auth.v1beta1.BaseAccount","account_number":"11","sequence":"2"}}"#,
            #"{"account":{"@type":"/cosmos.auth.v1beta1.BaseAccount","address":"\#(recipientAddress)","account_number":"11","sequence":"2"}}"#,
            #"{"account":{"@type":"/cosmos.vesting.v1beta1.BaseVestingAccount","base_account":{"account_number":"11","sequence":"2"}}}"#,
            #"{"account":{"@type":"/cosmos.vesting.v1beta1.BaseVestingAccount","base_account":{"address":"\#(recipientAddress)","account_number":"11","sequence":"2"}}}"#,
            #"{"account":{"@type":"/cosmos.vesting.v1beta1.ContinuousVestingAccount","base_vesting_account":{"base_account":{"account_number":"11","sequence":"2"}}}}"#,
            #"{"account":{"@type":"/cosmos.vesting.v1beta1.ContinuousVestingAccount","base_vesting_account":{"base_account":{"address":"\#(recipientAddress)","account_number":"11","sequence":"2"}}}}"#,
        ] {
            do {
                _ = try await query(badAddrBody)
                XCTFail("Expected invalidAccount for \(badAddrBody)")
            } catch let error as ThorNodeReadError {
                XCTAssertEqual(error, .invalidAccount, badAddrBody)
            }
        }

        // Wrong vesting schema (BaseVestingAccount with base_vesting_account, or derived vesting with direct base_account) must fail
        for wrongSchemaBody in [
            #"{"account":{"@type":"/cosmos.vesting.v1beta1.BaseVestingAccount","base_vesting_account":{"base_account":{"address":"\#(expectedAddress)","account_number":"11","sequence":"2"}}}}"#,
            #"{"account":{"@type":"/cosmos.vesting.v1beta1.ContinuousVestingAccount","base_account":{"address":"\#(expectedAddress)","account_number":"11","sequence":"2"}}}"#,
            #"{"account":{"@type":"/cosmos.vesting.v1beta1.DelayedVestingAccount","base_account":{"address":"\#(expectedAddress)","account_number":"11","sequence":"2"}}}"#,
            #"{"account":{"@type":"/cosmos.vesting.v1beta1.PeriodicVestingAccount","base_account":{"address":"\#(expectedAddress)","account_number":"11","sequence":"2"}}}"#,
            #"{"account":{"@type":"/cosmos.vesting.v1beta1.PermanentLockedAccount","base_account":{"address":"\#(expectedAddress)","account_number":"11","sequence":"2"}}}"#,
        ] {
            do {
                _ = try await query(wrongSchemaBody)
                XCTFail("Expected malformedResponse for \(wrongSchemaBody)")
            } catch let error as ThorNodeReadError {
                XCTAssertEqual(error, .malformedResponse(operation: .account), wrongSchemaBody)
            }
        }
    }

    func testCosmosRestHistoryProviderHardening429FailoverQueryInjectionEpochZeroAndEmptyTxFallback() async throws {
        let txHash = String(repeating: "A", count: 64)
        let txID = try XCTUnwrap(TransactionID(hash: txHash))

        // 1. HTTP 429 fails over to secondary in BOTH direction search and hash lookup
        let rateLimitedTransport = ScriptedCosmosHistoryTransport { request in
            if request.url?.host == "primary.cosmos.example" {
                return (429, #"{"error":"rate limited"}"#)
            }
            if request.url?.path.hasSuffix("/\(txHash)") == true {
                return (200, """
                {
                  "tx": {
                    "body": {
                      "messages": [{
                        "@type": "/cosmos.bank.v1beta1.MsgSend",
                        "from_address": "\(self.expectedAddress)",
                        "to_address": "\(self.recipientAddress)",
                        "amount": [{"denom": "uatom", "amount": "900"}]
                      }],
                      "memo": "from-fallback-tx"
                    },
                    "auth_info": {"fee": {"amount": [{"denom": "uatom", "amount": "4200"}]}}
                  },
                  "tx_response": {
                    "height": "24000200",
                    "txhash": "\(txHash)",
                    "code": 0,
                    "timestamp": "2026-12-11T06:02:00Z",
                    "tx": {}
                  }
                }
                """)
            }
            return (200, """
            {
              "txs": [{
                "body": {
                  "messages": [{
                    "@type": "/cosmos.bank.v1beta1.MsgSend",
                    "from_address": "\(self.expectedAddress)",
                    "to_address": "\(self.recipientAddress)",
                    "amount": [{"denom": "uatom", "amount": "900"}]
                  }],
                  "memo": "from-parallel-txs"
                },
                "auth_info": {"fee": {"amount": [{"denom": "uatom", "amount": "4200"}]}}
              }],
              "tx_responses": [{
                "height": "24000200",
                "txhash": "\(txHash)",
                "code": 0,
                "timestamp": "2026-12-11T06:02:00Z",
                "tx": {}
              }],
              "total": "1"
            }
            """)
        }
        let failoverProvider = CosmosRestHistoryProvider(
            baseURLs: [
                URL(string: "https://primary.cosmos.example")!,
                URL(string: "https://secondary.cosmos.example")!,
            ],
            requestTimeout: 10,
            clientId: nil,
            transport: rateLimitedTransport
        )

        // Direction query: 429 on primary -> secondary succeeds AND empty tx: {} falls back to parallel txs[0]
        let dirPage = try await failoverProvider.fetchActions(address: expectedAddress, limit: 10, nextPageToken: nil, transactionID: nil)
        XCTAssertEqual(dirPage.actions.count, 1)
        let dirTx = try XCTUnwrap(TransactionSyncer.transaction(dirPage.actions[0]))
        XCTAssertEqual(dirTx.memo, "from-parallel-txs")
        XCTAssertEqual(dirTx.fee, 4_200)

        // Hash lookup: 429 on primary -> secondary succeeds AND empty tx: {} falls back to envelope.tx
        let hashPage = try await failoverProvider.fetchActions(address: expectedAddress, limit: 10, nextPageToken: nil, transactionID: txID)
        XCTAssertEqual(hashPage.actions.count, 1)
        let hashTx = try XCTUnwrap(TransactionSyncer.transaction(hashPage.actions[0]))
        XCTAssertEqual(hashTx.memo, "from-fallback-tx")
        XCTAssertEqual(hashTx.fee, 4_200)

        // 2. Tendermint query injection / non-canonical addresses rejected without touching transport
        let noCallTransport = ScriptedCosmosHistoryTransport { _ in
            XCTFail("Transport should not be invoked for invalid address")
            return (500, "{}")
        }
        let strictProvider = CosmosRestHistoryProvider(
            baseURLs: [URL(string: "https://cosmos-rest.example")!],
            requestTimeout: 10,
            clientId: nil,
            transport: noCallTransport
        )
        for badAddress in [
            "\(expectedAddress)' OR tx.height>0 AND '1'='1",
            expectedAddress.uppercased(),
            " \(expectedAddress) ",
            "cosmos1invalidchecksum00000000000000000000",
            "",
        ] {
            do {
                _ = try await strictProvider.fetchActions(address: badAddress, limit: 10, nextPageToken: nil, transactionID: nil)
                XCTFail("Expected invalidResponse for bad address: \(badAddress)")
            } catch let error as MidgardProviderError {
                XCTAssertEqual(error, .invalidResponse, badAddress)
            }
        }
        let noCalls = await noCallTransport.requests
        XCTAssertTrue(noCalls.isEmpty)

        // 3. Epoch zero and negative timestamps rejected
        for invalidTs in [
            "1970-01-01T00:00:00Z",
            "1970-01-01T00:00:00.500Z",
            "1969-12-31T23:59:59Z",
            "1970-01-01T01:00:00+01:00",
        ] {
            XCTAssertThrowsError(try CosmosRestHistoryProvider.parseTimestampNanoseconds(invalidTs), invalidTs) { error in
                XCTAssertEqual(error as? MidgardProviderError, .invalidResponse)
            }
        }
        XCTAssertEqual(try CosmosRestHistoryProvider.parseTimestampNanoseconds("1970-01-01T00:00:01Z"), 1_000_000_000)
    }

    func testMultisigRecipientAllowedWhileSenderRequiresSecp256k1AndModuleStillRejected() async throws {
        let sender = try Address(expectedAddress, network: .cosmosMainnet)
        let recipient = try Address(recipientAddress, network: .cosmosMainnet)
        let moduleRecipient = try Address("cosmos17xpfvakm2amg962yls6f84z3kell8c5lserqta", network: .cosmosMainnet)

        // Build a BaseAccount carrying /cosmos.crypto.multisig.LegacyAminoPubKey
        var multisigAccount = Cosmos_Auth_V1beta1_BaseAccount()
        multisigAccount.address = recipient.raw
        multisigAccount.accountNumber = 777
        multisigAccount.sequence = 3
        multisigAccount.pubKey.typeURL = "/cosmos.crypto.multisig.LegacyAminoPubKey"
        multisigAccount.pubKey.value = Data([0x08, 0x02, 0x12, 0x04, 0xAA, 0xBB, 0xCC, 0xDD])
        var multisigResp = Cosmos_Auth_V1beta1_QueryAccountResponse()
        multisigResp.account.typeURL = "/cosmos.auth.v1beta1.BaseAccount"
        multisigResp.account.value = try multisigAccount.serializedData()
        let multisigData = try multisigResp.serializedData()

        // 1. Direct codec: sender mode (default requireSecp256k1PublicKey: true) rejects multisig
        XCTAssertThrowsError(try CosmosQueryCodec.decodeAccountPayload(multisigData)) { error in
            XCTAssertEqual(error as? SendError, .accountUnavailable)
        }
        // Recipient mode (requireSecp256k1PublicKey: false) decodes multisig BaseAccount cleanly
        let decodedRecipient = try XCTUnwrap(CosmosQueryCodec.decodeAccountPayload(multisigData, requireSecp256k1PublicKey: false))
        XCTAssertEqual(decodedRecipient.typeURL, "/cosmos.auth.v1beta1.BaseAccount")
        XCTAssertEqual(decodedRecipient.address, recipient.raw)
        XCTAssertEqual(decodedRecipient.publicKeyTypeURL, "/cosmos.crypto.multisig.LegacyAminoPubKey")
        XCTAssertEqual(decodedRecipient.publicKeyData, Data([0x08, 0x02, 0x12, 0x04, 0xAA, 0xBB, 0xCC, 0xDD]))

        // 2. Full preflight: multisig recipient classifies as .user and succeeds
        let family = try EndpointFamilyDescriptor(
            id: "PublicNode",
            cosmosRestURL: URL(string: "https://cosmos-rest.publicnode.com")!,
            cometBftURL: URL(string: "https://cosmos-rpc.publicnode.com")!
        )
        let lease = EndpointLease(
            family: family,
            verifiedChainId: "cosmoshub-4",
            cosmosReadHeight: 24_000_000,
            cometReferenceHeight: 24_000_000,
            poolGeneration: 1
        )
        var senderAccount = Cosmos_Auth_V1beta1_BaseAccount()
        senderAccount.address = sender.raw
        senderAccount.accountNumber = 123
        senderAccount.sequence = 7
        var senderResp = Cosmos_Auth_V1beta1_QueryAccountResponse()
        senderResp.account.typeURL = "/cosmos.auth.v1beta1.BaseAccount"
        senderResp.account.value = try senderAccount.serializedData()
        let senderData = try senderResp.serializedData()

        let runtime = TransactionSender(address: sender)
        await runtime.activate(generation: 1)

        let multisigRecipientTransport = CosmosPreflightTransport(
            height: 24_000_000,
            account: senderData,
            recipient: multisigData,
            feemarketStatus: 200,
            feemarketBody: #"{"prices":[{"denom":"uatom","amount":"0.01"}]}"#
        )
        let coordinator = SendPreflightCoordinator(
            runtime: runtime,
            provider: ThorNodeSendPreflightProvider(
                node: ThorNodeSendClient(transport: multisigRecipientTransport),
                leaseProvider: { lease },
                network: .cosmosMainnet,
                runtime: runtime
            )
        )
        let prepared = try await coordinator.prepareQuote(
            request: SendQuoteRequest(sender: sender, recipient: recipient, amount: .exact(500_000), denom: .uatom)
        )
        XCTAssertEqual(prepared.snapshot.recipientClassification, .user)
        XCTAssertEqual(prepared.snapshot.recipient, recipient.raw)

        // 3. Full preflight: sender account with multisig pubkey MUST still fail with .accountUnavailable
        var multisigSender = Cosmos_Auth_V1beta1_BaseAccount()
        multisigSender.address = sender.raw
        multisigSender.accountNumber = 123
        multisigSender.sequence = 7
        multisigSender.pubKey.typeURL = "/cosmos.crypto.multisig.LegacyAminoPubKey"
        multisigSender.pubKey.value = Data([0x08, 0x02])
        var multisigSenderResp = Cosmos_Auth_V1beta1_QueryAccountResponse()
        multisigSenderResp.account.typeURL = "/cosmos.auth.v1beta1.BaseAccount"
        multisigSenderResp.account.value = try multisigSender.serializedData()

        let multisigSenderTransport = try CosmosPreflightTransport(
            height: 24_000_000,
            account: multisigSenderResp.serializedData(),
            recipient: multisigData,
            feemarketStatus: 200,
            feemarketBody: #"{"prices":[{"denom":"uatom","amount":"0.01"}]}"#
        )
        let multisigSenderCoordinator = SendPreflightCoordinator(
            runtime: runtime,
            provider: ThorNodeSendPreflightProvider(
                node: ThorNodeSendClient(transport: multisigSenderTransport),
                leaseProvider: { lease },
                network: .cosmosMainnet,
                runtime: runtime
            )
        )
        do {
            _ = try await multisigSenderCoordinator.prepareQuote(
                request: SendQuoteRequest(sender: sender, recipient: recipient, amount: .exact(500_000), denom: .uatom)
            )
            XCTFail("Expected multisig sender account rejection")
        } catch let error as SendError {
            XCTAssertEqual(error, .accountUnavailable)
        }

        // 4. Full preflight: ModuleAccount recipient (even with requireSecp256k1PublicKey: false) is still rejected
        var moduleBase = Cosmos_Auth_V1beta1_BaseAccount()
        moduleBase.address = moduleRecipient.raw
        var moduleAcc = Cosmos_Auth_V1beta1_ModuleAccount()
        moduleAcc.baseAccount = moduleBase
        moduleAcc.name = "fee_collector"
        var moduleResp = Cosmos_Auth_V1beta1_QueryAccountResponse()
        moduleResp.account.typeURL = "/cosmos.auth.v1beta1.ModuleAccount"
        moduleResp.account.value = try moduleAcc.serializedData()
        let moduleData = try moduleResp.serializedData()

        let decodedModule = try XCTUnwrap(CosmosQueryCodec.decodeAccountPayload(moduleData, requireSecp256k1PublicKey: false))
        XCTAssertEqual(decodedModule.typeURL, "/cosmos.auth.v1beta1.ModuleAccount")

        let moduleTransport = CosmosPreflightTransport(
            height: 24_000_000,
            account: senderData,
            recipient: moduleData,
            feemarketStatus: 200,
            feemarketBody: #"{"prices":[{"denom":"uatom","amount":"0.01"}]}"#
        )
        let moduleCoordinator = SendPreflightCoordinator(
            runtime: runtime,
            provider: ThorNodeSendPreflightProvider(
                node: ThorNodeSendClient(transport: moduleTransport),
                leaseProvider: { lease },
                network: .cosmosMainnet,
                runtime: runtime
            )
        )
        do {
            _ = try await moduleCoordinator.prepareQuote(
                request: SendQuoteRequest(sender: sender, recipient: moduleRecipient, amount: .exact(100), denom: .uatom)
            )
            XCTFail("Expected module recipient rejection")
        } catch let error as SendError {
            XCTAssertEqual(error, .recipientIsModule)
        }
    }

    func testCosmosRejectsNonUatomDenomsAtKitPreflightDirectSignAndLocalHistory() async throws {
        let seed = try XCTUnwrap(Mnemonic.seed(mnemonic: goldenMnemonic.split(separator: " ").map(String.init)))
        let signer = try Signer.instance(seed: seed, network: .cosmosMainnet)
        let sender = try Address(expectedAddress, network: .cosmosMainnet)
        let recipient = try Address(recipientAddress, network: .cosmosMainnet)
        let ibcDenom = try Denom(rawValue: "ibc/27394FB092D2ECCD56123C74F36E4C1F926001CEADA9CA97EA622B25F41E5EB2")
        let nonUatomDenoms = [ibcDenom, Denom.rune, Denom.cacao]

        // 1. Kit.quote rejects IBC / non-uatom denoms immediately without touching transport
        let family = try EndpointFamilyDescriptor(
            id: "PublicNode",
            cosmosRestURL: URL(string: "https://cosmos-rest.publicnode.com")!,
            cometBftURL: URL(string: "https://cosmos-rpc.publicnode.com")!
        )
        let endpoints = try EndpointConfiguration(families: [family], midgardURLs: [])
        let kitTransport = CosmosKitFixtureTransport(address: expectedAddress, recipient: recipientAddress, txHash: String(repeating: "A", count: 64))
        let dbPath = FileManager.default.temporaryDirectory
            .appendingPathComponent("cosmos-denom-kit-\(UUID().uuidString).sqlite").path
        let kit = try Kit.fixture(
            address: sender,
            walletId: "cosmos-denom-test",
            endpoints: endpoints,
            transport: kitTransport,
            databasePath: dbPath,
            observedAt: Date(timeIntervalSince1970: 1_796_968_800)
        )

        for badDenom in nonUatomDenoms {
            do {
                _ = try await kit.quote(to: recipient, amount: .exact(100), denom: badDenom)
                XCTFail("Expected Kit.quote rejection for \(badDenom.rawValue)")
            } catch let error as SendError {
                XCTAssertEqual(error, .operationUnavailable, badDenom.rawValue)
            }
        }
        let kitPaths = await kitTransport.paths
        XCTAssertTrue(kitPaths.isEmpty)

        // 2. SendPreflightCoordinator.prepareQuote rejects IBC / non-uatom denoms
        let lease = EndpointLease(
            family: family,
            verifiedChainId: "cosmoshub-4",
            cosmosReadHeight: 24_000_000,
            cometReferenceHeight: 24_000_000,
            poolGeneration: 1
        )
        let runtime = TransactionSender(address: sender)
        await runtime.activate(generation: 1)
        let preflightTransport = CosmosPreflightTransport(
            height: 24_000_000,
            account: Data(),
            recipient: Data(),
            feemarketStatus: 200,
            feemarketBody: "{}"
        )
        let coordinator = SendPreflightCoordinator(
            runtime: runtime,
            provider: ThorNodeSendPreflightProvider(
                node: ThorNodeSendClient(transport: preflightTransport),
                leaseProvider: { lease },
                network: .cosmosMainnet,
                runtime: runtime
            )
        )
        for badDenom in nonUatomDenoms {
            do {
                _ = try await coordinator.prepareQuote(
                    request: SendQuoteRequest(sender: sender, recipient: recipient, amount: .exact(100), denom: badDenom)
                )
                XCTFail("Expected SendPreflightCoordinator rejection for \(badDenom.rawValue)")
            } catch let error as SendError {
                XCTAssertEqual(error, .operationUnavailable, badDenom.rawValue)
            }
        }
        let preflightCalls = await preflightTransport.requests
        XCTAssertTrue(preflightCalls.isEmpty)

        // 3. DirectSignCodec.makeSignPayload rejects IBC / non-uatom denoms on Cosmos
        for badDenom in nonUatomDenoms {
            let badSnapshot = try makeCosmosSnapshot(
                sender: sender.raw,
                recipient: recipient.raw,
                amount: 100,
                nativeFee: 5_000,
                denom: badDenom,
                publicKey: signer.compressedPublicKey
            )
            let badQuote = try makeCosmosQuote(
                sender: sender,
                recipient: recipient,
                amount: 100,
                nativeFee: 5_000,
                snapshot: badSnapshot
            )
            XCTAssertThrowsError(try DirectSignCodec.makeSignPayload(
                snapshot: badSnapshot,
                quote: PreparedQuote(quote: badQuote, snapshot: badSnapshot),
                publicKey: signer.compressedPublicKey,
                sequence: 1
            ), badDenom.rawValue) { error in
                XCTAssertEqual(error as? SendError, .operationUnavailable, badDenom.rawValue)
            }
        }

        // 4. TransactionManager.localTransaction never falls back to GAIA.ATOM for IBC denoms
        let txID = try XCTUnwrap(TransactionID(hash: String(repeating: "C", count: 64)))
        let now = Date(timeIntervalSince1970: 1_796_968_800)
        let ibcRecord = SendJournalRecord(
            persistenceNamespace: "cosmos-test",
            transactionID: txID,
            signedTxRaw: Data([0x01]),
            sender: sender.raw,
            recipient: recipient.raw,
            amount: SendMagnitude(100).data,
            denom: ibcDenom,
            quotedNativeFee: SendMagnitude(5_000).data,
            memo: nil,
            accountNumber: 1,
            sequence: 1,
            providerFamilyID: "PublicNode",
            quoteHeight: 24_000_000,
            state: .broadcasting,
            broadcastGeneration: 1,
            retryBlockedReason: nil,
            checkTxCode: nil,
            codespace: nil,
            sanitizedLog: nil,
            createdAt: now,
            updatedAt: now
        )
        XCTAssertNil(TransactionManager.localTransaction(ibcRecord, chain: .cosmos))

        let atomRecord = SendJournalRecord(
            persistenceNamespace: "cosmos-test",
            transactionID: txID,
            signedTxRaw: Data([0x01]),
            sender: sender.raw,
            recipient: recipient.raw,
            amount: SendMagnitude(100).data,
            denom: .uatom,
            quotedNativeFee: SendMagnitude(5_000).data,
            memo: nil,
            accountNumber: 1,
            sequence: 1,
            providerFamilyID: "PublicNode",
            quoteHeight: 24_000_000,
            state: .broadcasting,
            broadcastGeneration: 1,
            retryBlockedReason: nil,
            checkTxCode: nil,
            codespace: nil,
            sanitizedLog: nil,
            createdAt: now,
            updatedAt: now
        )
        let atomTx = try XCTUnwrap(TransactionManager.localTransaction(atomRecord, chain: .cosmos))
        XCTAssertEqual(atomTx.incoming.first?.asset, "GAIA.ATOM")
        XCTAssertEqual(atomTx.outgoing.first?.asset, "GAIA.ATOM")
    }

    func testCosmosRestHistoryProviderStrict400OutOfRangeCheck() async throws {
        // 1. Explicit CometBFT/Cosmos out-of-range 400 on page > 1 -> treated as exhausted
        for outOfRangeBody in [
            #"{"code":3,"message":"page should be within [1, 2] range"}"#,
            #"{"code":3,"message":"requested page is Out Of Range"}"#,
            #"{"code":3,"message":"page exceeds maximum"}"#,
            #"{"code":3,"message":"invalid page number"}"#,
            #"{"code":3,"message":"page is greater than total pages"}"#,
        ] {
            let transport = ScriptedCosmosHistoryTransport { _ in (400, outOfRangeBody) }
            let provider = CosmosRestHistoryProvider(
                baseURLs: [URL(string: "https://cosmos-rest.publicnode.com")!],
                requestTimeout: 10,
                clientId: nil,
                transport: transport
            )
            let page = try await provider.fetchActions(address: expectedAddress, limit: 10, nextPageToken: "r:2,s:0", transactionID: nil)
            XCTAssertTrue(page.actions.isEmpty, outOfRangeBody)
            XCTAssertNil(page.nextPageToken, outOfRangeBody)
        }

        // 2. Generic/unrelated HTTP 400 on page > 1 -> MUST throw .clientStatus(400) so cursor is preserved
        for generic400Body in [
            #"{"code":3,"message":"bad request"}"#,
            #"{"error":"invalid query parameter"}"#,
            "",
        ] {
            let transport = ScriptedCosmosHistoryTransport { _ in (400, generic400Body) }
            let provider = CosmosRestHistoryProvider(
                baseURLs: [URL(string: "https://cosmos-rest.publicnode.com")!],
                requestTimeout: 10,
                clientId: nil,
                transport: transport
            )
            do {
                _ = try await provider.fetchActions(address: expectedAddress, limit: 10, nextPageToken: "r:2,s:0", transactionID: nil)
                XCTFail("Expected clientStatus(400) for generic 400 body: \(generic400Body)")
            } catch let error as MidgardProviderError {
                XCTAssertEqual(error, .clientStatus(400), generic400Body)
            }
        }

        // 3. Even an out-of-range body on page == 1 MUST throw .clientStatus(400)
        let page1Transport = ScriptedCosmosHistoryTransport { _ in
            (400, #"{"code":3,"message":"page should be within [1, 2] range"}"#)
        }
        let page1Provider = CosmosRestHistoryProvider(
            baseURLs: [URL(string: "https://cosmos-rest.publicnode.com")!],
            requestTimeout: 10,
            clientId: nil,
            transport: page1Transport
        )
        do {
            _ = try await page1Provider.fetchActions(address: expectedAddress, limit: 10, nextPageToken: nil, transactionID: nil)
            XCTFail("Expected clientStatus(400) on page 1")
        } catch let error as MidgardProviderError {
            XCTAssertEqual(error, .clientStatus(400))
        }
    }

    // MARK: - Helpers

    private func makeCosmosSnapshot(
        chainID: String = "cosmoshub-4",
        sender: String,
        recipient: String,
        amount: BigUInt,
        nativeFee: BigUInt,
        denom: Denom = .uatom,
        publicKey: Data
    ) throws -> SendSnapshot {
        try SendSnapshot(
            familyID: "PublicNode",
            chainID: chainID,
            height: 24_000_000,
            sender: sender,
            recipient: recipient,
            accountNumber: 98765,
            sequence: 1,
            amount: amount,
            nativeFee: nativeFee,
            denom: denom,
            mimir: MimirSnapshot(haltChainGlobal: -1, nodePauseChainGlobal: -1, haltNativeChain: -1, solvencyHaltNativeChain: -1),
            memoMaximumBytes: 256,
            policyRevision: "cosmoshub-4-module-addresses-v1",
            accountPublicKey: "/cosmos.crypto.secp256k1.PubKey",
            accountPublicKeyData: publicKey,
            manifestRevision: "cosmos-manifest-v1"
        )
    }

    private func makeCosmosQuote(
        sender: Address,
        recipient: Address,
        amount: BigUInt,
        nativeFee: BigUInt,
        memo: String? = nil,
        snapshot: SendSnapshot
    ) throws -> SendQuote {
        try QuoteStore(clock: TestSendClock()).issue(
            sender: sender,
            recipient: recipient,
            amountMagnitude: SendMagnitude(amount).data,
            nativeFeeMagnitude: SendMagnitude(nativeFee).data,
            totalDebitMagnitude: SendMagnitude(amount + nativeFee).data,
            memo: memo,
            acceptedHeight: snapshot.height,
            generation: 1,
            accountNumber: snapshot.accountNumber,
            sequence: snapshot.sequence,
            providerFamilyID: snapshot.familyID,
            preflightContext: snapshot
        )
    }
}

private actor CosmosPreflightTransport: ISendTransport {
    let height: Int64
    let account: Data
    let recipient: Data
    let feemarketStatus: Int
    let feemarketBody: String
    private(set) var routes = [String]()
    private(set) var requests = [URLRequest]()

    init(height: Int64, account: Data, recipient: Data, feemarketStatus: Int, feemarketBody: String) {
        self.height = height
        self.account = account
        self.recipient = recipient
        self.feemarketStatus = feemarketStatus
        self.feemarketBody = feemarketBody
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let components = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!
        let abciPath = components.queryItems?.first(where: { $0.name == "path" })?.value?.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        let routeName: String
        let status: Int
        let body: Data
        requests.append(request)
        if abciPath == "/cosmos.auth.v1beta1.Query/Account" {
            let isRecipient = routes.contains("account")
            routeName = isRecipient ? "recipient-account" : "account"
            status = 200
            let payload = isRecipient ? recipient : account
            let encoded = payload.base64EncodedString()
            body = Data("{\"jsonrpc\":\"2.0\",\"id\":-1,\"result\":{\"response\":{\"code\":0,\"height\":\"\(height)\",\"value\":\"\(encoded)\"}}}".utf8)
        } else {
            routeName = "network-fee"
            status = feemarketStatus
            body = Data(feemarketBody.utf8)
        }
        routes.append(routeName)
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: status,
            httpVersion: nil,
            headerFields: ["Content-Type": "application/json"]
        )!
        return (body, response)
    }
}

private actor ScriptedCosmosHistoryTransport: IHttpTransport {
    private let heightHeader: String?
    private let handler: @Sendable (URLRequest) -> (Int, String)
    private(set) var requests = [URLRequest]()

    init(heightHeader: String? = nil, handler: @escaping @Sendable (URLRequest) -> (Int, String)) {
        self.heightHeader = heightHeader
        self.handler = handler
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        requests.append(request)
        let (status, body) = handler(request)
        var headers = ["Content-Type": "application/json"]
        if let heightHeader {
            headers["Grpc-Metadata-X-Cosmos-Block-Height"] = heightHeader
        }
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: status,
            httpVersion: nil,
            headerFields: headers
        )!
        return (Data(body.utf8), response)
    }
}

private actor CosmosKitFixtureTransport: TestingHTTPTransport {
    let address: String
    let recipient: String
    let txHash: String
    private(set) var paths = [String]()

    init(address: String, recipient: String, txHash: String) {
        self.address = address
        self.recipient = recipient
        self.txHash = txHash
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let path = request.url?.path ?? ""
        paths.append(path)
        let components = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!
        var headers = ["Content-Type": "application/json"]
        let body: String
        if path.hasSuffix("/node_info") {
            body = #"{"default_node_info":{"network":"cosmoshub-4"}}"#
        } else if path.hasSuffix("/blocks/latest") {
            body = #"{"block":{"header":{"chain_id":"cosmoshub-4","height":"24000500"}}}"#
        } else if path.hasSuffix("/status") {
            body = #"{"result":{"node_info":{"network":"cosmoshub-4"},"sync_info":{"latest_block_height":"24000500","catching_up":false}}}"#
        } else if path.contains("/cosmos/auth/v1beta1/accounts/") {
            headers["Grpc-Metadata-X-Cosmos-Block-Height"] = "24000500"
            body = #"{"account":{"@type":"/cosmos.auth.v1beta1.BaseAccount","address":"\#(address)","account_number":"77","sequence":"3"}}"#
        } else if path.contains("/cosmos/bank/v1beta1/balances/") {
            headers["Grpc-Metadata-X-Cosmos-Block-Height"] = "24000500"
            body = #"{"balances":[{"denom":"uatom","amount":"2500000"}],"pagination":{"next_key":null,"total":"1"}}"#
        } else if path.contains("/cosmos/tx/v1beta1/txs") {
            let query = components.queryItems?.first(where: { $0.name == "query" })?.value ?? ""
            if query.contains("message.sender") {
                body = """
                {"tx_responses":[{"height":"24000499","txhash":"\(txHash)","code":0,"timestamp":"2026-12-11T05:59:00Z","tx":{"body":{"messages":[{"@type":"/cosmos.bank.v1beta1.MsgSend","from_address":"\(address)","to_address":"\(recipient)","amount":[{"denom":"uatom","amount":"100000"}]}],"memo":"kit-sync"}}}],"total":"1"}
                """
            } else {
                body = #"{"tx_responses":[],"total":"0"}"#
            }
        } else {
            return (Data("{}".utf8), HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: headers)!)
        }
        return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: headers)!)
    }
}

private extension Data {
    var hexString: String {
        map { String(format: "%02x", $0) }.joined()
    }
}
