import AppKit
import SwiftUI

import Foundation
import Testing
@testable import UsageBeaconApp
import UsageBeaconShared
import WidgetKit
@testable import UsageBeaconWidget

struct UsageBeaconAppTests {
    @Test
    func widgetTotalsDoNotHideErrorsOrDisplayInvalidAmounts() {
        func provider(error: Bool, remaining: Double?) -> UsageBeaconWidgetProvider {
            UsageBeaconWidgetProvider(id: UUID(), name: "Source", sourceName: "Source",
                primaryValue: "Needs attention", secondaryValue: "Refresh", remainingUSD: remaining,
                spentTodayUSD: nil, perWorkingDayUSD: nil, utilization: nil, hasError: error)
        }
        let healthy = provider(error: false, remaining: 100)
        #expect(UsageBeaconWidgetSnapshot(providers: [healthy]).totalRemainingUSD == 100)
        #expect(UsageBeaconWidgetSnapshot(providers: [healthy, provider(error: true, remaining: 500)]).totalRemainingUSD == nil)
        #expect(UsageBeaconWidgetSnapshot(providers: [provider(error: false, remaining: .infinity)]).totalRemainingUSD == nil)
        #expect(UsageBeaconWidgetSnapshot(providers: [provider(error: false, remaining: nil)]).totalRemainingUSD == nil)
    }

