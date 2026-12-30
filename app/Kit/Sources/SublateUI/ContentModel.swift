import SublateCore
import Foundation
import Observation

@MainActor
@Observable
public final class ContentModel: JobActivity {
    static let defaultTarget = "zh-TW"
    static let outputFolder = "Sublate"

    var urlText = ""
    var sourceTrack: SubtitleTrack?
    var targetCode = ContentModel.defaultTarget
    var outputDirectory: URL
    var content = ContentChoice.videoAndSubtitles
    /// `nil` takes the best the video offers.
    var maxHeight: UInt32?
    /// Kept across videos, unlike `maxHeight`, whose choices belong to one video.
    var videoFormat = VideoFormat.bestQuality

    private(set) var status = Status.idle
    private(set) var languages: [TargetLanguage] = []
    private(set) var video: VideoMetadata?
    private(set) var progress: JobProgress?
    private(set) var files: [OutputFile] = []
    private(set) var isBusy = false
    /// Only the video download, which can end before or after the subtitles.
    private(set) var isDownloadingVideo = false

    /// What the video row shows; `nil` when the job has no video.
    var videoDisplay: VideoProgressDisplay? {
        progress?.video.map { VideoProgressDisplay($0, jobRunning: isDownloadingVideo) }
    }

    /// The part of the last job that failed.
    private var unfinished: ContentJob?

    private let backend: any ContentBackend

    init(backend: any ContentBackend, outputDirectory: URL) {
        self.backend = backend
        self.outputDirectory = outputDirectory
    }

    var canFetch: Bool {
        !isBusy && !urlText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Subtitles alone need a track to translate.
    var canGetContent: Bool {
        !isBusy && video != nil && (content.includesVideo || sourceTrack != nil)
    }

    var canRetry: Bool {
        !isBusy && unfinished != nil
    }

    func start() {
        languages = backend.targetLanguages()
    }

    func fetchMetadata() async {
        isBusy = true
        defer { isBusy = false }
        unfinished = nil
        status = .info("Fetching metadata…")
        do {
            let fetched = try await backend.fetchMetadata(url: urlText)
            video = fetched
            sourceTrack = fetched.subtitles.first
            maxHeight = nil
            files = []
            progress = nil
            status = .idle
        } catch {
            video = nil
            status = .failure(error.userMessage)
        }
    }

    func getContent() async {
        guard canGetContent, let video else { return }
        let track = content.includesSubtitles ? sourceTrack : nil
        files = []
        progress = JobProgress(
            video: nil,
            subtitles: content.includesSubtitles && track == nil ? .unavailable : nil
        )
        await run(ContentJob(
            video: video.reference,
            directory: outputDirectory.filePath,
            download: content.includesVideo ? .init(maxHeight: maxHeight, format: videoFormat) : nil,
            translation: track.map { .init(track: $0, target: targetCode) }
        ))
    }

    /// Repeats only what failed, as it was first asked for; what succeeded is kept.
    func retry() async {
        guard canRetry, let unfinished else { return }
        await run(unfinished)
    }

    /// Downloads the video and translates the subtitle side by side, each only when it is part
    /// of the job; one failing doesn't stop the other.
    private func run(_ job: ContentJob) async {
        isBusy = true
        defer { isBusy = false }
        unfinished = nil
        status = .info("Working…")
        if job.download != nil { progress?.video = VideoProgress(steps: []) }
        if job.translation != nil { progress?.subtitles = .downloading }

        async let videoFailure = failure {
            if let download = job.download { try await downloadVideo(job.video, download, to: job.directory) }
        }
        async let subtitleFailure = failure {
            if let translation = job.translation {
                try await translateSubtitles(job.video, translation, to: job.directory)
            }
        }
        let (videoError, subtitleError) = await (videoFailure, subtitleFailure)

        var remaining = job
        if videoError == nil { remaining.download = nil }
        if subtitleError == nil { remaining.translation = nil }
        unfinished = remaining.isEmpty ? nil : remaining
        let failures = [videoError, subtitleError].compactMap { $0 }
        status = failures.isEmpty ? .info("Done.") : .failure(failures.joined(separator: "\n"))
    }

    private func downloadVideo(_ video: VideoRef, _ download: ContentJob.Download, to directory: String) async throws {
        isDownloadingVideo = true
        defer { isDownloadingVideo = false }
        let path = try await tracking({ self.progress?.video = $0 }) { [backend] channel in
            try await backend.downloadVideo(
                video: video,
                outDir: directory,
                maxHeight: download.maxHeight,
                format: download.format,
                listener: channel
            )
        }
        files.append(OutputFile(label: "Video", url: URL(filePath: path)))
    }

    private func translateSubtitles(
        _ video: VideoRef,
        _ translation: ContentJob.Translation,
        to directory: String
    ) async throws {
        let (track, target) = (translation.track, translation.target)
        let output = try await tracking({ self.progress?.subtitles = $0 }) { [backend] channel in
            try await backend.translateSubtitles(
                video: video, outDir: directory, track: track, target: target, listener: channel
            )
        }
        files.append(OutputFile(label: "Source subtitle (\(track.code))", url: URL(filePath: output.sourcePath)))
        files.append(OutputFile(
            label: "Translated subtitle (\(target), \(output.cueCount) cues)",
            url: URL(filePath: output.translatedPath)
        ))
    }

    private func failure(of job: () async throws -> Void) async -> String? {
        do {
            try await job()
            return nil
        } catch {
            return error.userMessage
        }
    }
}
