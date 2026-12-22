import Foundation

enum StudyBreak {
    static func url(end: Date, token: UUID) -> URL {
        var url = URLComponents(url: Constants.StudyApp.flashcardSessionURL, resolvingAgainstBaseURL: false)!
        url.queryItems = [
            URLQueryItem(name: "gymPause", value: token.uuidString),
            URLQueryItem(name: "bis", value: String(Int(end.timeIntervalSince1970 * 1000)))
        ]
        return url.url!
    }

    static func result(_ url: URL) -> (UUID, Int)? {
        guard url.scheme == "gymbro", url.host == "study",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              let id = items.first(where: { $0.name == "token" })?.value.flatMap(UUID.init(uuidString:)),
              let value = items.first(where: { $0.name == "count" })?.value,
              let count = Int(value), (0...1000).contains(count) else { return nil }
        return (id, count)
    }
}