    @Test
    @MainActor
    func pendingProviderEditIsSavedBeforeQuit() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ConfigurationStore(fileURL: directory.appendingPathComponent("config.json"))
        var provider = StoredProvider(kind: .manual)
        var configuration = AppConfiguration.empty
        configuration.providers = [provider]
        configuration.settings.showFloatingHUD = false
        try store.save(configuration)
        let model = AppModel(configurationStore: store, secretStore: InMemorySecretStore(),
                             launchAtLoginController: MockLaunchAtLoginController(status: .disabled),
                             telemetry: SpyTelemetryReporter(), widgetPublisher: { _ in }, autoStart: false)
        provider.displayName = "Edited immediately before quitting"
        model.updateProvider(provider)
        #expect(store.load().providers.first?.displayName != provider.displayName)
        model.flushPendingConfigurationSave()
        #expect(store.load().providers.first == provider)
    }

    @Test(arguments: [false, true])
    @MainActor
    func cancelledRefreshDoesNotPublishOrRetry(fail: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ConfigurationStore(fileURL: directory.appendingPathComponent("config.json"))
        var provider = StoredProvider(kind: .customREST)
        provider.customREST?.endpointURL = "https://example.com/usage"
        provider.customREST?.spentPath = "spent"
        provider.customREST?.monthlyBudgetPath = "budget"
        var configuration = AppConfiguration.empty
        configuration.providers = [provider]
        configuration.settings.showFloatingHUD = false
        try store.save(configuration)
        let client = SuspendedHTTPClient(fail: fail)
        let model = AppModel(configurationStore: store, secretStore: InMemorySecretStore(), httpClient: client,
                             launchAtLoginController: MockLaunchAtLoginController(status: .disabled),
                             telemetry: SpyTelemetryReporter(), widgetPublisher: { _ in }, autoStart: false)
        let refresh = Task { await model.performRefresh(providerID: provider.id, force: true) }
        await client.waitUntilStarted()
        refresh.cancel()
        await client.finish()
        await refresh.value
        #expect(await client.requestCount == 1)
        #expect(model.snapshotStates[provider.id]?.lastUpdatedAt == nil)
        #expect(model.snapshotStates[provider.id]?.errorMessage == nil)
        #expect(model.snapshotStates[provider.id]?.isLoading == false)
    }

    @Test
    func retryAfterSupportsSecondsDatesAndRejectsNonFiniteValues() {
        func response(_ value: String) -> HTTPURLResponse {
            HTTPURLResponse(url: URL(string: "https://example.com")!, statusCode: 429,
                            httpVersion: nil, headerFields: ["Retry-After": value])!
        }
        #expect(URLSessionHTTPClient.retryAfterSeconds(from: response("42")) == 42)
        for value in ["nan", "inf", "-1", "invalid"] {
            #expect(URLSessionHTTPClient.retryAfterSeconds(from: response(value)) == nil)
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE',' dd MMM yyyy HH':'mm':'ss z"
        let future = formatter.string(from: Date().addingTimeInterval(120))
        let delay = URLSessionHTTPClient.retryAfterSeconds(from: response(future)) ?? -1
        #expect(delay > 115 && delay <= 120)
    }

    @Test
    @MainActor
    func firstConnectedProviderGetsMeterButExplicitOffIsPreserved() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ConfigurationStore(fileURL: directory.appendingPathComponent("config.json"))
        let first = StoredProvider(kind: .manual)
        let second = StoredProvider(kind: .manual)
        var configuration = AppConfiguration.empty
        configuration.providers = [first, second]
        configuration.settings.showFloatingHUD = false
        try store.save(configuration)
        let model = AppModel(configurationStore: store, secretStore: InMemorySecretStore(),
                             launchAtLoginController: MockLaunchAtLoginController(status: .disabled),
                             telemetry: SpyTelemetryReporter(), widgetPublisher: { _ in }, autoStart: false)
        #expect(model.configuration.settings.menuBarProviderIDs.isEmpty)
        await model.performRefresh(providerID: second.id, force: true)
        #expect(model.configuration.settings.menuBarProviderIDs == [second.id])
        await model.performRefresh(providerID: first.id, force: true)
        #expect(model.configuration.settings.menuBarProviderIDs == [second.id])
        model.setProviderMenuBarVisibility(second.id, isVisible: false)
        await model.performRefresh(providerID: first.id, force: true)
        #expect(model.configuration.settings.menuBarProviderIDs.isEmpty)
        #expect(store.load().settings.menuBarSelectionConfigured)
        model.setProviderMenuBarVisibility(first.id, isVisible: true)
        #expect(model.configuration.settings.menuBarProviderIDs == [first.id])
    }

    @Test(arguments: [true, false])
    func legacyMeterSelectionMigratesWithoutOverridingASelection(hasSelection: Bool) throws {
        var settings = GlobalSettings()
        if hasSelection { settings.menuBarProviderIDs = [UUID()] }
        var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(settings)) as? [String: Any])
        json.removeValue(forKey: "menuBarSelectionConfigured")
        let decoded = try JSONDecoder().decode(GlobalSettings.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(decoded.menuBarSelectionConfigured == hasSelection)
        #expect(decoded.menuBarProviderIDs == settings.menuBarProviderIDs)
    }

    @Test
    func duplicateProviderIDsRecoverWithoutLosingTheOriginalConnector() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ConfigurationStore(fileURL: directory.appendingPathComponent("config.json"))
        let provider = StoredProvider(kind: .manual)
        var configuration = AppConfiguration.empty
        configuration.providers = [provider, provider]
        try store.save(configuration)
        #expect(store.load().providers == [provider])
    }

    @Test
    func nonFiniteUsageDoesNotCrashMenuBarFormatting() {
        var snapshot = ProviderSnapshotState.placeholder(from: StoredProvider(kind: .manual))
        snapshot.monthlyBudgetUSD = 100
        snapshot.spentUSD = .nan
        #expect(snapshot.utilizationRatio == nil)
        #expect(snapshot.menuBarStatusText == "—")
    }

    @Test
    func widgetStoreCreatesMissingContainerSubdirectories() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("nested/snapshot.json")
        let snapshot = UsageBeaconWidgetSnapshot(providers: [])
        try UsageBeaconWidgetSnapshotStore.save(snapshot, to: url)
        #expect(UsageBeaconWidgetSnapshotStore.load(from: url) == snapshot)
    }

    @Test
    func zeroWorkdaysExplainWhyDailyBudgetIsUnavailable() {
        var snapshot = ProviderSnapshotState.placeholder(from: StoredProvider(kind: .manual))
        snapshot.workingDaysRemaining = 0
        #expect(snapshot.workingDayBudgetDetail.contains("review schedule and calendars"))
        snapshot.workingDaysRemaining = 17
        #expect(snapshot.workingDayBudgetDetail == "17 days left")
    }

    @Test(arguments: [true, false])
    @MainActor
    func inFlightResponseCannotRestoreRemovedOrDisabledProvider(remove: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ConfigurationStore(fileURL: directory.appendingPathComponent("configuration.json"))
        var provider = StoredProvider(kind: .customREST)
        provider.customREST?.endpointURL = "https://example.com/usage"
        provider.customREST?.spentPath = "spent"
        provider.customREST?.monthlyBudgetPath = "budget"
        var configuration = AppConfiguration.empty
        configuration.providers = [provider]
        configuration.settings.showFloatingHUD = false
        configuration.settings.crashReportingEnabled = false
        try store.save(configuration)
        let client = SuspendedHTTPClient()
        let model = AppModel(
            configurationStore: store, secretStore: InMemorySecretStore(), httpClient: client,
            launchAtLoginController: MockLaunchAtLoginController(status: .disabled),
            telemetry: SpyTelemetryReporter(), widgetPublisher: { _ in }, autoStart: false
        )
        let refresh = Task { await model.performRefreshAll(force: true) }
        await client.waitUntilStarted()
        if remove {
            model.removeProvider(id: provider.id)
        } else {
            provider.isEnabled = false
            model.updateProvider(provider)
        }
        await client.finish()
        await refresh.value
        if remove {
            #expect(model.snapshotStates[provider.id] == nil)
        } else {
            #expect(model.snapshotStates[provider.id]?.isEnabled == false)
            #expect(model.snapshotStates[provider.id]?.isLoading == false)
            #expect(model.snapshotStates[provider.id]?.remainingUSD == nil)
        }
    }

    @Test
    func widgetStoreReplacesPreviousSnapshotAndClearsRemovedProviders() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let first = UsageBeaconWidgetSnapshot(updatedAt: Date(timeIntervalSince1970: 100), providers: [])
        let second = UsageBeaconWidgetSnapshot(updatedAt: Date(timeIntervalSince1970: 200), providers: [])
        try UsageBeaconWidgetSnapshotStore.save(first, to: url)
        #expect(UsageBeaconWidgetSnapshotStore.load(from: url) == first)
        try UsageBeaconWidgetSnapshotStore.save(second, to: url)
        #expect(UsageBeaconWidgetSnapshotStore.load(from: url) == second)
        try Data("invalid".utf8).write(to: url)
        #expect(UsageBeaconWidgetSnapshotStore.load(from: url) == nil)
    }

    @Test
    @MainActor
    func refreshPublishesChangedBudgetsAndScheduleWithoutNetwork() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ConfigurationStore(fileURL: directory.appendingPathComponent("configuration.json"))
        var provider = StoredProvider(kind: .manual)
        provider.manual?.monthlyBudgetUSD = 700
        provider.manual?.spentUSD = 100
        var configuration = AppConfiguration.empty
        configuration.providers = [provider]
        configuration.settings.showFloatingHUD = false
        configuration.settings.crashReportingEnabled = false
        try store.save(configuration)
        let widgetURL = directory.appendingPathComponent("snapshot.json")
        let model = AppModel(
            configurationStore: store, secretStore: InMemorySecretStore(),
            launchAtLoginController: MockLaunchAtLoginController(status: .disabled),
            telemetry: SpyTelemetryReporter(),
            widgetPublisher: { try UsageBeaconWidgetSnapshotStore.save($0, to: widgetURL) },
            autoStart: false
        )
        await model.performRefreshAll(force: true)
        #expect(UsageBeaconWidgetSnapshotStore.load(from: widgetURL)?.providers.first?.remainingUSD == 600)
        provider.manual?.spentUSD = 200
        model.updateProvider(provider)
        await model.performRefreshAll(force: true)
        #expect(UsageBeaconWidgetSnapshotStore.load(from: widgetURL)?.providers.first?.remainingUSD == 500)
        let updatedAt = model.snapshotStates[provider.id]?.lastUpdatedAt
        model.setWorkingWeekSchedule(.mondayStart)
        model.setWorkingDaysPerWeek(7)
        let cycleEnd = try #require(model.snapshotStates[provider.id]?.billingCycleEnd)
        let referenceDay = cycleEnd.addingTimeInterval(-20 * 86_400)
        model.recalculateWorkingDays(now: referenceDay)
        let everyDayCount = try #require(model.snapshotStates[provider.id]?.workingDaysRemaining)
        model.setWorkingDaysPerWeek(1)
        model.recalculateWorkingDays(now: referenceDay)
        let oneDayCount = try #require(model.snapshotStates[provider.id]?.workingDaysRemaining)
        #expect(oneDayCount < everyDayCount)
        #expect(model.snapshotStates[provider.id]?.lastUpdatedAt == updatedAt)
        #expect(UsageBeaconWidgetSnapshotStore.load(from: widgetURL)?.providers.first?.perWorkingDayUSD
            == model.snapshotStates[provider.id]?.perWorkingDayRemainingUSD?.doubleValue)
        // Failure retains the age of the last successful data.
        provider.manual = nil
        model.updateProvider(provider)
        await model.performRefreshAll(force: true)
        #expect(model.snapshotStates[provider.id]?.errorMessage != nil)
        #expect(model.snapshotStates[provider.id]?.lastUpdatedAt == updatedAt)
        #expect(UsageBeaconWidgetSnapshotStore.load(from: widgetURL)?.providers.first?.hasError == true)
        model.removeProvider(id: provider.id)
        #expect(UsageBeaconWidgetSnapshotStore.load(from: widgetURL)?.providers.isEmpty == true)
    }

    @Test
    @MainActor
    func widgetWriteFailureIsReported() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ConfigurationStore(fileURL: directory.appendingPathComponent("configuration.json"))
        var configuration = AppConfiguration.empty
        configuration.settings.showFloatingHUD = false
        configuration.settings.crashReportingEnabled = false
        try store.save(configuration)
        let model = AppModel(
            configurationStore: store, secretStore: InMemorySecretStore(),
            launchAtLoginController: MockLaunchAtLoginController(status: .disabled),
            telemetry: SpyTelemetryReporter(),
            widgetPublisher: { _ in throw CocoaError(.fileWriteNoPermission) }, autoStart: false
        )
        #expect(model.widgetSyncErrorMessage != nil)
    }

    @Test
    @MainActor
    func workingDayIncludesPartialResetDayButExcludesMidnightReset() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(secondsFromGMT: 0))
        let morning = try #require(calendar.date(from: DateComponents(year: 2026, month: 9, day: 8, hour: 9)))
        let midday = try #require(calendar.date(from: DateComponents(year: 2026, month: 9, day: 8, hour: 12)))
        let service = WorkingDayService(calendar: calendar)
        var settings = GlobalSettings()
        settings.workingWeekSchedule = .mondayStart
        settings.workingDaysPerWeek = 5
        #expect(service.remainingWorkingDays(from: morning, until: midday,
            selectedCalendarIDs: [], settings: settings) == 1)
        #expect(service.remainingWorkingDays(from: midday, until: morning,
            selectedCalendarIDs: [], settings: settings) == 0)
        #expect(service.remainingWorkingDays(from: morning, until: calendar.startOfDay(for: morning),
            selectedCalendarIDs: [], settings: settings) == 0)
    }

    @MainActor
    @Test
    func updaterCacheBustsEveryAppcastCheck() {
        let url = UpdaterController.cacheBustedFeedURL(
            now: Date(timeIntervalSince1970: 1_788_694_308)
        )

        #expect(url == "https://david-cohen974.github.io/usage-beacon/appcast.xml?check=1788694308")
    }

    @Test
    func widgetSnapshotRoundTripsThroughCodable() throws {
        let provider = UsageBeaconWidgetProvider(
            id: UUID(),
            name: "Cursor",
            sourceName: "Cursor Personal",
            primaryValue: "$400 left",
            secondaryValue: "$12 today",
            remainingUSD: 400,
            spentTodayUSD: 12,
            perWorkingDayUSD: 20,
            utilization: 0.4,
            hasError: false
        )
        let snapshot = UsageBeaconWidgetSnapshot(
            updatedAt: Date(timeIntervalSince1970: 1234),
            providers: [provider]
        )

        let data = try JSONEncoder().encode(snapshot)
        let decoded = try JSONDecoder().decode(UsageBeaconWidgetSnapshot.self, from: data)

        #expect(decoded == snapshot)
    }

    @Test
    func firstLaunchStartsWithNoExampleProvidersAndOneMinuteRefresh() {
        let fileManager = FileManager.default
        let configurationURL = fileManager.temporaryDirectory
            .appending(path: "UsageBeaconTests-\(UUID().uuidString)")
            .appending(path: "configuration.json")
        let store = ConfigurationStore(fileURL: configurationURL, fileManager: fileManager)

        let configuration = store.load()

        #expect(configuration.providers.isEmpty)
        #expect(configuration.settings.refreshIntervalMinutes == 1)
        #expect(configuration.settings.appearance == .system)
        #expect(configuration.settings.menuBarProviderIDs.isEmpty)
        #expect(configuration.settings.crashReportingEnabled)
        #expect(configuration.settings.usageAnalyticsEnabled == false)
        #expect(configuration.settings.telemetryDisclosureAcknowledged == false)
        #expect(store.lastRecovery == nil)
    }

    @Test
    func crashlyticsTestCommandRequiresArgumentAndEnvironmentGate() {
        #expect(
            DebugCommandRunner.command(
                from: ["UsageBeacon", "--developer-test-crashlytics"],
                environment: [:]
            ) == nil
        )
        #expect(
            DebugCommandRunner.command(
                from: ["UsageBeacon"],
                environment: ["USAGEBEACON_ALLOW_TEST_CRASH": "1"]
            ) == nil
        )
        #expect(
            DebugCommandRunner.command(
                from: ["UsageBeacon", "--developer-test-crashlytics"],
                environment: ["USAGEBEACON_ALLOW_TEST_CRASH": "1"]
            ) == .testCrashlytics
        )
    }

    @Test
    func legacyExampleProviderIsRemovedDuringUpgrade() throws {
        let fileManager = FileManager.default
        let directory = fileManager.temporaryDirectory
            .appending(path: "UsageBeaconTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? fileManager.removeItem(at: directory) }
        let configurationURL = directory.appending(path: "configuration.json")
        let store = ConfigurationStore(fileURL: configurationURL, fileManager: fileManager)
        var legacyConfiguration = AppConfiguration.example
        legacyConfiguration.settings.refreshIntervalMinutes = 5

        try store.save(legacyConfiguration)
        let migratedConfiguration = store.load()

        #expect(migratedConfiguration.providers.isEmpty)
        #expect(migratedConfiguration.settings.refreshIntervalMinutes == 1)
    }

    @Test
    func personalProviderStatusReflectsAuthenticationInsteadOfEnabledFlag() {
        let provider = StoredProvider(kind: .cursorPersonal)
        let snapshot = ProviderSnapshotState.placeholder(from: provider)

        #expect(ProviderSetupStatus.resolve(
            provider: provider,
            snapshot: snapshot,
            cursorSession: .unknown,
            claudeSession: .unknown,
            hasSecret: false
        ) == .setupRequired)
        #expect(ProviderSetupStatus.resolve(
            provider: provider,
            snapshot: snapshot,
            cursorSession: .disconnected,
            claudeSession: .unknown,
            hasSecret: false
        ) == .signInRequired)
        #expect(ProviderSetupStatus.resolve(
            provider: provider,
            snapshot: snapshot,
            cursorSession: .connecting,
            claudeSession: .unknown,
            hasSecret: false
        ) == .waitingForSignIn)
        #expect(ProviderSetupStatus.resolve(
            provider: provider,
            snapshot: snapshot,
            cursorSession: .connected,
            claudeSession: .unknown,
            hasSecret: false
        ) == .connected)
    }

    @Test
    func personalProviderStatusUsesSuccessfulSnapshotWhenSessionProbeIsUnknown() {
        let provider = StoredProvider(kind: .cursorPersonal)
        var snapshot = ProviderSnapshotState.placeholder(from: provider)
        snapshot.lastUpdatedAt = Date()
        snapshot.usageWindows = [
            UsageWindowSnapshot(
                kind: .sevenDay,
                title: "Weekly",
                usedPercent: 42,
                resetsAt: nil
            )
        ]

        #expect(ProviderSetupStatus.resolve(
            provider: provider,
            snapshot: snapshot,
            cursorSession: .unknown,
            claudeSession: .unknown,
            hasSecret: false
        ) == .connected)

        var loadingSnapshot = snapshot
        loadingSnapshot.isLoading = true
        #expect(ProviderSetupStatus.resolve(
            provider: provider,
            snapshot: loadingSnapshot,
            cursorSession: .unknown,
            claudeSession: .unknown,
            hasSecret: false
        ) == .checking)

        var failedSnapshot = snapshot
        failedSnapshot.errorMessage = "Cursor usage is temporarily unavailable."
        #expect(ProviderSetupStatus.resolve(
            provider: provider,
            snapshot: failedSnapshot,
            cursorSession: .unknown,
            claudeSession: .unknown,
            hasSecret: false
        ) == .needsAttention)

        #expect(ProviderSetupStatus.resolve(
            provider: provider,
            snapshot: snapshot,
            cursorSession: .disconnected,
            claudeSession: .unknown,
            hasSecret: false
        ) == .signInRequired)
    }

    @Test
    func corruptConfigurationIsPreservedAndNeverReplacedWithDemoData() throws {
        let fileManager = FileManager.default
        let directory = fileManager.temporaryDirectory
            .appending(path: "UsageBeaconTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? fileManager.removeItem(at: directory) }
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        let configurationURL = directory.appending(path: "configuration.json")
        let corruptData = Data("{ definitely-not-valid-json".utf8)
        try corruptData.write(to: configurationURL)

        let store = ConfigurationStore(fileURL: configurationURL, fileManager: fileManager)
        let configuration = store.load()

        #expect(configuration.providers.isEmpty)
        #expect(configuration != .example)
        #expect(fileManager.fileExists(atPath: configurationURL.path) == false)
        let recovery = try #require(store.lastRecovery)
        #expect(fileManager.fileExists(atPath: recovery.backupURL.path))
        #expect(try Data(contentsOf: recovery.backupURL) == corruptData)
    }

    @Test
    func configurationStoreRoundTripsConfiguration() throws {
        let fileManager = FileManager.default
        let directory = fileManager.temporaryDirectory
            .appending(path: "UsageBeaconTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? fileManager.removeItem(at: directory) }
        let configurationURL = directory.appending(path: "configuration.json")
        let store = ConfigurationStore(fileURL: configurationURL, fileManager: fileManager)
        var configuration = AppConfiguration.example
        configuration.providers[0].displayName = "Saved provider"

        try store.save(configuration)

        #expect(store.load() == configuration)
        #expect(store.lastRecovery == nil)
    }

    @Test
    func providerFailureRetriesOnlyTemporaryFailures() {
        #expect(ProviderFailure.network("offline").isRetryable)
        #expect(ProviderFailure.httpStatus(code: 408, message: "timeout", retryAfterSeconds: nil).isRetryable)
        #expect(ProviderFailure.httpStatus(code: 429, message: "rate limited", retryAfterSeconds: 30).isRetryable)
        #expect(ProviderFailure.httpStatus(code: 503, message: "unavailable", retryAfterSeconds: nil).isRetryable)
        #expect(ProviderFailure.httpStatus(code: 400, message: "bad request", retryAfterSeconds: nil).isRetryable == false)
        #expect(ProviderFailure.httpStatus(code: 401, message: "unauthorized", retryAfterSeconds: nil).isRetryable == false)
        #expect(ProviderFailure.authentication("expired").isRetryable == false)
        #expect(ProviderFailure.parsing("invalid JSON").isRetryable == false)
    }

    @Test
    func codexProviderMapsRollingWindowsAcrossLimitBuckets() throws {
        let data = Data(
            """
            {
              "id": 2,
              "result": {
                "rateLimits": {
                  "limitId": "codex",
                  "planType": "plus",
                  "primary": {
                    "usedPercent": 42,
                    "windowDurationMins": 300,
                    "resetsAt": 1786838400
                  },
                  "secondary": {
                    "usedPercent": 73,
                    "windowDurationMins": 10080,
                    "resetsAt": 1787443200
                  }
                },
                "rateLimitsByLimitId": {
                  "codex": {
                    "limitId": "codex",
                    "limitName": "Codex",
                    "planType": "plus",
                    "primary": {
                      "usedPercent": 42,
                      "windowDurationMins": 300,
                      "resetsAt": 1786838400
                    },
                    "secondary": {
                      "usedPercent": 73,
                      "windowDurationMins": 10080,
                      "resetsAt": 1787443200
                    }
                  },
                  "review": {
                    "limitId": "review",
                    "limitName": "Code review",
                    "planType": "plus",
                    "primary": {
                      "usedPercent": 12,
                      "windowDurationMins": 1440,
                      "resetsAt": 1786924800
                    },
                    "individualLimit": {
                      "limit": "100",
                      "used": "20",
                      "remainingPercent": 80,
                      "resetsAt": 1789516800
                    }
                  }
                },
                "rateLimitResetCredits": {
                  "availableCount": 1,
                  "credits": null
                }
              }
            }
            """.utf8
        )
        let provider = StoredProvider(kind: .codex, displayName: "My Codex")

        let snapshot = try CodexProvider.parseRateLimitsResponse(
            data,
            provider: provider,
            now: utcDate(year: 2026, month: 8, day: 16)
        )

        #expect(snapshot.providerKind == .codex)
        #expect(snapshot.monthlyBudgetUSD == nil)
        #expect(snapshot.spentUSD == 0)
        #expect(snapshot.usageWindows.count == 4)
        #expect(snapshot.usageWindows.map(\.title) == [
            "Codex · 5-hour window",
            "Codex · 7-day window",
            "Code review · 1-day window",
            "Code review · Spend control"
        ])
        #expect(snapshot.usageWindows.map(\.usedPercent) == [42, 73, 12, 20])
        #expect(snapshot.usageWindows[0].kind == .fiveHour)
        #expect(snapshot.usageWindows[1].kind == .sevenDay)
        #expect(snapshot.notes.contains(where: { $0.contains("Codex plan: Plus") }))
        #expect(snapshot.notes.contains(where: { $0.contains("1 available usage reset credit") }))
    }

    @Test
    func codexProviderExplainsMissingSignIn() {
        let data = Data(
            #"{"id":2,"error":{"code":-32000,"message":"Login required"}}"#.utf8
        )
        let provider = StoredProvider(kind: .codex)

        do {
            _ = try CodexProvider.parseRateLimitsResponse(
                data,
                provider: provider,
                now: Date()
            )
            Issue.record("Expected a Codex authentication failure")
        } catch {
            #expect(error.localizedDescription.contains("not signed in"))
        }
    }

    @Test
    func codexProviderConfigurationRoundTripsWithoutASecret() throws {
        var configuration = AppConfiguration.empty
        var provider = StoredProvider(kind: .codex)
        provider.codex?.executablePath = "/Applications/ChatGPT.app/Contents/Resources/codex"
        configuration.providers = [provider]

        let encoded = try JSONEncoder().encode(configuration)
        let decoded = try JSONDecoder().decode(AppConfiguration.self, from: encoded)

        #expect(decoded == configuration)
        #expect(decoded.providers.first?.codex?.executablePath == provider.codex?.executablePath)
    }

    @Test
    func globalSettingsDecodesLegacyConfigurationWithNewDefaults() throws {
        let data = Data(
            """
            {
              "showFloatingHUD": true,
              "refreshIntervalMinutes": 15,
              "useCalendarAdjustments": true,
              "selectedCalendarIDs": ["cal-1"]
            }
            """.utf8
        )

        let settings = try JSONDecoder().decode(GlobalSettings.self, from: data)

        #expect(settings.refreshIntervalMinutes == 15)
        #expect(settings.launchAtLogin)
        #expect(settings.crashReportingEnabled == false)
        #expect(settings.usageAnalyticsEnabled == false)
        #expect(settings.telemetryDisclosureAcknowledged)
        #expect(settings.workingDaysPerWeek == 5)
        #expect(settings.workingWeekSchedule == .systemDefault)
        #expect(settings.customWorkingWeekdays == [2, 3, 4, 5, 6])
        #expect(settings.selectedCalendarIDs == ["cal-1"])
        #expect(settings.appearance == .system)
        #expect(settings.menuBarProviderIDs.isEmpty)
    }

    @Test
    func displaySettingsRoundTrip() throws {
        let firstProviderID = UUID()
        let secondProviderID = UUID()
        var settings = GlobalSettings()
        settings.appearance = .dark
        settings.menuBarProviderIDs = [firstProviderID, secondProviderID]

        let encoded = try JSONEncoder().encode(settings)
        let decoded = try JSONDecoder().decode(GlobalSettings.self, from: encoded)

        #expect(decoded.appearance == .dark)
        #expect(decoded.menuBarProviderIDs == [firstProviderID, secondProviderID])
    }

    @Test
    func menuBarStatusShowsRemainingUsageAndProviderState() {
        var usageSnapshot = ProviderSnapshotState.placeholder(
            from: StoredProvider(kind: .codex)
        )
        usageSnapshot.usageWindows = [
            UsageWindowSnapshot(
                kind: .sevenDay,
                title: "7-day window",
                usedPercent: 42,
                resetsAt: nil
            )
        ]
        #expect(usageSnapshot.menuBarStatusText == "58%")
        #expect(usageSnapshot.menuBarAccessibilityValue == "58 percent remaining")

        var budgetSnapshot = ProviderSnapshotState.placeholder(
            from: StoredProvider(kind: .manual)
        )
        budgetSnapshot.monthlyBudgetUSD = 200
        budgetSnapshot.spentUSD = 50
        #expect(budgetSnapshot.menuBarStatusText == "75%")

        budgetSnapshot.errorMessage = "offline"
        #expect(budgetSnapshot.menuBarStatusText == "!")
        #expect(budgetSnapshot.menuBarAccessibilityValue == "Needs attention")

        var loadingSnapshot = ProviderSnapshotState.placeholder(
            from: StoredProvider(kind: .cursorPersonal)
        )
        loadingSnapshot.isLoading = true
        #expect(loadingSnapshot.menuBarStatusText == "…")
        #expect(loadingSnapshot.menuBarAccessibilityValue == "Refreshing")
    }

    @Test
    @MainActor
    func displayPreferencesPersistAndRemovedProvidersLeaveMenuBar() throws {
        let fileManager = FileManager.default
        let directory = fileManager.temporaryDirectory
            .appending(path: "UsageBeaconTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? fileManager.removeItem(at: directory) }
        let store = ConfigurationStore(
            fileURL: directory.appending(path: "configuration.json"),
            fileManager: fileManager
        )
        let provider = StoredProvider(kind: .codex)
        var configuration = AppConfiguration.empty
        configuration.providers = [provider]
        try store.save(configuration)
        let model = AppModel(
            configurationStore: store,
            secretStore: InMemorySecretStore(),
            launchAtLoginController: MockLaunchAtLoginController(status: .disabled),
            widgetPublisher: { _ in },
            autoStart: false
        )

        model.setAppearance(.light)
        model.setProviderMenuBarVisibility(provider.id, isVisible: true)

        var persisted = store.load()
        #expect(persisted.settings.appearance == .light)
        #expect(persisted.settings.menuBarProviderIDs == [provider.id])

        model.removeProvider(id: provider.id)
        persisted = store.load()
        #expect(persisted.providers.isEmpty)
        #expect(persisted.settings.menuBarProviderIDs.isEmpty)
    }

    @Test
    @MainActor
    func menuBarProviderSelectionIsExclusiveAndNormalizesLegacyConfiguration() throws {
        let fileManager = FileManager.default
        let directory = fileManager.temporaryDirectory
            .appending(path: "UsageBeaconTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? fileManager.removeItem(at: directory) }
        let store = ConfigurationStore(
            fileURL: directory.appending(path: "configuration.json"),
            fileManager: fileManager
        )
        let firstProvider = StoredProvider(kind: .cursorPersonal)
        let secondProvider = StoredProvider(kind: .claudePersonal)
        var configuration = AppConfiguration.empty
        configuration.providers = [firstProvider, secondProvider]
        configuration.settings.menuBarProviderIDs = [firstProvider.id, secondProvider.id]
        try store.save(configuration)

        let model = AppModel(
            configurationStore: store,
            secretStore: InMemorySecretStore(),
            launchAtLoginController: MockLaunchAtLoginController(status: .disabled),
            widgetPublisher: { _ in },
            autoStart: false
        )

        #expect(model.configuration.settings.menuBarProviderIDs == [firstProvider.id])

        model.setProviderMenuBarVisibility(secondProvider.id, isVisible: true)

        #expect(model.configuration.settings.menuBarProviderIDs == [secondProvider.id])
        #expect(store.load().settings.menuBarProviderIDs == [secondProvider.id])
    }

    @Test
    func telemetryUsesOnlyCoarseFailureAndDurationCategories() {
        #expect(TelemetryFailureCategory(error: ProviderFailure.authentication("secret detail")) == .authentication)
        #expect(TelemetryFailureCategory(error: ProviderFailure.httpStatus(code: 429, message: "body", retryAfterSeconds: nil)) == .rateLimit)
        #expect(TelemetryFailureCategory(error: ProviderFailure.httpStatus(code: 503, message: "body", retryAfterSeconds: nil)) == .server)
        #expect(TelemetryFailureCategory(error: ProviderFailure.parsing("sensitive response")) == .parsing)
        #expect(TelemetryDurationBucket(seconds: 0.5) == .underOneSecond)
        #expect(TelemetryDurationBucket(seconds: 9) == .fiveToFifteenSeconds)
        #expect(TelemetryDurationBucket(seconds: 45) == .overThirtySeconds)
    }

    @Test
    @MainActor
    func crashReportingDefaultsOnForNewInstallsAndDisclosureChoicePersists() throws {
        let fileManager = FileManager.default
        let directory = fileManager.temporaryDirectory
            .appending(path: "UsageBeaconTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? fileManager.removeItem(at: directory) }
        let configurationURL = directory.appending(path: "configuration.json")
        let store = ConfigurationStore(fileURL: configurationURL, fileManager: fileManager)
        let telemetry = SpyTelemetryReporter()
        let model = AppModel(
            configurationStore: store,
            launchAtLoginController: MockLaunchAtLoginController(status: .disabled),
            telemetry: telemetry,
            widgetPublisher: { _ in },
            autoStart: false
        )

        #expect(telemetry.consentUpdates == [.init(crashReportsEnabled: true, usageAnalyticsEnabled: false)])
        #expect(model.configuration.settings.telemetryDisclosureAcknowledged == false)

        model.acknowledgeCrashReportingDisclosure(keepEnabled: false)

        var persistedSettings = store.load().settings
        #expect(persistedSettings.crashReportingEnabled == false)
        #expect(persistedSettings.telemetryDisclosureAcknowledged)
        #expect(telemetry.consentUpdates.last == .init(crashReportsEnabled: false, usageAnalyticsEnabled: false))

        model.setCrashReportingEnabled(true)
        model.setUsageAnalyticsEnabled(true)

        persistedSettings = store.load().settings
        #expect(persistedSettings.crashReportingEnabled)
        #expect(persistedSettings.usageAnalyticsEnabled)
        #expect(telemetry.consentUpdates.last == .init(crashReportsEnabled: true, usageAnalyticsEnabled: true))
    }

    @Test
    @MainActor
    func launchAtLoginPreferenceUpdatesServiceAndPersists() throws {
        let fileManager = FileManager.default
        let directory = fileManager.temporaryDirectory
            .appending(path: "UsageBeaconTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? fileManager.removeItem(at: directory) }
        let configurationURL = directory.appending(path: "configuration.json")
        let store = ConfigurationStore(fileURL: configurationURL, fileManager: fileManager)
        var configuration = AppConfiguration.empty
        configuration.settings.launchAtLogin = false
        try store.save(configuration)

        let launchController = MockLaunchAtLoginController(status: .disabled)
        let model = AppModel(
            configurationStore: store,
            launchAtLoginController: launchController,
            widgetPublisher: { _ in },
            autoStart: false
        )

        model.setLaunchAtLogin(true)

        #expect(launchController.requestedValues == [true])
        #expect(model.launchAtLoginStatus == .enabled)
        #expect(store.load().settings.launchAtLogin)
    }

    @Test
    @MainActor
    func workingDaysPerWeekIgnoresVacationOnNonWorkingDay() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!

        let start = utcDate(year: 2026, month: 8, day: 3)
        let end = utcDate(year: 2026, month: 8, day: 10)
        let blockedDays: Set<Date> = [
            utcDate(year: 2026, month: 8, day: 6),
            utcDate(year: 2026, month: 8, day: 7)
        ]
        var settings = GlobalSettings()
        settings.workingDaysPerWeek = 4

        let remaining = WorkingDayService.remainingWorkingDays(
            from: start,
            until: end,
            blockedDays: blockedDays,
            settings: settings,
            calendar: calendar
        )

        #expect(remaining == 3)
    }

    @Test
    func mondayStartWorkweekUsesMondayThroughFriday() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!

        var settings = GlobalSettings()
        settings.workingWeekSchedule = .mondayStart
        settings.workingDaysPerWeek = 5

        let weekdays = WorkingDayService.workingWeekdayNumbers(
            settings: settings,
            referenceDate: utcDate(year: 2026, month: 8, day: 16),
            calendar: calendar
        )

        #expect(weekdays == Set([2, 3, 4, 5, 6]))
    }

    @Test
    func sundayStartWorkweekUsesSundayThroughThursday() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!

        var settings = GlobalSettings()
        settings.workingWeekSchedule = .sundayStart
        settings.workingDaysPerWeek = 5

        let weekdays = WorkingDayService.workingWeekdayNumbers(
            settings: settings,
            referenceDate: utcDate(year: 2026, month: 8, day: 16),
            calendar: calendar
        )

        #expect(weekdays == Set([1, 2, 3, 4, 5]))
    }

    @Test
    func customWorkweekUsesOnlySelectedWeekdays() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!

        var settings = GlobalSettings()
        settings.workingWeekSchedule = .custom
        settings.customWorkingWeekdays = [1, 2, 4, 5]

        let weekdays = WorkingDayService.workingWeekdayNumbers(
            settings: settings,
            referenceDate: utcDate(year: 2026, month: 8, day: 16),
            calendar: calendar
        )

        #expect(weekdays == Set([1, 2, 4, 5]))
        #expect(settings.effectiveWorkingDaysPerWeek == 4)
    }

    @Test
    func manualBudgetProviderCalculatesRemaining() throws {
        var provider = StoredProvider(kind: .manual, displayName: "Manual")
        provider.manual = ManualBudgetSettings(
            monthlyBudgetUSD: 700,
            spentUSD: 245.50,
            spentTodayUSD: 18.25,
            billingCycleDay: 1,
            lastPromptCostUSD: 1.75
        )

        let snapshot = try ManualBudgetProvider.fetch(
            provider: provider,
            now: Date(timeIntervalSince1970: 1_786_233_600)
        )

        #expect(snapshot.monthlyBudgetUSD == decimal("700"))
        #expect(snapshot.spentUSD == decimal("245.50"))
        #expect(snapshot.remainingUSD == decimal("454.50"))
        #expect(snapshot.spentTodayUSD == decimal("18.25"))
        #expect(snapshot.lastPromptCostUSD == decimal("1.75"))
    }

    @Test
    func cursorAdminProviderParsesSpendAndLastPrompt() async throws {
        var provider = StoredProvider(kind: .cursorAdmin, displayName: "Cursor")
        provider.cursor = CursorAdminSettings(
            apiBaseURL: "https://api.cursor.com",
            accountEmail: "dev@example.com",
            monthlyBudgetOverrideUSD: 0,
            useOverallSpend: true
        )

        let secretStore = InMemorySecretStore()
        try secretStore.saveSecret("crsr_test", account: provider.secretAccount)

        let client = StubHTTPClient { request in
            if request.url?.path == "/teams/spend" {
                return (
                    Data(
                        """
                        {
                          "teamMemberSpend": [
                            {
                              "userId": "user_123",
                              "spendCents": 1250,
                              "overallSpendCents": 21840,
                              "name": "Dev Example",
                              "email": "dev@example.com",
                              "role": "member",
                              "hardLimitOverrideDollars": 0,
                              "monthlyLimitDollars": 700,
                              "effectivePerUserLimitDollars": 700
                            }
                          ],
                          "subscriptionCycleStart": 1785542400000
                        }
                        """.utf8
                    ),
                    response(for: request)
                )
            }

            if request.url?.path == "/teams/filtered-usage-events" {
                return (
                    Data(
                        """
                        {
                          "usageEvents": [
                            {
                              "timestamp": "1786869600000",
                              "chargedCents": 237
                            }
                          ]
                        }
                        """.utf8
                    ),
                    response(for: request)
                )
            }

            Issue.record("Unexpected request path: \(request.url?.path ?? "<nil>")")
            throw ProviderFailure.network("Unexpected request")
        }

        let snapshot = try await CursorAdminProvider.fetch(
            provider: provider,
            secretStore: secretStore,
            httpClient: client,
            now: Date(timeIntervalSince1970: 1_786_869_600)
        )

        #expect(snapshot.monthlyBudgetUSD == decimal("700"))
        #expect(snapshot.spentUSD == decimal("218.40"))
        #expect(snapshot.remainingUSD == decimal("481.60"))
        #expect(snapshot.spentTodayUSD == decimal("2.37"))
        #expect(snapshot.lastPromptCostUSD == decimal("2.37"))
    }

    @Test
    @MainActor
    func cursorPersonalProviderReadsUsageFromLocalHTML() async throws {
        let html = """
        <html>
        <head><title>Cursor Usage</title></head>
        <body>
          <h1>Usage</h1>
          <div>$9.88 / $200 on-demand usage</div>
          <div>+$63.23 free usage</div>
          <div>Resets 2026-09-15</div>
        </body>
        </html>
        """
        let htmlURL = try writeTemporaryHTML(html)

        var provider = StoredProvider(kind: .cursorPersonal, displayName: "Cursor Personal")
        provider.cursorPersonal = CursorPersonalSettings(
            usagePageURL: htmlURL.absoluteString,
            monthlyBudgetOverrideUSD: 0
        )

        let snapshot = try await CursorPersonalProvider.fetch(
            provider: provider,
            now: Date(timeIntervalSince1970: 1_786_233_600)
        )

        #expect(snapshot.monthlyBudgetUSD == decimal("200"))
        #expect(snapshot.spentUSD == decimal("9.88"))
        #expect(snapshot.remainingUSD == decimal("190.12"))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let cycleEndComponents = calendar.dateComponents(
            [.year, .month, .day],
            from: snapshot.billingCycleEnd
        )
        #expect(cycleEndComponents.year == 2026)
        #expect(cycleEndComponents.month == 9)
        #expect(cycleEndComponents.day == 15)
    }

    @Test
    func cursorPersonalUsageSummaryMapsIncludedBudget() throws {
        let data = Data(
            """
            {
              "billingCycleStart": "2026-08-01T00:00:00.000Z",
              "billingCycleEnd": "2026-09-01T00:00:00.000Z",
              "membershipType": "enterprise",
              "limitType": "team",
              "isUnlimited": false,
              "individualUsage": {
                "overall": {
                  "enabled": true,
                  "used": 34865,
                  "limit": 70000,
                  "remaining": 35135
                }
              },
              "teamUsage": {
                "onDemand": {
                  "enabled": true,
                  "used": 1210,
                  "limit": null,
                  "remaining": null
                }
              }
            }
            """.utf8
        )
        let summary = try JSONDecoder().decode(CursorUsageSummaryResponse.self, from: data)

        let parsed = try CursorPersonalProvider.mapUsageSummary(
            summary,
            budgetOverrideUSD: nil,
            now: Date(timeIntervalSince1970: 1_786_233_600),
            todaySpentUSD: 0,
            lastPromptCostUSD: decimal("4.491684265136719")
        )

        #expect(parsed.monthlyBudgetUSD == decimal("700"))
        #expect(parsed.spentUSD == decimal("348.65"))
        #expect(parsed.remainingUSD == decimal("351.35"))
        #expect(parsed.spentTodayUSD == 0)
        #expect(parsed.lastPromptCostUSD == decimal("4.491684265136719"))
    }

    @Test
    func cursorPersonalBudgetOverrideUsesConfiguredBudgetCycle() throws {
        let data = Data(
            """
            {
              "billingCycleEnd": "2026-09-16T00:00:00.000Z",
              "individualUsage": {
                "overall": {
                  "enabled": true,
                  "used": 37183,
                  "limit": 70000,
                  "remaining": 32817
                }
              }
            }
            """.utf8
        )
        let summary = try JSONDecoder().decode(CursorUsageSummaryResponse.self, from: data)
        let now = utcDate(year: 2026, month: 8, day: 16)

        let parsed = try CursorPersonalProvider.mapUsageSummary(
            summary,
            budgetOverrideUSD: decimal("700"),
            budgetResetDay: 1,
            now: now
        )

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        var settings = GlobalSettings()
        settings.workingDaysPerWeek = 5
        settings.workingWeekSchedule = .sundayStart
        let workingDays = WorkingDayService.remainingWorkingDays(
            from: now,
            until: parsed.billingCycleEnd,
            blockedDays: [],
            settings: settings,
            calendar: calendar
        )
        let perDay = BudgetMath.remainingPerWorkingDay(
            remainingUSD: parsed.remainingUSD,
            workingDaysRemaining: workingDays
        )

        let cycleEndComponents = calendar.dateComponents(
            [.year, .month, .day],
            from: parsed.billingCycleEnd
        )
        #expect(cycleEndComponents.year == 2026)
        #expect(cycleEndComponents.month == 9)
        #expect(cycleEndComponents.day == 1)
        #expect(workingDays == 12)
        #expect(perDay == decimal("27.3475"))
    }

    @Test
    func cursorPersonalDailySpendParserMatchesTodayBucket() {
        let data = Data(
            """
            {
              "data": [
                {
                  "date": "2026-08-15",
                  "spendUSD": 7.25
                },
                {
                  "date": "2026-08-16",
                  "spendUSD": 14.60
                }
              ]
            }
            """.utf8
        )

        let parsed = CursorPersonalProvider.parseTodaySpendResponse(
            data,
            now: utcDate(year: 2026, month: 8, day: 16)
        )

        #expect(parsed == decimal("14.60"))
    }

    @Test
    func cursorPersonalDailySpendParserSumsUsageEvents() {
        let today = utcDate(year: 2026, month: 8, day: 16)
        let data = Data(
            """
            {
              "totalUsageEventsCount": 2,
              "usageEventsDisplay": [
                {
                  "timestamp": "1786838400000",
                  "chargedCents": 125.5
                },
                {
                  "timestamp": "1786842000000",
                  "tokenUsage": { "totalCents": 70 },
                  "cursorTokenFee": 4.5
                }
              ]
            }
            """.utf8
        )

        let parsed = CursorPersonalProvider.parseTodaySpendResponse(data, now: today)
        let pageInfo = CursorPersonalProvider.usageEventPageInfo(data)

        #expect(parsed == decimal("2.00"))
        #expect(pageInfo?.eventCount == 2)
        #expect(pageInfo?.totalEventCount == 2)
    }

    @Test
    func cursorPersonalUsageEventPageRecognizesEmptyToday() {
        let data = Data(
            """
            {
              "totalUsageEventsCount": 0,
              "usageEventsDisplay": []
            }
            """.utf8
        )

        let pageInfo = CursorPersonalProvider.usageEventPageInfo(data)

        #expect(pageInfo?.eventCount == 0)
        #expect(pageInfo?.totalEventCount == 0)
    }

    @Test
    func cursorPersonalUsageEventPageRecognizesEmptyProtobufJSON() {
        let pageInfo = CursorPersonalProvider.usageEventPageInfo(Data("{}".utf8))

        #expect(pageInfo?.eventCount == 0)
        #expect(pageInfo?.totalEventCount == 0)
    }

    @Test
    func cursorPersonalParsesUsageEventScope() {
        let userData = Data(#"{"id":192583298,"sub":"user_example"}"#.utf8)
        let organizationData = Data(
            #"{"organizations":[{"defaultTeamId":6256494,"teams":[{"teamId":6256494}]}]}"#.utf8
        )

        #expect(CursorPersonalProvider.authenticatedUserID(from: userData) == 192_583_298)
        #expect(CursorPersonalProvider.defaultTeamID(from: organizationData) == 6_256_494)
    }

    @Test
    func cursorPersonalLastPromptParserUsesNewestEventCost() {
        let data = Data(
            """
            {
              "usageEventsDisplay": [
                {
                  "timestamp": "1786838400000",
                  "chargedCents": 125.5
                },
                {
                  "timestamp": "1786842000000",
                  "tokenUsage": { "totalCents": 70 },
                  "cursorTokenFee": 4.5
                }
              ]
            }
            """.utf8
        )

        let parsed = CursorPersonalProvider.parseLastPromptCostResponse(data)

        #expect(parsed == decimal("0.745"))
    }

    @Test
    func claudeWeeklyLimitsStaySeparateFromSession() {
        let windows = ClaudePersonalUsageParser.parseUsageWindows(
            from: "Current session\nWeekly limits\nAll models\n72% remaining\nSonnet only\n10% used",
            now: Date()
        )
        #expect(windows.count == 1)
        #expect(windows.first?.kind == .sevenDay)
        #expect(windows.first?.usedPercent == 28)
    }

    @Test
    func cursorPersonalUsageParserSupportsOnDemandHeading() throws {
        let page = CursorDashboardPageSnapshot(
            title: "Usage",
            urlString: "https://cursor.com/dashboard/usage",
            bodyText: """
            Usage
            On-Demand Usage
            $12.40 / $50
            Resets 2026-09-01
            """,
            anchorHrefs: [],
            resourceURLs: [],
            nextDataSample: nil
        )

        let parsed = try CursorPersonalUsageParser.parse(
            page: page,
            now: Date(timeIntervalSince1970: 1_786_233_600),
            budgetOverrideUSD: nil
        )

        #expect(parsed.monthlyBudgetUSD == decimal("50"))
        #expect(parsed.spentUSD == decimal("12.40"))
        #expect(parsed.remainingUSD == decimal("37.60"))
    }

    @Test
    func cursorPersonalUsageParserSupportsCurrentUsageLimitCard() throws {
        let page = CursorDashboardPageSnapshot(
            title: "Usage",
            urlString: "https://cursor.com/dashboard/usage",
            bodyText: """
            Usage
            Monthly spending limit: $50
            Current Usage
            $12.40 of $50 limit
            Resets 2026-09-01
            """,
            anchorHrefs: [],
            resourceURLs: [],
            nextDataSample: nil
        )

        let parsed = try CursorPersonalUsageParser.parse(
            page: page,
            now: Date(timeIntervalSince1970: 1_786_233_600),
            budgetOverrideUSD: nil
        )

        #expect(parsed.monthlyBudgetUSD == decimal("50"))
        #expect(parsed.spentUSD == decimal("12.40"))
        #expect(parsed.remainingUSD == decimal("37.60"))
    }

    @Test
    func claudePersonalUsageParserReadsRollingWindowsAndMemberSpend() throws {
        let now = utcDate(year: 2026, month: 8, day: 17)
        let page = ClaudeDashboardPageSnapshot(
            title: "Usage - Claude",
            urlString: "https://claude.ai/settings/usage",
            bodyText: """
            Usage
            Current session
            27% used
            Resets in 2 hrs 30 mins
            Current week
            All models
            63% used
            Resets on Aug 22, 2026 at 12:00 AM
            Extra usage
            $12.50 of $100 monthly spend limit
            """,
            anchorHrefs: [],
            resourceURLs: [],
            nextDataSample: nil
        )

        let parsed = try ClaudePersonalUsageParser.parse(
            page: page,
            now: now,
            budgetOverrideUSD: nil
        )

        #expect(parsed.usageWindows.count == 2)
        #expect(parsed.usageWindows[0].kind == .fiveHour)
        #expect(parsed.usageWindows[0].usedPercent == decimal("27"))
        #expect(parsed.usageWindows[0].resetsAt == now.addingTimeInterval(9_000))
        #expect(parsed.usageWindows[1].kind == .sevenDay)
        #expect(parsed.usageWindows[1].usedPercent == decimal("63"))
        #expect(parsed.monthlyBudgetUSD == decimal("100"))
        #expect(parsed.spentUSD == decimal("12.50"))
        #expect(parsed.remainingUSD == decimal("87.50"))
    }

    @Test
    func claudePersonalUsageParserSupportsRateWindowsWithoutDollarSpend() throws {
        let page = ClaudeDashboardPageSnapshot(
            title: "Usage - Claude",
            urlString: "https://claude.ai/settings/usage",
            bodyText: """
            Usage
            5-hour window
            Utilization: 18.5%
            Resets in 45 minutes
            7-day window
            41% utilized
            Resets in 4 days
            """,
            anchorHrefs: [],
            resourceURLs: [],
            nextDataSample: nil
        )

        let parsed = try ClaudePersonalUsageParser.parse(
            page: page,
            now: utcDate(year: 2026, month: 8, day: 17),
            budgetOverrideUSD: nil
        )

        #expect(parsed.monthlyBudgetUSD == nil)
        #expect(parsed.remainingUSD == nil)
        #expect(parsed.usageWindows.map(\.usedPercent) == [decimal("18.5"), decimal("41")])
    }

    @Test
    func claudePersonalUsageParserExplainsDisabledMemberAnalytics() {
        let page = ClaudeDashboardPageSnapshot(
            title: "Usage - Claude",
            urlString: "https://claude.ai/settings/usage",
            bodyText: "Member analytics is not enabled. Ask your admin for access.",
            anchorHrefs: [],
            resourceURLs: [],
            nextDataSample: nil
        )

        #expect(throws: ProviderFailure.self) {
            try ClaudePersonalUsageParser.parse(
                page: page,
                now: utcDate(year: 2026, month: 8, day: 17),
                budgetOverrideUSD: nil
            )
        }
    }

    @Test
    func claudePersonalFindsPrivateUsageEndpoint() {
        let page = ClaudeDashboardPageSnapshot(
            title: "New chat - Claude",
            urlString: "https://claude.ai/new#settings/usage",
            bodyText: "Settings",
            anchorHrefs: [],
            resourceURLs: [
                "https://claude.ai/api/organizations/org-test/overage_spend_limit",
                "https://claude.ai/api/organizations/org-test/usage"
            ],
            nextDataSample: nil
        )

        #expect(ClaudePersonalProvider.usageEndpoint(from: page) ==
            "https://claude.ai/api/organizations/org-test/usage")
        #expect(page.looksUsageLike)
    }

    @Test
    func claudeReadinessWaitsForValuesInsteadOfHeadings() {
        var page = ClaudeDashboardPageSnapshot(
            title: "Usage - Claude",
            urlString: "https://claude.ai/settings/usage",
            bodyText: "Usage\nCurrent session\nCurrent week\nMember analytics",
            anchorHrefs: [], resourceURLs: [], nextDataSample: nil
        )
        #expect(!page.looksUsageLike)
        page.bodyText += "\n42% used"
        #expect(page.looksUsageLike)
        page.urlString = "https://claude.ai/login"
        #expect(!page.looksUsageLike)
    }

    @Test
    func claudeReadinessAcceptsOrganizationEndpointBeforeUsageRequest() {
        var page = ClaudeDashboardPageSnapshot(
            title: "Claude", urlString: "https://claude.ai/settings/usage",
            bodyText: "Usage", anchorHrefs: [],
            resourceURLs: ["https://example.com/api/organizations/wrong/settings"],
            nextDataSample: nil
        )
        #expect(ClaudePersonalProvider.usageEndpoint(from: page) == nil)
        #expect(!page.looksUsageLike)
        page.resourceURLs.append("https://claude.ai/api/organizations/org-test/settings")
        #expect(page.looksUsageLike)
        #expect(ClaudePersonalProvider.usageEndpoint(from: page) ==
            "https://claude.ai/api/organizations/org-test/usage")
    }

    @Test
    @MainActor
    func claudeUsagePageWaitsForDelayedUsageAcrossRefreshes() async throws {
        let htmlURL = try writeTemporaryHTML("""
        <html><head><title>Claude Usage</title></head>
        <body>Usage<div>Current session</div><div id="usage"></div>
        <script>
        setTimeout(() => { document.getElementById('usage').textContent = '22% used'; }, 1200);
        </script></body></html>
        """)
        var provider = StoredProvider(kind: .claudePersonal)
        provider.claudePersonal = ClaudePersonalSettings(usagePageURL: htmlURL.absoluteString)
        for _ in 0..<2 {
            let snapshot = try await ClaudePersonalProvider.fetch(provider: provider, now: Date())
            #expect(snapshot.usageWindows.count == 1)
            #expect(snapshot.usageWindows.first?.usedPercent == decimal("22"))
        }
    }

    @Test
    func claudePersonalUsageSummaryMapsRollingWindowsAndSpend() throws {
        let data = Data(
            """
            {
              "five_hour": {
                "utilization": 27.5,
                "resets_at": "2026-08-17T13:00:00.123Z"
              },
              "seven_day": {
                "utilization": 63,
                "resets_at": "2026-08-22T00:00:00Z"
              },
              "spend": {
                "used": { "amount_minor": 1250, "currency": "USD", "exponent": 2 },
                "limit": { "amount_minor": 10000, "currency": "USD", "exponent": 2 },
                "enabled": true
              },
              "member_dashboard_available": true
            }
            """.utf8
        )
        let summary = try JSONDecoder().decode(ClaudePersonalUsageSummaryResponse.self, from: data)

        let parsed = try ClaudePersonalProvider.mapUsageSummary(
            summary,
            budgetOverrideUSD: nil,
            budgetResetDay: 1,
            now: utcDate(year: 2026, month: 8, day: 17)
        )

        #expect(parsed.usageWindows.map(\.usedPercent) == [decimal("27.5"), decimal("63")])
        #expect(parsed.usageWindows[0].resetsAt != nil)
        #expect(parsed.monthlyBudgetUSD == decimal("100"))
        #expect(parsed.spentUSD == decimal("12.50"))
        #expect(parsed.remainingUSD == decimal("87.50"))
    }

    @Test
    func claudePersonalDoesNotRelabelNonUSDCostsAsDollars() throws {
        let data = Data(
            """
            {
              "five_hour": null,
              "seven_day": null,
              "spend": {
                "used": { "amount_minor": 1250, "currency": "EUR", "exponent": 2 },
                "limit": { "amount_minor": 10000, "currency": "EUR", "exponent": 2 },
                "enabled": true
              },
              "member_dashboard_available": true
            }
            """.utf8
        )
        let summary = try JSONDecoder().decode(ClaudePersonalUsageSummaryResponse.self, from: data)

        do {
            _ = try ClaudePersonalProvider.mapUsageSummary(
                summary,
                budgetOverrideUSD: nil,
                budgetResetDay: 1,
                now: utcDate(year: 2026, month: 8, day: 17)
            )
            Issue.record("Expected a non-USD currency failure")
        } catch {
            #expect(error.localizedDescription.contains("EUR"))
            #expect(error.localizedDescription.contains("will not display"))
        }
    }

    @Test
    func claudePersonalUsageSummarySupportsPureUsageBasedAccount() throws {
        let data = Data(
            """
            {
              "five_hour": null,
              "seven_day": null,
              "extra_usage": {
                "is_enabled": true,
                "monthly_limit": 50000,
                "used_credits": 10638,
                "utilization": 21.276,
                "currency": "USD",
                "decimal_places": 2
              },
              "spend": {
                "used": { "amount_minor": 10638, "currency": "USD", "exponent": 2 },
                "limit": { "amount_minor": 50000, "currency": "USD", "exponent": 2 },
                "percent": 21,
                "enabled": true
              },
              "member_dashboard_available": true
            }
            """.utf8
        )
        let summary = try JSONDecoder().decode(ClaudePersonalUsageSummaryResponse.self, from: data)

        let parsed = try ClaudePersonalProvider.mapUsageSummary(
            summary,
            budgetOverrideUSD: nil,
            budgetResetDay: 1,
            now: utcDate(year: 2026, month: 8, day: 17)
        )

        #expect(parsed.usageWindows.isEmpty)
        #expect(parsed.monthlyBudgetUSD == decimal("500"))
        #expect(parsed.spentUSD == decimal("106.38"))
        #expect(parsed.remainingUSD == decimal("393.62"))
    }

    @Test
    @MainActor
    func claudePersonalProviderReadsUsageFromLocalHTML() async throws {
        let html = """
        <html>
        <head><title>Claude Usage</title></head>
        <body>
          <h1>Usage</h1>
          <div>Current session</div><div>22% used</div><div>Resets in 1 hour</div>
          <div>Current week</div><div>All models</div><div>48% used</div><div>Resets in 3 days</div>
        </body>
        </html>
        """
        let htmlURL = try writeTemporaryHTML(html)

        var provider = StoredProvider(kind: .claudePersonal, displayName: "Claude Personal")
        provider.claudePersonal = ClaudePersonalSettings(usagePageURL: htmlURL.absoluteString)

        let snapshot = try await ClaudePersonalProvider.fetch(
            provider: provider,
            now: utcDate(year: 2026, month: 8, day: 17)
        )

        #expect(snapshot.usageWindows.count == 2)
        #expect(snapshot.usageWindows[0].usedPercent == decimal("22"))
        #expect(snapshot.usageWindows[1].usedPercent == decimal("48"))
        #expect(snapshot.monthlyBudgetUSD == nil)
    }

    @Test
    func anthropicAdminProviderParsesMonthlyCost() async throws {
        var provider = StoredProvider(kind: .anthropicAdmin, displayName: "Claude")
        provider.anthropic = AnthropicAdminSettings(
            apiBaseURL: "https://api.anthropic.com",
            workspaceID: "wrkspc_123",
            monthlyBudgetUSD: 500
        )

        let secretStore = InMemorySecretStore()
        try secretStore.saveSecret("sk-ant-admin-test", account: provider.secretAccount)

        let client = StubHTTPClient { request in
            #expect(request.url?.path == "/v1/organizations/cost_report")
            return (
                Data(
                    """
                    {
                      "data": [
                        {
                          "starting_at": "2026-08-01T00:00:00Z",
                          "ending_at": "2026-08-02T00:00:00Z",
                          "results": [
                            {
                              "amount": "12345",
                              "currency": "USD",
                              "description": "Model Usage",
                              "workspace_id": "wrkspc_123"
                            }
                          ]
                        }
                      ],
                      "has_more": false,
                      "next_page": null
                    }
                    """.utf8
                ),
                response(for: request)
            )
        }

        let snapshot = try await AnthropicAdminProvider.fetch(
            provider: provider,
            secretStore: secretStore,
            httpClient: client,
            now: Date(timeIntervalSince1970: 1_786_233_600)
        )

        #expect(snapshot.monthlyBudgetUSD == decimal("500"))
        #expect(snapshot.spentUSD == decimal("123.45"))
        #expect(snapshot.remainingUSD == decimal("376.55"))
        #expect(snapshot.spentTodayUSD == decimal("123.45"))
    }

    @Test
    func customRESTProviderMapsJsonPaths() async throws {
        var provider = StoredProvider(kind: .customREST, displayName: "REST")
        provider.customREST = CustomRESTSettings(
            endpointURL: "https://example.com/usage",
            httpMethod: "GET",
            headerName: "Authorization",
            headerValuePrefix: "Bearer ",
            monthlyBudgetPath: "limits.monthly",
            spentPath: "usage.month.spent",
            spentTodayPath: "usage.today.spent",
            remainingPath: "",
            resetDatePath: "billing.next_reset_at",
            lastPromptCostPath: "usage.last_prompt",
            dateFormat: "iso8601",
            fallbackBillingCycleDay: 1,
            monthlyBudgetOverrideUSD: 0
        )

        let secretStore = InMemorySecretStore()
        try secretStore.saveSecret("token-123", account: provider.secretAccount)

        let client = StubHTTPClient { request in
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer token-123")
            return (
                Data(
                    """
                    {
                      "limits": {
                        "monthly": 900
                      },
                      "usage": {
                        "month": {
                          "spent": 350.25
                        },
                        "today": {
                          "spent": 28.40
                        },
                        "last_prompt": 4.15
                      },
                      "billing": {
                        "next_reset_at": "2026-09-01T00:00:00Z"
                      }
                    }
                    """.utf8
                ),
                response(for: request)
            )
        }

        let snapshot = try await CustomRESTProvider.fetch(
            provider: provider,
            secretStore: secretStore,
            httpClient: client,
            now: Date(timeIntervalSince1970: 1_786_233_600)
        )

        #expect(snapshot.monthlyBudgetUSD == decimal("900"))
        #expect(snapshot.spentUSD == decimal("350.25"))
        #expect(snapshot.remainingUSD == decimal("549.75"))
        #expect(snapshot.spentTodayUSD == decimal("28.40"))
        #expect(snapshot.lastPromptCostUSD == decimal("4.15"))
    }
}

