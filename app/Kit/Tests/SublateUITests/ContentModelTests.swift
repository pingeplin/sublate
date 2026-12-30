import SublateCore
import Foundation
import Testing

@testable import SublateUI

@MainActor
struct ContentModelTests {
    let backend = FakeBackend()
    let model: ContentModel

    init() {
        model = ContentModel(backend: backend, outputDirectory: URL(filePath: "/out"))
    }

    private func fetched() async -> ContentModel {
        model.urlText = "https://example.com/watch?v=abc"
        await model.fetchMetadata()
        return model
    }

    @Test func startLoadsTheTargetLanguages() {
        model.start()

        #expect(model.languages == FakeBackend.languages)
        #expect(model.targetCode == "zh-TW")
        #expect(model.status == .idle)
    }

    @Test func fetchCannotStartWithoutAURL() {
        #expect(!model.canFetch)
        model.urlText = "  \n"
        #expect(!model.canFetch)
        model.urlText = "https://example.com"
        #expect(model.canFetch)
    }

    @Test func fetchShowsTheVideoAndSelectsItsFirstTrack() async {
        let model = await fetched()

        #expect(backend.fetchedURLs == ["https://example.com/watch?v=abc"])
        #expect(model.video == .sample())
        #expect(model.sourceTrack == VideoMetadata.english)
        #expect(model.status == .idle)
        #expect(!model.isBusy)
    }

    @Test func fetchWithoutSubtitlesLeavesNoTrackSelected() async {
        backend.metadata = .success(.sample(subtitles: []))

        let model = await fetched()

        #expect(model.sourceTrack == nil)
    }

    @Test func fetchFailureHidesTheVideoAndShowsTheBackendMessage() async {
        _ = await fetched()
        backend.metadata = .failure(.Failed(message: "yt-dlp failed: boom"))

        await model.fetchMetadata()

        #expect(model.video == nil)
        #expect(model.status == .failure("yt-dlp failed: boom"))
        #expect(!model.isBusy)
    }

    @Test func fetchClearsThePreviousJob() async {
        let model = await fetched()
        await model.getContent()

        await model.fetchMetadata()

        #expect(model.files.isEmpty)
        #expect(model.progress == nil)
    }

    @Test func getContentDoesNothingBeforeAFetch() async {
        await model.getContent()

        #expect(backend.videoRequests.isEmpty)
        #expect(backend.subtitleRequests.isEmpty)
        #expect(model.progress == nil)
    }

