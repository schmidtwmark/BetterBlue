//
//  APIClientFactory.swift
//  BetterBlue
//
//  Created by Mark Schmidt on 8/21/25.
//

import BetterBlueKit
import Foundation
import SwiftData

struct APIClientFactoryConfiguration {
    let apiConfiguration: APIClientConfiguration
    let modelContext: ModelContext
    let selfHostedServerURL: String?
    init(
        region: Region,
        brand: Brand,
        username: String,
        password: String,
        refreshToken: String? = nil,
        pin: String,
        accountId: UUID,
        modelContext: ModelContext,
        logSink: HTTPLogSink? = nil,
        rememberMeToken: String? = nil,
        deviceId: String? = nil,
        selfHostedServerURL: String? = nil,
        onRememberMeTokenRotated: (@MainActor @Sendable (String) -> Void)? = nil,
        onRefreshTokenRotated: (@MainActor @Sendable (String) -> Void)? = nil
    ) {
        apiConfiguration = APIClientConfiguration(
            region: region,
            brand: brand,
            username: username,
            password: password,
            refreshToken: refreshToken,
            pin: pin,
            accountId: accountId,
            logSink: logSink,
            rememberMeToken: rememberMeToken,
            deviceId: deviceId,
            onRememberMeTokenRotated: onRememberMeTokenRotated,
            onRefreshTokenRotated: onRefreshTokenRotated
        )
        self.modelContext = modelContext
        self.selfHostedServerURL = selfHostedServerURL
    }
}

@MainActor
func createAPIClient(configuration: APIClientFactoryConfiguration) throws -> any APIClientProtocol {
    // Override brand selection for test account - always use fake client with app group storage
    let effectiveBrand = isTestAccount(
        username: configuration.apiConfiguration.username,
        password: configuration.apiConfiguration.password,
    ) ? .fake : configuration.apiConfiguration.brand

    // Handle fake brand separately (app-specific, not in BetterBlueKit)
    if effectiveBrand == .fake {
        BBLogger.info(.api, "APIClientFactory: Creating SwiftData-based Fake API client")
        let vehicleProvider = SwiftDataFakeVehicleProvider(modelContext: configuration.modelContext)
        let underlyingClient = FakeAPIClient(
            configuration: configuration.apiConfiguration,
            vehicleProvider: vehicleProvider,
        )
        return CachedAPIClient(underlyingClient: underlyingClient)
    }

    // Route this account through its paired self-hosted BetterBlueServer when configured.
    if let serverURL = configuration.selfHostedServerURL, SelfHostedConfig.isPaired(serverURL: serverURL) {
        BBLogger.info(.api, "APIClientFactory: Creating SelfHosted API client for \(effectiveBrand.displayName) (\(configuration.apiConfiguration.region.rawValue)) via \(SelfHostedConfig.displayHost(for: serverURL))")
        let underlyingClient = SelfHostedAPIClient(
            configuration: configuration.apiConfiguration,
            serverURL: serverURL
        )
        return CachedAPIClient(underlyingClient: underlyingClient)
    }

    // Use BetterBlueKit factory for real API clients
    BBLogger.info(.api, "APIClientFactory: Creating \(effectiveBrand.displayName) API client for \(configuration.apiConfiguration.region.rawValue)")

    let underlyingClient = try createBetterBlueKitAPIClient(configuration: configuration.apiConfiguration)
    return CachedAPIClient(underlyingClient: underlyingClient)
}