private func response(for request: URLRequest) -> HTTPURLResponse {
    HTTPURLResponse(
        url: request.url ?? URL(string: "https://example.com")!,
        statusCode: 200,
        httpVersion: nil,
        headerFields: nil
    )!
}

private final class InMemorySecretStore: SecretStoring, @unchecked Sendable {
    private var secrets: [String: String] = [:]

    func loadSecret(account: String) -> String? {
        secrets[account]
    }

    func saveSecret(_ secret: String, account: String) throws {
        secrets[account] = secret
    }

    func deleteSecret(account: String) throws {
        secrets.removeValue(forKey: account)
    }
}

private struct StubHTTPClient: HTTPClientProtocol, Sendable {
    let handler: @Sendable (URLRequest) throws -> (Data, HTTPURLResponse)

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try handler(request)
    }
}

@MainActor
private final class MockLaunchAtLoginController: LaunchAtLoginControlling {
    var status: LaunchAtLoginStatus
    private(set) var requestedValues: [Bool] = []

    init(status: LaunchAtLoginStatus) {
        self.status = status
    }

    func setEnabled(_ enabled: Bool) throws {
        requestedValues.append(enabled)
        status = enabled ? .enabled : .disabled
    }

    func openSystemSettings() {}
}

@MainActor
private final class SpyTelemetryReporter: TelemetryReporting {
    struct ConsentUpdate: Equatable {
        let crashReportsEnabled: Bool
        let usageAnalyticsEnabled: Bool
    }