    @Test func getContentDownloadsTheVideoAndTranslatesTheSelectedTrack() async {
        let model = await fetched()
        model.sourceTrack = VideoMetadata.koreanAuto
        model.targetCode = "en"
        let video = VideoRef(url: "https://example.com/watch?v=abc", id: "abc", title: "Title", heights: [1080, 720, 360])

        await model.getContent()

        #expect(backend.videoRequests == [.init(video: video, outDir: "/out")])
        #expect(backend.subtitleRequests == [
            .init(video: video, outDir: "/out", track: VideoMetadata.koreanAuto, target: "en"),
        ])
        #expect(model.status == .info("Done."))
        #expect(!model.isBusy)
    }

    @Test func getContentListsEveryWrittenFile() async {
        let model = await fetched()

        await model.getContent()

        #expect(Set(model.files) == [
            OutputFile(label: "Video", url: URL(filePath: "/out/Title [abc].mp4")),
            OutputFile(label: "Source subtitle (en)", url: URL(filePath: "/out/Title [abc].en.srt")),
            OutputFile(label: "Translated subtitle (zh-TW, 2 cues)", url: URL(filePath: "/out/Title [abc].zh-TW.srt")),
        ])
    }

    @Test func getContentEndsOnTheLastReportedProgress() async {
        let model = await fetched()

        await model.getContent()

        #expect(model.progress == JobProgress(video: .downloaded, subtitles: .translating(done: 2, total: 2)))
    }

    @Test func subtitlesOnlySkipsTheVideo() async {
        let model = await fetched()
        model.content = .subtitles

        await model.getContent()

        #expect(backend.videoRequests.isEmpty)
        #expect(model.progress?.video == nil)
        #expect(model.files.map(\.label) == ["Source subtitle (en)", "Translated subtitle (zh-TW, 2 cues)"])
    }

    @Test func getContentCapsTheVideoAtTheChosenHeight() async {
        let model = await fetched()
        model.maxHeight = 720

        await model.getContent()

        #expect(backend.videoRequests.map(\.maxHeight) == [720])
    }

    @Test func getContentDownloadsTheChosenFormat() async {
        let model = await fetched()
        model.videoFormat = .appleCompatible

        await model.getContent()

        #expect(backend.videoRequests.map(\.format) == [.appleCompatible])
    }

    @Test func theVideoRowShowsTheLastSnapshotTheBackendSent() async {
        let model = await fetched()
        model.content = .video
        let converting = VideoProgress.steps((.videoWithAudio, .done), (.finishing, .done), (.converting, .running(percent: 40, bytes: nil)))
        backend.videoProgress = [.downloading, converting]

        await model.getContent()

        #expect(model.progress?.video == converting)
    }

    @Test func theVideoRowIsPreparingUntilTheBackendNamesTheSteps() async {
        let model = await fetched()
        model.content = .video
        backend.videoProgress = []
        var shown: VideoProgressDisplay?
        backend.duringVideoDownload = { [model] in
            shown = model.videoDisplay
        }

        await model.getContent()

        #expect(shown?.title == "Preparing…")
        #expect(shown?.fraction == nil)
    }

    @Test func aVideoThatFailsBeforeItsStepsAreKnownShowsStoppedWhileTheSubtitlesGoOn() async {
        let model = await fetched()
        backend.videoProgress = []
        backend.video = .failure(.Failed(message: "Unsupported URL"))
        var shown: VideoProgressDisplay?
        var jobBusy = false
        backend.duringSubtitles = { [model] in
            var yields = 0
            while model.isDownloadingVideo && yields < 100 {
                yields += 1
                await Task.yield()
            }
            jobBusy = model.isBusy
            shown = model.videoDisplay
        }

        await model.getContent()

        #expect(jobBusy)
        #expect(shown?.title == "Stopped")
        #expect(model.status == .failure("Unsupported URL"))
    }

    @Test func fetchingAgainDoesNotRestartAStoppedVideoRow() async {
        let model = await fetched()
        model.content = .video
        backend.videoProgress = []
        backend.video = .failure(.Failed(message: "Unsupported URL"))
        await model.getContent()
        var shown: VideoProgressDisplay?
        backend.duringFetch = { [model] in shown = model.videoDisplay }

        await model.fetchMetadata()

        #expect(shown?.title == "Stopped")
    }

    @Test func aFailedStepStaysOnTheVideoRowAndTheErrorReachesTheStatus() async {
        let model = await fetched()
        model.content = .video
        let failed = VideoProgress.steps((.videoWithAudio, .done), (.finishing, .done), (.converting, .failed(percent: 40, bytes: nil)))
        backend.videoProgress = [failed]
        backend.video = .failure(.Failed(message: "no encoder"))

        await model.getContent()

        #expect(model.progress?.video == failed)
        #expect(model.status == .failure("no encoder"))
    }

    @Test func fetchKeepsTheChosenFormat() async {
        let model = await fetched()
        model.videoFormat = .appleCompatible

        await model.fetchMetadata()

        #expect(model.videoFormat == .appleCompatible)
    }

    @Test func fetchResetsTheResolutionToTheBest() async {
        let model = await fetched()
        model.maxHeight = 720

        await model.fetchMetadata()

        #expect(model.maxHeight == nil)
    }

    @Test func videoOnlySkipsTheSubtitles() async {
        let model = await fetched()
        model.content = .video

        await model.getContent()

        #expect(backend.subtitleRequests.isEmpty)
        #expect(model.progress == JobProgress(video: .downloaded, subtitles: nil))
        #expect(model.files.map(\.label) == ["Video"])
        #expect(model.status == .info("Done."))
    }

    @Test func subtitlesOnlyCannotStartWithoutATrack() async {
        backend.metadata = .success(.sample(subtitles: []))
        let model = await fetched()
        #expect(model.canGetContent)

        model.content = .subtitles
        #expect(!model.canGetContent)
        await model.getContent()

        #expect(backend.videoRequests.isEmpty)
        #expect(model.progress == nil)
    }

    @Test func getContentCannotStartBeforeAFetch() {
        #expect(!model.canGetContent)
    }

    @Test func getContentWithoutATrackOnlyDownloadsTheVideo() async {
        backend.metadata = .success(.sample(subtitles: []))
        let model = await fetched()

        await model.getContent()

        #expect(backend.subtitleRequests.isEmpty)
        #expect(model.progress?.subtitles == .unavailable)
        #expect(model.files.map(\.label) == ["Video"])
        #expect(model.status == .info("Done."))
    }

    @Test func oneFailingJobDoesNotStopTheOther() async {
        backend.video = .failure(.Failed(message: "yt-dlp failed: no formats"))
        let model = await fetched()

        await model.getContent()

        #expect(model.status == .failure("yt-dlp failed: no formats"))
        #expect(model.files.map(\.label) == ["Source subtitle (en)", "Translated subtitle (zh-TW, 2 cues)"])
    }

    @Test func everyFailureIsReported() async {
        backend.video = .failure(.Failed(message: "yt-dlp failed: no formats"))
        backend.subtitles = .failure(.Failed(message: "Claude API error: overloaded"))
        let model = await fetched()

        await model.getContent()

        #expect(model.status == .failure("yt-dlp failed: no formats\nClaude API error: overloaded"))
        #expect(model.files.isEmpty)
    }

    @Test func retryRepeatsOnlyTheFailedTranslationAndKeepsTheVideo() async {
        backend.subtitles = .failure(.Failed(message: "authentication failed: log in again"))
        let model = await fetched()
        await model.getContent()
        #expect(model.canRetry)

        backend.subtitles = .success(
            SubtitleFiles(sourcePath: "/out/a.en.srt", translatedPath: "/out/a.zh-TW.srt", cueCount: 2)
        )
        await model.retry()

        #expect(backend.videoRequests.count == 1)
        #expect(backend.subtitleRequests.count == 2)
        #expect(model.files.map(\.label) == ["Video", "Source subtitle (en)", "Translated subtitle (zh-TW, 2 cues)"])
        #expect(model.progress == JobProgress(video: .downloaded, subtitles: .translating(done: 2, total: 2)))
        #expect(model.status == .info("Done."))
        #expect(!model.canRetry)
    }

    @Test func retryRepeatsOnlyTheFailedVideo() async {
        backend.video = .failure(.Failed(message: "yt-dlp failed: timeout"))
        let model = await fetched()
        await model.getContent()

        await model.retry()

        #expect(backend.videoRequests.count == 2)
        #expect(backend.subtitleRequests.count == 1)
        #expect(model.canRetry)
    }

    @Test func retryKeepsTheOptionsOfTheFailedJob() async {
        backend.subtitles = .failure(.Failed(message: "Claude API error: overloaded"))
        let model = await fetched()
        await model.getContent()
        model.targetCode = "en"
        model.sourceTrack = VideoMetadata.koreanAuto
        model.outputDirectory = URL(filePath: "/elsewhere")

        await model.retry()

        #expect(backend.subtitleRequests.count == 2)
        #expect(backend.subtitleRequests.first == backend.subtitleRequests.last)
    }

    @Test func thereIsNothingToRetryUntilAJobFails() async {
        let model = await fetched()
        #expect(!model.canRetry)

        await model.getContent()
        #expect(!model.canRetry)
        await model.retry()

        #expect(backend.videoRequests.count == 1)
    }

    @Test func fetchingAnotherVideoDropsTheFailedJob() async {
        backend.video = .failure(.Failed(message: "yt-dlp failed: timeout"))
        let model = await fetched()
        await model.getContent()

        await model.fetchMetadata()

        #expect(!model.canRetry)
    }
}
