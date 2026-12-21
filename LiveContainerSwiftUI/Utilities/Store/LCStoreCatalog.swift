import Foundation

enum LCStoreCatalog {
    struct App: Decodable, Identifiable, Sendable {
        let trackId: Int
        let trackName: String
        let artistName: String
        let bundleId: String
        let version: String?
        let minimumOsVersion: String?
        let price: Double?
        let formattedPrice: String?
        let artworkUrl100: URL?
        var fileSizeBytes: String? = nil
        var displaySize: String? {
            guard let fileSizeBytes, let bytes = Int64(fileSizeBytes), bytes > 0 else { return nil }
            return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        }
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
            case .query: "Enter an app name, ID or apps.apple.com app link. Use id: before a short numeric ID."
            case .unavailable: "Apple’s catalog is unavailable for this search. Check your connection or try another region."
            case .limited: "Apple is limiting requests. Wait a minute before trying again."
            }
        }

        var localizationKey: String {
            switch self {
            case .country: "lc.store.error.country"
            case .query: "lc.store.error.query"
            case .unavailable: "lc.store.error.unavailable"
            case .limited: "lc.store.error.limited"
            }
        }
    }

    enum Entity: String, Sendable {
        case software
        case iPadSoftware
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
        guard let components = URLComponents(string: value),
              components.scheme?.lowercased() == "https",
              components.host?.lowercased() == "testflight.apple.com",
              components.user == nil, components.password == nil, components.port == nil,
              components.percentEncodedPath.wholeMatch(of: /\/join\/[a-zA-Z0-9]{1,64}\/?/) != nil,
              let url = components.url else { return nil }
        return url
    }

    static func request(_ input: String, country: String, entity: Entity = .software) throws -> URLRequest {
        guard countries.contains(country) else { throw Failure.country }
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= 300 else { throw Failure.query }
        var id: String?
        // Keep short numeric titles such as 2048 searchable.
        if text.wholeMatch(of: /[0-9]{8,19}/) != nil {
            id = text
        } else if text.lowercased().hasPrefix("id:") {
            let explicitID = String(text.dropFirst(3))
            guard explicitID.wholeMatch(of: /[0-9]{1,19}/) != nil else { throw Failure.query }
            id = explicitID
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
            URLQueryItem(name: "entity", value: entity.rawValue),
            URLQueryItem(name: "limit", value: "25")
        ]
        url.percentEncodedQuery = url.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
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

    static func isStorePage(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")) else { return false }
        return ["apps.apple.com", "testflight.apple.com", "itunes.apple.com"].contains(host)
    }

    struct Results: Sendable {
        let apps: [App]
        let partial: Bool
    }

    static func search(_ input: String, country: String) async throws -> Results {
        async let phone = fetch(try request(input, country: country))
        async let tablet = fetch(try request(input, country: country, entity: .iPadSoftware))
        let responses = try await (phone, tablet)
        try Task.checkCancellation()
        return try merge(responses.0, responses.1)
    }

    static func merge(_ phone: Result<[App], Failure>, _ tablet: Result<[App], Failure>) throws -> Results {
        let iPhoneApps = (try? phone.get()) ?? []
        let iPadApps = (try? tablet.get()) ?? []
        let errors = [phone, tablet].compactMap { result -> Failure? in
            if case .failure(let error) = result { return error }
            return nil
        }
        if iPhoneApps.isEmpty && iPadApps.isEmpty, let error = errors.first {
            throw errors.contains(.limited) ? Failure.limited : error
        }
        var uniqueApps: [App] = []
        var seenIDs = Set<Int>()
        for index in 0..<max(iPhoneApps.count, iPadApps.count) {
            for candidates in [iPhoneApps, iPadApps] where index < candidates.count {
                let app = candidates[index]
                if app.trackId > 0 && seenIDs.insert(app.trackId).inserted {
                    uniqueApps.append(app)
                }
            }
        }
        return Results(apps: uniqueApps, partial: !errors.isEmpty)
    }

    private static func fetch(_ request: URLRequest) async -> Result<[App], Failure> {
        do {
            let (data, result) = try await session.data(for: request)
            guard let http = result as? HTTPURLResponse else { return .failure(.unavailable) }
            if http.statusCode == 429 { return .failure(.limited) }
            guard http.statusCode == 200 else { return .failure(.unavailable) }
            let response = try JSONDecoder().decode(Response.self, from: data)
            return .success(response.results.filter { $0.trackId > 0 })
        } catch {
            return .failure(.unavailable)
        }
    }
}