    private(set) var consentUpdates: [ConsentUpdate] = []
    private(set) var events: [TelemetryEvent] = []

    func updateConsent(crashReportsEnabled: Bool, usageAnalyticsEnabled: Bool) {
        consentUpdates.append(
            ConsentUpdate(
                crashReportsEnabled: crashReportsEnabled,
                usageAnalyticsEnabled: usageAnalyticsEnabled
            )
        )
    }

    func track(_ event: TelemetryEvent) {
        events.append(event)
    }

    func recordRefreshFailure(
        providerKind: ProviderKind,
        category: TelemetryFailureCategory,
        attempts: Int
    ) {}
}

private func decimal(_ value: String) -> Decimal {
    Decimal(string: value)!
}

private func writeTemporaryHTML(_ html: String) throws -> URL {
    let directory = FileManager.default.temporaryDirectory
    let url = directory.appending(path: UUID().uuidString).appendingPathExtension("html")
    try html.write(to: url, atomically: true, encoding: .utf8)
    return url
}

private func utcDate(year: Int, month: Int, day: Int) -> Date {
    var components = DateComponents()
    components.calendar = Calendar(identifier: .gregorian)
    components.timeZone = TimeZone(secondsFromGMT: 0)
    components.year = year
    components.month = month
    components.day = day
    return components.date!
}

