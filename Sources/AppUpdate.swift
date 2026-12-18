import Foundation

enum AppUpdate: Equatable {
    case idle, checking, failed
    case upToDate(String)
    case available(current: String, latest: String, page: URL)

    private struct Release: Decodable {
        let tag_name: String
        let html_url: String
        let draft: Bool
        let prerelease: Bool
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? { nil }
    }

    private static func components(_ version: String) -> [UInt]? {
        let parts = version.split(separator: ".", maxSplits: 2, omittingEmptySubsequences: false)
        let numbers = parts.compactMap { UInt($0) }
        guard numbers.count == 3, numbers.map(String.init).joined(separator: ".") == version else { return nil }
        return numbers
    }

    static func check(current: String?, protocolClass: URLProtocol.Type? = nil) async -> AppUpdate {
        guard let current, let installed = components(current), !Task.isCancelled else { return .failed }
        let endpoint = URL(string: "https://api.github.com/repos/jiediking/ReadText/releases/latest")!
        var request = URLRequest(url: endpoint)
        request.setValue("ReadText", forHTTPHeaderField: "User-Agent")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let configuration = URLSessionConfiguration.ephemeral
        if let protocolClass { configuration.protocolClasses = [protocolClass] }
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 15
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        do {
            let (bytes, response) = try await session.bytes(for: request, delegate: NoRedirects())
            let limit = 256 * 1024
            guard let http = response as? HTTPURLResponse, http.url == endpoint, http.statusCode == 200,
                  http.expectedContentLength <= limit else {
                return .failed
            }
            let data = try await LocalInput.read(bytes, limit: limit)
            let release = try JSONDecoder().decode(Release.self, from: data)
            guard !release.draft, !release.prerelease, release.tag_name.hasPrefix("v") else { return .failed }
            let latest = String(release.tag_name.dropFirst())
            guard let published = components(latest) else { return .failed }
            let expected = "https://github.com/jiediking/ReadText/releases/tag/v\(latest)"
            guard release.html_url == expected, let page = URL(string: expected) else { return .failed }
            guard installed.lexicographicallyPrecedes(published) else { return .upToDate(current) }
            return .available(current: current, latest: latest, page: page)
        } catch {
            return .failed
        }
    }
}
