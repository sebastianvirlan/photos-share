import Foundation

// What the Mac's sharing server sends (see src/photos_share/server.py).

struct ServerInfo: Decodable {
    let app: String
    let api: Int
    let downloads: Bool
    let video: String
    /// The Mac accepts photos sent from this app (only when sharing on the private link).
    let inbox: Bool?
    let inbox_library: String?
    let inbox_library_is_system: Bool?
}

struct LibrarySummary: Decodable, Identifiable, Hashable {
    let id: String
    let name: String
    let state: String
    let available: Bool
    let rev: Int
    let count: Int?
    let cover: String?
    let first: String?
    let last: String?
}

struct LibraryDetail: Decodable {
    let id: String
    let name: String
    let rev: Int
    let downloads: Bool
    let assets: [Asset]
    let albums: [Album]
    let people: [Person]
}

/// One photo or video. Short keys keep the payload small for big libraries.
struct Asset: Decodable, Identifiable, Hashable {
    let u: String
    let d: String
    let w: Int
    let h: Int
    let m: Bool
    let l: Bool
    let e: Bool
    let nf: Bool?
    let no: Bool?
    let f: Bool?
    let k: String?
    let ss: Bool?
    let g: [Double]?
    let pl: String?
    let p: [Int]?
    let hd: Bool?

    var id: String { u }
    var isVideo: Bool { m }
    var isLive: Bool { l }
    var isFavorite: Bool { f ?? false }
    var isHidden: Bool { hd ?? false }
    var hasFile: Bool { !(nf ?? false) }
    var place: String? { pl }
    var aspect: CGFloat { w > 0 && h > 0 ? CGFloat(w) / CGFloat(h) : 1 }

    var date: Date? { Asset.parse(d) }

    private static let iso = ISO8601DateFormatter()
    private static let local: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        return f
    }()

    /// Python's isoformat(): "2023-05-01T10:00:00.123456+03:00", the fraction and the offset
    /// both optional. The fraction (microseconds) is dropped; seconds are plenty here.
    static func parse(_ s: String) -> Date? {
        let plain = s.replacingOccurrences(of: #"\.\d+"#, with: "", options: .regularExpression)
        return iso.date(from: plain) ?? local.date(from: plain)
    }
}

struct Album: Decodable, Identifiable, Hashable {
    let title: String
    let uuids: [String]   // oldest first
    let cover: String?
    /// The folders it's in, in Photos: "Trips / 2024"; nil when it isn't in one.
    let folder: String?
    /// Its place in Photos' sidebar: one number per folder level, then its own (nil from
    /// older servers, which send albums by name).
    let order: [Int]?

    /// The folder names, outermost first.
    var path: [String] {
        (folder ?? "").components(separatedBy: " / ").filter { !$0.isEmpty }
    }
    var id: String { (path + [title]).joined(separator: "\u{1F}") }
}

/// File and camera details for the Info panel (see `_info_json` in server.py).
struct PhotoInfo: Decodable {
    let name: String?
    let width: Int
    let height: Int
    let edited: Bool?
    let bytes: Int?
    let camera: String?
    let lens: String?
    let focal: Double?
    let aperture: Double?
    let iso: Int?
    let shutter: Double?
    let fps: Double?
    let duration: Double?
    let codec: String?
}

struct Face: Decodable, Hashable {
    let u: String
    let x: Double
    let y: Double
    let s: Double
}

struct Person: Decodable, Identifiable, Hashable {
    let name: String
    let face: Face?
    let count: Int
    var id: String { name }
}

enum APIError: LocalizedError {
    case badAddress
    case notPhotosShare
    case needsPassword
    case wrongPassword
    case server(String)
    case http(Int)

    var errorDescription: String? {
        switch self {
        case .badAddress: "That doesn’t look like a web address."
        case .notPhotosShare: "Something answered at that address, but it isn’t a Photos Share link."
        case .needsPassword: "This share needs its password."
        case .wrongPassword: "Wrong password."
        case .server(let m): m
        case .http(let c): "The Mac answered with an error (\(c))."
        }
    }
}

/// Talks to one sharing server. The token is the password-based session the server hands out;
/// it's sent as a Bearer header (and as the browser cookie to the video player).
struct API: Sendable {
    let base: URL
    let token: String?

    static let session: URLSession = {
        let c = URLSessionConfiguration.default
        // Thumbnails and photos come with long cache lifetimes, so this keeps them on the phone.
        c.urlCache = URLCache(memoryCapacity: 64 << 20, diskCapacity: 1 << 30)
        c.requestCachePolicy = .useProtocolCachePolicy
        c.timeoutIntervalForRequest = 30
        c.httpMaximumConnectionsPerHost = 6
        return URLSession(configuration: c)
    }()

    /// Turns what the user typed ("name.tailnet.ts.net", a pasted link…) into the server's base URL.
    static func normalise(_ typed: String) -> URL? {
        var s = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        // Without a scheme: https, as both Tailscale links are; plain http only for a share on
        // this device or the local network (e.g. the simulator's own Mac).
        if !s.contains("://") {
            let host = (s.split(separator: "/").first.map(String.init) ?? s)
                .split(separator: ":").first.map(String.init)?.lowercased() ?? ""
            let local = host == "localhost" || host.hasPrefix("127.") || host.hasSuffix(".local")
            s = (local ? "http://" : "https://") + s
        }
        guard var c = URLComponents(string: s), let host = c.host, !host.isEmpty,
              c.scheme == "http" || c.scheme == "https" else { return nil }
        c.path = ""; c.query = nil; c.fragment = nil
        return c.url
    }

