// Run from the repository root with Swift 6. Add --live to exercise Apple's public catalog.
import Foundation

@main
enum StoreChecks {
    static func main() async throws {
        let valid = "https://testflight.apple.com/join/A1b2Cd34"
        precondition(LCStoreCatalog.invitation(valid)?.absoluteString == valid)
        let tracked = valid + "?utm_source=share&campaign=beta"
        precondition(LCStoreCatalog.invitation(tracked)?.absoluteString == tracked)
        for bad in ["http://testflight.apple.com/join/abc", valid + "/other",
                    "https://testflight.apple.com@evil.test/join/abc", "https://testflight.apple.com.evil.test/join/abc",
                    "https://testflight.apple.com:444/join/abc", "https://testflight.apple.com/join/",
                    "https://testflight.apple.com/join/a%2Fb"] {
            precondition(LCStoreCatalog.invitation(bad) == nil)
            precondition((try? LCStoreCatalog.request(bad, country: "US")) == nil)
        }
        precondition((try? LCStoreCatalog.request(valid, country: "US")) == nil)
        precondition((try? LCStoreCatalog.request("Pages", country: "USA")) == nil)
        let numericTitle = try LCStoreCatalog.request("2048", country: "US")
        precondition(numericTitle.url?.path == "/search")
        let shortID = try LCStoreCatalog.request("id:2048", country: "US")
        precondition(shortID.url?.path == "/lookup")
        precondition(URLComponents(url: shortID.url!, resolvingAgainstBaseURL: false)?.queryItems?.first?.value == "2048")
        let plus = try LCStoreCatalog.request("C++", country: "US")
        precondition(plus.url?.absoluteString.contains("C%2B%2B") == true)
        let input = "https://apps.apple.com/us/app/pages/id361309726?mt=8"
        let lookup = try LCStoreCatalog.request(input, country: "SA")
        let byID = try LCStoreCatalog.request("361309726", country: "SA")
        precondition(lookup.url == byID.url)
        precondition(lookup.url?.absoluteString == "https://itunes.apple.com/lookup?id=361309726&country=sa&entity=software&limit=25")
        let iPadSearch = try LCStoreCatalog.request("Pages", country: "SA", entity: .iPadSoftware)
        precondition(URLComponents(url: iPadSearch.url!, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "entity" })?.value == "iPadSoftware")
        let query = try LCStoreCatalog.request("رسم & art", country: "US")
        precondition(URLComponents(url: query.url!, resolvingAgainstBaseURL: false)?.queryItems?.first?.value == "رسم & art")
        let page = LCStoreCatalog.App(trackId: 1, trackName: "A", artistName: "B", bundleId: "C",
                                      version: nil, minimumOsVersion: nil, price: nil, formattedPrice: nil, artworkUrl100: nil)
        let partial = try LCStoreCatalog.merge(.failure(.limited), .success([page]))
        precondition(partial.partial && partial.apps.count == 1)
        let merged = try LCStoreCatalog.merge(.success([page]), .success([page]))
        precondition(!merged.partial && merged.apps.count == 1)
        precondition((try? LCStoreCatalog.merge(.failure(.limited), .success([]))) == nil)
        precondition(LCStoreCatalog.isStorePage(URL(string: valid)!))
        print("Store link, region, platform and query checks passed")
        if CommandLine.arguments.contains("--live") {
            for (text, country) in [("Pages", "SA"), (input, "US")] {
                let results = try await LCStoreCatalog.search(text, country: country)
                guard let pages = results.apps.first(where: { $0.trackId == 361309726 }) else { fatalError("Pages not found") }
                print(country, pages.trackName, pages.link(in: country))
            }
        }
    }
}