private actor SuspendedHTTPClient: HTTPClientProtocol {
    private let fail: Bool
    private(set) var requestCount = 0

    init(fail: Bool = false) { self.fail = fail }

    private var pending: CheckedContinuation<Void, Never>?
    private var started: CheckedContinuation<Void, Never>?

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        requestCount += 1
        await withCheckedContinuation { continuation in
            pending = continuation
            started?.resume()
            started = nil
        }
        if fail { throw ProviderFailure.network("Temporary failure") }
        return (Data(#"{"spent":100,"budget":700}"#.utf8), response(for: request))
    }

    func waitUntilStarted() async {
        if pending != nil { return }
        await withCheckedContinuation { started = $0 }
    }

    func finish() {
        pending?.resume()
        pending = nil
    }
}

// Opt-in native layout check and screenshots, using an isolated configuration.
// USAGEBEACON_UI_CAPTURE_DIR=/tmp/beacon-ui swift test --filter menuLayoutCapture
extension UsageBeaconAppTests {
    @Test @MainActor
    func menuLayoutCapture() async throws {
        guard let path = ProcessInfo.processInfo.environment["USAGEBEACON_UI_CAPTURE_DIR"] else { return }
        let directory = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let store = ConfigurationStore(fileURL: directory.appendingPathComponent("fixture.json"))
        var config = AppConfiguration.empty
        config.settings.showFloatingHUD = false
        config.settings.crashReportingEnabled = false
        config.settings.useCalendarAdjustments = false
        config.settings.telemetryDisclosureAcknowledged = true
        config.providers = (1...4).map { index in
            var provider = StoredProvider(kind: .manual)
            provider.displayName = "Example provider \(index)"
            return provider
        }
        try store.save(config)
        let model = AppModel(configurationStore: store, secretStore: InMemorySecretStore(),
                             launchAtLoginController: MockLaunchAtLoginController(status: .disabled),
                             telemetry: SpyTelemetryReporter(), widgetPublisher: { _ in }, autoStart: false)
        await model.performRefreshAll(force: true)
        for dark in [false, true] {
        for page in SettingsView.Page.allCases {
            let host = NSHostingView(rootView: SettingsView(model: model, updater: UpdaterController(startUpdater: false), selectedPage: page).preferredColorScheme(dark ? .dark : .light))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 980, height: 680), styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView = host
            window.setContentSize(NSSize(width: 980, height: 680))
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(200))
            let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            try #require(rep.representation(using: .png, properties: [:])).write(to: directory.appendingPathComponent("settings-\(page.id)-\(dark ? "dark" : "light").png"))
            window.contentView = nil
        }
        }
        for dark in [false, true] {
            let host = NSHostingView(rootView: MenuBarRootView(model: model).preferredColorScheme(dark ? .dark : .light))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 620),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView = host
            window.setContentSize(host.fittingSize)
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(300))
            var pendingViews: [NSView] = [host]
            var scrollView: NSScrollView?
            while let view = pendingViews.popLast() {
                if let candidate = view as? NSScrollView {
                    scrollView = candidate
                    break
                }
                pendingViews.append(contentsOf: view.subviews)
            }
            let scroll = try #require(scrollView)
            #expect(scroll.contentView.bounds.height > 250)
            let document = try #require(scroll.documentView)
            #expect(document.bounds.height > scroll.contentView.bounds.height)
            for bottom in [false, true] {
                if bottom {
                    scroll.contentView.scroll(to: NSPoint(x: 0, y: document.bounds.height - scroll.contentView.bounds.height))
                    scroll.reflectScrolledClipView(scroll.contentView)
                    #expect(scroll.contentView.bounds.minY > 0)
                }
                host.layoutSubtreeIfNeeded()
                let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: rep)
                let data = try #require(rep.representation(using: .png, properties: [:]))
                try data.write(to: directory.appendingPathComponent("menu-\(dark ? "dark" : "light")-\(bottom ? "bottom" : "top").png"))
            }
            window.contentView = nil
        }
    }
}


