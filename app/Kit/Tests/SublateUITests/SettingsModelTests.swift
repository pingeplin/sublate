import SublateCore
import Foundation
import Security
import Testing

@testable import SublateUI

@MainActor
struct SettingsModelTests {
    let backend = FakeBackend()
    let keyStore = FakeKeyStore()
    let profileStore = FakeProfileStore()
    let model: SettingsModel

    init() {
        model = SettingsModel(backend: backend, keyStore: keyStore, profileStore: profileStore)
    }

    @Test func startHandsTheSavedKeyToTheBackend() async {
        keyStore.key = "sk-ant-saved"

        await model.start()

        #expect(backend.apiKey == "sk-ant-saved")
        #expect(model.hasSavedKey)
        #expect(model.credential == .available(source: "your saved API key"))
        #expect(model.status == .idle)
    }

    @Test func startWithoutASavedKeyFallsBackToTheShell() async {
        await model.start()

        #expect(backend.apiKey == nil)
        #expect(!model.hasSavedKey)
        #expect(model.credential == .available(source: "the active ant profile"))
    }

    @Test func startWithoutAnyCredentialAsksForAKey() async {
        backend.shellCredential = nil

        await model.start()

        #expect(model.credential == .missing)
        #expect(model.credential.subtitle == "Add an Anthropic API key in Settings (⌘,)")
        #expect(model.status == .idle)
    }

    @Test func startReportsAnUnreadableKeychainAndStillResolvesACredential() async {
        keyStore.failure = KeychainError(status: errSecAuthFailed)

        await model.start()

        #expect(model.status == .failure(KeychainError(status: errSecAuthFailed).localizedDescription))
        #expect(model.credential == .available(source: "the active ant profile"))
    }

    @Test func startSwitchesToANewerYtdlpWithoutForcingACheck() async {
        await model.start()

        #expect(backend.updateRequests == [false])
        #expect(model.ytdlp == .installed(version: "2026.09.02"))
        #expect(!model.isUpdating)
        #expect(model.ytdlpStatus == .idle)
    }

    @Test func startWithoutYtdlpLeavesTheDownloadToTheUser() async {
        backend.installedYtdlp = .success(nil)

        await model.start()

        #expect(model.ytdlp == .missing)
        #expect(model.ytdlpStatus == .idle)
    }

    @Test func downloadingInstallsTheLatestYtdlp() async {
        backend.installedYtdlp = .success(nil)
        await model.start()

        await model.installLatestYtdlp()

        #expect(backend.updateRequests == [false, true])
        #expect(model.ytdlp == .installed(version: "2026.09.02"))
        #expect(model.ytdlpStatus == .info("yt-dlp is up to date."))
    }

    @Test func aFailedDownloadIsReportedAndYtdlpStaysMissing() async {
        backend.installedYtdlp = .success(nil)
        backend.latestYtdlp = .failure(.Failed(message: "yt-dlp update failed: offline"))

        await model.installLatestYtdlp()

        #expect(model.ytdlp == .missing)
        #expect(model.ytdlpStatus == .failure("yt-dlp update failed: offline"))
    }

    @Test func aFailedRoutineUpdateKeepsTheInstalledVersionQuietly() async {
        backend.latestYtdlp = .failure(.Failed(message: "yt-dlp update failed: offline"))

        await model.start()

        #expect(model.ytdlp == .installed(version: "2026.08.19"))
        #expect(model.ytdlpStatus == .idle)
    }

    @Test func anUnusableInstallationIsReportedAtStart() async {
        backend.installedYtdlp = .failure(.Failed(message: "the app's bundled tools are unusable: deno is missing"))

        await model.start()

        #expect(model.ytdlp == .checking)
        #expect(model.ytdlpStatus == .failure("the app's bundled tools are unusable: deno is missing"))
    }

    @Test func checkingForUpdatesForcesTheCheckAndReportsBack() async {
        await model.installLatestYtdlp()

        #expect(backend.updateRequests == [true])
        #expect(model.ytdlp == .installed(version: "2026.09.02"))
        #expect(model.ytdlpStatus == .info("yt-dlp is up to date."))
    }

    @Test func aFailedRequestedUpdateIsReported() async {
        backend.latestYtdlp = .failure(.Failed(message: "yt-dlp update failed: offline"))

        await model.installLatestYtdlp()

        #expect(model.ytdlp == .installed(version: "2026.08.19"))
        #expect(model.ytdlpStatus == .failure("yt-dlp update failed: offline"))
    }

    @Test func clearingDataLeavesYtdlpToBeDownloadedAgainAndKeepsTheKey() async {
        keyStore.key = "sk-ant-saved"
        await model.start()

        await model.clearData()

        #expect(backend.clearRequests == 1)
        #expect(model.ytdlp == .missing)
        #expect(model.status == .idle)
        #expect(keyStore.key == "sk-ant-saved")
        #expect(model.hasSavedKey)
    }

