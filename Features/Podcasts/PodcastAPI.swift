import Foundation

nonisolated protocol PodcastServing: Sendable {
    func access(config: HttpSyncConfig) async throws -> Bool
    func catalogue(config: HttpSyncConfig) async throws -> PodcastCatalogue
    func prepare(config: HttpSyncConfig, id: String) async throws -> PodcastEpisode
}

nonisolated extension PodcastAPI: PodcastServing {
    func catalogue(config: HttpSyncConfig) async throws -> PodcastCatalogue {
        try await catalogue(PodcastCatalogue.self, config: config)
    }
    func transcript(config: HttpSyncConfig, id: String) async throws -> PodcastTranscript {
        let value = try await transcript(PodcastTranscript.self, config: config, id: id)
        guard let transcript = value.validated(episodeID: id) else { throw PodcastHTTPError(status: 0, message: "The podcast transcript is invalid.") }
        return transcript
    }
    func prepare(config: HttpSyncConfig, id: String) async throws -> PodcastEpisode {
        try await prepare(PodcastEpisode.self, config: config, id: id)
    }
}