extension UsageBeaconAppTests {
    @Test @MainActor
    func surfaceLayoutCapture() async throws {
        guard let path = ProcessInfo.processInfo.environment["USAGEBEACON_UI_CAPTURE_DIR"] else { return }
        let directory = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        func capture<V: View>(_ view: V, name: String, size: NSSize) async throws {
            let host = NSHostingView(rootView: view)
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView = host
            window.setContentSize(size)
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(200))
            let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            try #require(rep.representation(using: .png, properties: [:])).write(to: directory.appendingPathComponent(name + ".png"))
            window.contentView = nil
        }
        let store = ConfigurationStore(fileURL: directory.appendingPathComponent("surface-fixture.json"))
        var config = AppConfiguration.empty
        let provider = StoredProvider(kind: .manual, displayName: "Personal budget")
        config.providers = [provider]
        config.settings.showFloatingHUD = false
        try store.save(config)
        let model = AppModel(configurationStore: store, secretStore: InMemorySecretStore(),
            launchAtLoginController: MockLaunchAtLoginController(status: .disabled),
            telemetry: SpyTelemetryReporter(), widgetPublisher: { _ in }, autoStart: false)
        await model.performRefreshAll(force: true)
        try await capture(ScrollView {
            ProviderEditorView(model: model, provider: .constant(provider), snapshot: model.orderedSnapshots.first, isExpanded: true)
                .padding(16)
        }.preferredColorScheme(.light), name: "provider-expanded", size: NSSize(width: 660, height: 920))
        let good = UsageBeaconWidgetProvider(id: UUID(), name: "Cursor Personal", sourceName: "Cursor",
            primaryValue: "$482 left", secondaryValue: "$21 today", remainingUSD: 482,
            spentTodayUSD: 21, perWorkingDayUSD: 26, utilization: 0.31, hasError: false)
        let failed = UsageBeaconWidgetProvider(id: UUID(), name: "Claude Personal", sourceName: "Claude",
            primaryValue: "Needs attention", secondaryValue: "Open UsageBeacon to reconnect", remainingUSD: 495,
            spentTodayUSD: nil, perWorkingDayUSD: nil, utilization: 0.4, hasError: true)
        for (family, size, label) in [(WidgetFamily.systemSmall, NSSize(width: 170, height: 170), "small"),
                                      (.systemMedium, NSSize(width: 360, height: 170), "medium"),
                                      (.systemLarge, NSSize(width: 360, height: 380), "large")] {
            let snapshot = UsageBeaconWidgetSnapshot(providers: [good, failed])
            let view = UsageBeaconWidgetView(entry: UsageBeaconEntry(date: Date(), snapshot: snapshot))
                .content(snapshot, family: family)
                .padding(16)
                .background(Color(red: 0.08, green: 0.12, blue: 0.20))
            try await capture(view, name: "widget-" + label, size: size)
            let healthy = UsageBeaconWidgetSnapshot(providers: (1...6).map { index in
                UsageBeaconWidgetProvider(id: UUID(), name: "Provider \(index)", sourceName: "Manual",
                    primaryValue: "$482 left", secondaryValue: "$21 today", remainingUSD: 482,
                    spentTodayUSD: 21, perWorkingDayUSD: 26, utilization: 0.31, hasError: false)
            })
            try await capture(UsageBeaconWidgetView(entry: UsageBeaconEntry(date: Date(), snapshot: healthy))
                .content(healthy, family: family).padding(16)
                .background(Color(red: 0.08, green: 0.12, blue: 0.20)),
                name: "widget-" + label + "-six-sources", size: size)
        }
        var first = ProviderSnapshotState.placeholder(from: StoredProvider(kind: .manual, displayName: "Cursor Personal"))
        first.remainingUSD = 482
        first.monthlyBudgetUSD = 700
        first.spentUSD = 218
        var second = ProviderSnapshotState.placeholder(from: StoredProvider(kind: .claudePersonal, displayName: "Claude Personal"))
        second.errorMessage = "UsageBeacon could not read Claude usage from Settings → Usage. Open Settings to check the connection."
        let hudState = FloatingHUDState()
        hudState.isExpanded = true
        hudState.selectedProviderID = second.id
        try await capture(FloatingHUDView(snapshots: [first, second], state: hudState, appearance: .dark, onExpansionChange: { _ in })
            .preferredColorScheme(.dark), name: "hud-error", size: NSSize(width: 250, height: 208))
    }
}