    @Test func aFailedClearIsReported() async {
        backend.clearing = .failure(.Failed(message: "I/O error: permission denied"))
        await model.start()

        await model.clearData()

        #expect(model.ytdlp == .installed(version: "2026.09.02"))
        #expect(model.status == .failure("I/O error: permission denied"))
    }

    @Test func clearingDataDropsTheLastYtdlpReport() async {
        await model.installLatestYtdlp()

        await model.clearData()

        #expect(model.ytdlpStatus == .idle)
    }

    @Test func aKeyFailureIsNotReportedUnderYtdlp() async {
        keyStore.failure = KeychainError(status: errSecAuthFailed)

        await model.start()

        #expect(model.ytdlpStatus == .idle)
    }

    @Test func savingStoresTheTrimmedKeyAndClearsTheField() async {
        model.apiKeyDraft = "  sk-ant-new\n"
        #expect(model.canSaveKey)

        await model.saveKey()

        #expect(keyStore.key == "sk-ant-new")
        #expect(backend.apiKey == "sk-ant-new")
        #expect(model.apiKeyDraft.isEmpty)
        #expect(model.hasSavedKey)
        #expect(model.credential == .available(source: "your saved API key"))
    }

    @Test func aBlankKeyCannotBeSaved() {
        model.apiKeyDraft = "  \n"
        #expect(!model.canSaveKey)
    }

    @Test func aKeyTheKeychainRejectsIsNotUsed() async {
        keyStore.failure = KeychainError(status: errSecAuthFailed)
        model.apiKeyDraft = "sk-ant-new"

        await model.saveKey()

        #expect(backend.apiKey == nil)
        #expect(!model.hasSavedKey)
        #expect(model.apiKeyDraft == "sk-ant-new")
        #expect(model.status == .failure(KeychainError(status: errSecAuthFailed).localizedDescription))
    }

    @Test func removingTheKeyFallsBackToTheShell() async {
        keyStore.key = "sk-ant-saved"
        await model.start()

        await model.removeKey()

        #expect(keyStore.key == nil)
        #expect(backend.apiKey == nil)
        #expect(!model.hasSavedKey)
        #expect(model.credential == .available(source: "the active ant profile"))
    }

    @Test func startHandsTheStoredProfileToTheBackendBeforeItAsksForTheCredential() async {
        profileStore.name = "work"

        await model.start()

        #expect(backend.antProfile == "work")
        #expect(model.antProfile == "work")
        #expect(model.credential == .available(source: "ant profile 'work'"))
    }

    @Test func choosingAProfileStoresItAndUsesItAtOnce() async {
        await model.start()

        await model.choose(antProfile: "work")

        #expect(profileStore.name == "work")
        #expect(backend.antProfile == "work")
        #expect(model.antProfile == "work")
        #expect(model.credential == .available(source: "ant profile 'work'"))
    }

    @Test func choosingNoProfileGoesBackToTheActiveOne() async {
        profileStore.name = "work"
        await model.start()

        await model.choose(antProfile: nil)

        #expect(profileStore.name == nil)
        #expect(backend.antProfile == nil)
        #expect(model.antProfile == nil)
        #expect(model.credential == .available(source: "the active ant profile"))
    }

    @Test func aSavedKeyStaysInUseWhenAProfileIsChosen() async {
        keyStore.key = "sk-ant-saved"
        await model.start()

        await model.choose(antProfile: "work")

        #expect(backend.antProfile == "work")
        #expect(model.credential == .available(source: "your saved API key"))
    }

    @Test func aProfileAddedInTheTerminalCanBeChosenAfterARefresh() async {
        await model.refreshAntProfiles()
        #expect(model.antProfileChoices == ["default", "work"])

        backend.listedAntProfiles.append("new")
        await model.refreshAntProfiles()

        #expect(model.antProfileChoices == ["default", "work", "new"])
    }

    @Test func theChosenProfileStaysAChoiceWhenAntDoesNotListIt() async {
        profileStore.name = "gone"
        await model.start()
        await model.refreshAntProfiles()

        #expect(model.antProfileChoices == ["default", "work", "gone"])
    }

    @Test func theProfileIsOfferedOnlyWhenThereIsOneToChoose() async {
        await model.start()
        #expect(model.offersAntProfile)

        backend.listedAntProfiles = []
        await model.refreshAntProfiles()
        #expect(!model.offersAntProfile)
    }

    @Test func aStoredProfileCanStillBeClearedWithoutAnt() async {
        backend.listedAntProfiles = []
        profileStore.name = "work"

        await model.start()

        #expect(model.offersAntProfile)
        #expect(model.antProfileChoices == ["work"])
    }
}