    func url(_ path: String) -> URL { URL(string: path, relativeTo: base)!.absoluteURL }

    func request(_ path: String) -> URLRequest { request(url: url(path)) }

    func request(url: URL) -> URLRequest {
        var r = URLRequest(url: url)
        if let token { r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        return r
    }

    /// The cookie the server also accepts, for AVPlayer (which can't be given headers officially).
    var cookie: HTTPCookie? {
        guard let token, let host = base.host() else { return nil }
        return HTTPCookie(properties: [.name: "ps_session", .value: token, .domain: host, .path: "/"])
    }

    func data(_ path: String) async throws -> (Data, HTTPURLResponse) {
        let (data, resp) = try await API.session.data(for: request(path))
        guard let http = resp as? HTTPURLResponse else { throw APIError.http(0) }
        return (data, http)
    }

    struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ m: String) { errorDescription = m }
    }

    /// POSTs JSON and returns the reply as a dictionary (an "error" key when refused).
    func post(_ path: String, json: Any) async throws -> [String: Any] {
        var r = request(path)
        r.httpMethod = "POST"
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.httpBody = try JSONSerialization.data(withJSONObject: json)
        let (data, resp) = try await API.session.data(for: r)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if code == 401 { throw APIError.needsPassword }
        let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        guard code == 200 || body["error"] != nil else { throw APIError.http(code) }
        return body
    }

    /// Uploads a file's bytes with PUT (streamed from disk, so big videos don't fill memory).
    func upload(_ file: URL, to path: String) async throws {
        var r = request(path)
        r.httpMethod = "PUT"
        r.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        r.timeoutInterval = 600
        let (data, resp) = try await API.session.upload(for: r, fromFile: file)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else {
            let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            throw Failure(body?["error"] as? String ?? "The Mac refused it (\(code)).")
        }
    }

    func get<T: Decodable>(_ path: String, as: T.Type = T.self) async throws -> T {
        let (data, http) = try await data(path)
        if http.statusCode == 401 { throw APIError.needsPassword }
        guard http.statusCode == 200 else { throw APIError.http(http.statusCode) }
        return try JSONDecoder().decode(T.self, from: data)
    }

    /// Where the server really is: Tailscale answers http:// on a public link with a redirect
    /// to https://, and the login (a POST) wouldn't survive being redirected. So the address
    /// a first request ends up at is the one to keep.
    func resolved() async throws -> API {
        let (_, resp) = try await API.session.data(for: request("/api/info"))
        guard let final = resp.url, var c = URLComponents(url: final, resolvingAgainstBaseURL: false),
              final.host() != nil else { return self }
        c.path = ""; c.query = nil; c.fragment = nil
        return c.url.map { API(base: $0, token: token) } ?? self
    }

    func info() async throws -> ServerInfo {
        do {
            let info: ServerInfo = try await get("/api/info")
            guard info.app == "photos-share" else { throw APIError.notPhotosShare }
            return info
        } catch is DecodingError {
            throw APIError.notPhotosShare
        }
    }

    func login(password: String) async throws -> String {
        var r = URLRequest(url: url("/api/login"))
        r.httpMethod = "POST"
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.httpBody = try JSONEncoder().encode(["password": password])
        let (data, resp) = try await API.session.data(for: r)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        if code == 200, let token = body?["token"] as? String { return token }
        // A Mac from before the app login refuses this request like any other ("login
        // required"), which isn't the same as a wrong password.
        if code == 401, body?["error"] as? String == "login required" || code == 404 {
            throw APIError.server("The Mac’s Photos Share is too old for this app. On the Mac: update it (git pull && scripts/build-app.sh), then stop and start sharing.")
        }
        if code == 401 { throw APIError.wrongPassword }
        if let message = body?["error"] as? String { throw APIError.server(message) }
        throw APIError.http(code)
    }

    func libraries() async throws -> [LibrarySummary] { try await get("/api/libraries") }

    enum LibraryState { case ready(LibraryDetail), opening, unavailable, failed(String) }

    func library(_ id: String) async throws -> LibraryState {
        let (data, http) = try await data("/api/libraries/\(id)")
        switch http.statusCode {
        case 200: return .ready(try JSONDecoder().decode(LibraryDetail.self, from: data))
        case 202: return .opening
        case 503: return .unavailable
        case 401: throw APIError.needsPassword
        default:
            let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            return .failed(body?["error"] as? String ?? "The Mac couldn’t open this library.")
        }
    }

    struct VideoStatus: Decodable {
        let state: String
        /// The Mac sends a smaller copy (older Macs don't say).
        let copy: Bool?
    }

    func videoStatus(_ lib: String, _ uuid: String, original: Bool = false) async throws -> VideoStatus {
        try await get("/video-status/\(lib)/\(uuid)\(original ? "?original=1" : "")")
    }

    /// The Info panel's details for one photo (older servers don't have this: 404).
    func photoInfo(_ lib: String, _ uuid: String) async throws -> PhotoInfo {
        try await get("/api/libraries/\(lib)/info/\(uuid)")
    }

    func thumbURL(_ lib: String, _ uuid: String) -> URL { url("/thumb/\(lib)/\(uuid)") }
    func photoURL(_ lib: String, _ uuid: String) -> URL { url("/photo/\(lib)/\(uuid)") }
    func videoURL(_ lib: String, _ uuid: String, original: Bool = false) -> URL {
        url("/video/\(lib)/\(uuid)\(original ? "?original=1" : "")")
    }
    func liveURL(_ lib: String, _ uuid: String) -> URL { url("/live/\(lib)/\(uuid)") }
}
