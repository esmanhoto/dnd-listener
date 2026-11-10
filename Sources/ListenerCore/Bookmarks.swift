import Foundation

/// Timestamped "mark that" moments the DM drops while recording.
public enum Bookmarks {
    public static func write(_ seconds: [Double], to sessionDirectory: URL) throws {
        let url = sessionDirectory.appendingPathComponent("bookmarks.json")
        let payload = seconds.map { ["seconds": ($0 * 10).rounded() / 10] }
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted])
        try data.write(to: url)
    }

    public static func load(fromSessionDirectory sessionDirectory: URL) -> [Double] {
        let url = sessionDirectory.appendingPathComponent("bookmarks.json")
        guard
            let data = try? Data(contentsOf: url),
            let payload = try? JSONSerialization.jsonObject(with: data) as? [[String: Double]]
        else { return [] }
        return payload.compactMap { $0["seconds"] }.sorted()
    }
}
