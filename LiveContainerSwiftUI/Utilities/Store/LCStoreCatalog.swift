import Foundation

enum LCStoreCatalog {
    struct App: Decodable, Identifiable, Sendable {
        let trackId: Int
        let trackName: String
        let artistName: String
        let bundleId: String
        let version: String?
        let minimumOsVersion: String?
        let formattedPrice: String?
        let artworkUrl100: URL?
        var id: Int { trackId }

        func link(in country: String) -> URL {
            URL(string: "https://apps.apple.com/\(country.lowercased())/app/id\(trackId)")!
        }

        var icon: URL? {
            guard let url = artworkUrl100, url.scheme == "https",
                  url.host?.hasSuffix(".mzstatic.com") == true else { return nil }
            return url
        }
    }

    private struct Response: Decodable { let results: [App] }

    enum Failure: LocalizedError {
        case country, query, unavailable, limited
        var errorDescription: String? {
            switch self {
            case .country: "Choose a two-letter country or region."
            case .query: "Enter an app name, numeric ID or apps.apple.com app link."
            case .unavailable: "Apple’s catalog is unavailable for this search. Check your connection or try another region."
            case .limited: "Apple is limiting requests. Wait a minute before trying again."
            }
        }
    }

    static let countries = Locale.Region.isoRegions.map(\.identifier).filter {
        $0.utf8.count == 2 && $0.allSatisfy { $0.isASCII && $0.isLetter }
    }
    static var defaultCountry: String {
        if let code = Locale.current.region?.identifier, countries.contains(code) { return code }
        return "US"
    }

    static func invitation(_ text: String) -> URL? {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.wholeMatch(of: /https:\/\/testflight\.apple\.com\/join\/[a-zA-Z0-9]{1,64}\/?/) != nil else { return nil }
        return URL(string: value)
    }

    static func request(_ input: String, country: String) throws -> URLRequest {
        guard countries.contains(country) else { throw Failure.country }
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= 300 else { throw Failure.query }
        var id: String?
        if text.wholeMatch(of: /[0-9]+/) != nil {
            id = text
        } else if text.contains("://") || text.lowercased().contains("testflight.apple.com") {
            guard let link = URLComponents(string: text), link.scheme == "https",
                  link.host == "apps.apple.com", link.user == nil, link.password == nil, link.port == nil,
                  link.path.contains("/app/"), let last = link.path.split(separator: "/").last,
                  let match = last.wholeMatch(of: /id([0-9]+)/) else { throw Failure.query }
            id = String(match.1)
        }
        var url = URLComponents()
        url.scheme = "https"
        url.host = "itunes.apple.com"
        url.path = id == nil ? "/search" : "/lookup"
        url.queryItems = [
            URLQueryItem(name: id == nil ? "term" : "id", value: id ?? text),
            URLQueryItem(name: "country", value: country.lowercased()),
            URLQueryItem(name: "entity", value: "software"),
            URLQueryItem(name: "limit", value: "25")
        ]
        guard let endpoint = url.url else { throw Failure.query }
        return URLRequest(url: endpoint, timeoutInterval: 15)
    }

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        return URLSession(configuration: config)
    }()

    static func search(_ input: String, country: String) async throws -> [App] {
        let (data, result) = try await session.data(for: request(input, country: country))
        guard let http = result as? HTTPURLResponse else { throw Failure.unavailable }
        if http.statusCode == 429 { throw Failure.limited }
        guard http.statusCode == 200, let response = try? JSONDecoder().decode(Response.self, from: data)
        else { throw Failure.unavailable }
        return response.results.filter { $0.trackId > 0 }
    }
}
