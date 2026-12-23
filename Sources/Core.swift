import Foundation
import Security
import CryptoKit

enum AppError: LocalizedError {
    case message(String)
    var errorDescription: String? { switch self { case .message(let text): return text } }
}

struct WeatherAlert: Decodable, Identifiable {
    let id: String
    let properties: Properties
    struct Properties: Decodable {
        let event: String
        let status: String
        let messageType: String
        let sent: String
        let expires: String
        let headline: String?
        let instruction: String?
        let areaDesc: String?
    }
}
struct Feed: Decodable { let features: [WeatherAlert] }
enum Weather {
    static let interval: TimeInterval = 60
    static func date(_ s: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        if let d = formatter.date(from: s) { return d }
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: s)
    }
    static func alerts(data: Data, now: Date = Date(), includeWatch: Bool = false) throws -> [WeatherAlert] {
        try JSONDecoder().decode(Feed.self, from: data).features.filter {
            let p = $0.properties
            return p.status == "Actual" && ["Alert", "Update"].contains(p.messageType)
                && (p.event == "Tornado Warning" || (includeWatch && p.event == "Tornado Watch"))
                && (date(p.expires).map { $0 > now } ?? false)
        }
    }
    static func fetch(zone: String, contact: String) async throws -> Data {
        guard zone.range(of: "^[A-Z]{2}[CZ][0-9]{3}$", options: .regularExpression) != nil else {
            throw AppError.message("Enter a valid NWS county or zone code.")
        }
        var c = URLComponents(string: "https://api.weather.gov/alerts/active")!
        c.queryItems = [URLQueryItem(name: "zone", value: zone)]
        var r = URLRequest(url: c.url!, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 18)
        r.setValue("StormWatch/1.0 (" + (contact.isEmpty ? "local macOS weather alert client" : contact) + ")", forHTTPHeaderField: "User-Agent")
        r.setValue("application/geo+json", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: r)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw AppError.message("NWS returned HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0).")
        }
        return data
    }
}

struct HueTarget: Identifiable, Codable, Hashable {
    let id: String
    let name: String
    let kind: String
    let reachable: Bool
    var path: String {
        let number = id.split(separator: ":").last!
        return kind == "Room" || kind == "Zone" ? "groups/\(number)/action" : "lights/\(number)/state"
    }
}
enum Vault {
    static let service = "com.stormwatch.mac.hue"
    static func read(host: String) -> String? {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: host, kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        var value: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &value) == errSecSuccess, let data = value as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
    static func save(_ key: String, host: String) throws {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: host]
        let data = Data(key.utf8)
        var result = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if result == errSecItemNotFound {
            var add = query
            add[kSecValueData as String] = data
            result = SecItemAdd(add as CFDictionary, nil)
        }
        guard result == errSecSuccess else { throw AppError.message("Could not save Hue credential to Keychain (\(result)).") }
    }
}

// Only used for a private IPv4 bridge address, never for NWS.
// First pairing requires the physical bridge button and pins its TLS certificate.
// A changed certificate fails closed until the user deliberately re-pairs.
final class BridgeTrust: NSObject, URLSessionDelegate, URLSessionTaskDelegate, @unchecked Sendable {
    let host: String
    let expected: String?
    private let lock = NSLock()
    private var observed: String?
    var fingerprint: String? { lock.lock(); defer { lock.unlock() }; return observed }
    init(host: String, expected: String?) { self.host = host; self.expected = expected }
    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge, completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              challenge.protectionSpace.host == host,
              let trust = challenge.protectionSpace.serverTrust,
              let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let cert = chain.first else {
            completionHandler(.cancelAuthenticationChallenge, nil); return
        }
        let hash = SHA256.hash(data: SecCertificateCopyData(cert) as Data).map { String(format: "%02x", $0) }.joined()
        lock.lock(); observed = hash; lock.unlock()
        guard expected == nil || expected == hash else { completionHandler(.cancelAuthenticationChallenge, nil); return }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}
struct Hue {
    static func isPrivateIP(_ host: String) -> Bool {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4, parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) }),
              let a = Int(parts[0]), let b = Int(parts[1]), parts.allSatisfy({ Int($0).map { (0...255).contains($0) } ?? false }) else { return false }
        return a == 10 || (a == 192 && b == 168) || (a == 172 && (16...31).contains(b)) || (a == 169 && b == 254)
    }
    static func request(host: String, expected: String?, path: String, method: String = "GET", body: [String: Any]? = nil) async throws -> (Any, String) {
        guard isPrivateIP(host), let url = URL(string: "https://\(host)/api" + path) else { throw AppError.message("Enter your Hue Bridge's private IPv4 address.") }
        let delegate = BridgeTrust(host: host, expected: expected)
        let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        var request = URLRequest(url: url, timeoutInterval: 10)
        request.httpMethod = method
        if let body { request.httpBody = try JSONSerialization.data(withJSONObject: body); request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200, let fingerprint = delegate.fingerprint else { throw AppError.message("Hue Bridge did not return a successful HTTPS response.") }
        let object = try JSONSerialization.jsonObject(with: data)
        if let rows = object as? [[String: Any]], let error = rows.compactMap({ $0["error"] as? [String: Any] }).first {
            let type = error["type"] as? Int ?? 0
            throw AppError.message(type == 101 ? "Press the physical Hue Bridge button, then click Pair again." : "Hue Bridge rejected the request (code \(type)).")
        }
        return (object, fingerprint)
    }
    static func discover() async throws -> [String] {
        struct Bridge: Decodable { let internalipaddress: String }
        let (data, response) = try await URLSession.shared.data(for: URLRequest(url: URL(string: "https://discovery.meethue.com")!, timeoutInterval: 12))
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw AppError.message("Hue discovery service unavailable.") }
        return try JSONDecoder().decode([Bridge].self, from: data).map(\.internalipaddress).filter(isPrivateIP)
    }
    static func pair(host: String) async throws -> String {
        let (object, fingerprint) = try await request(host: host, expected: nil, path: "", method: "POST", body: ["devicetype": "stormwatch#mac"])
        guard let result = object as? [[String: Any]], let success = result.first?["success"] as? [String: Any], let key = success["username"] as? String, !key.isEmpty else {
            throw AppError.message("Hue did not provide a pairing credential.")
        }
        try Vault.save(key, host: host)
        return fingerprint
    }
    static func targets(host: String, pin: String, key: String) async throws -> [HueTarget] {
        let (lights, _) = try await request(host: host, expected: pin, path: "/\(key)/lights")
        let (groups, _) = try await request(host: host, expected: pin, path: "/\(key)/groups")
        guard let lightMap = lights as? [String: [String: Any]], let groupMap = groups as? [String: [String: Any]] else { throw AppError.message("Unexpected Hue response.") }
        let lamps = lightMap.map { id, row in
            HueTarget(id: "light:" + id, name: row["name"] as? String ?? "Light " + id, kind: "Light", reachable: (row["state"] as? [String: Any])?["reachable"] as? Bool ?? false)
        }
        let rooms = groupMap.compactMap { id, row -> HueTarget? in
            guard let kind = row["type"] as? String, ["Room", "Zone"].contains(kind), let memberIDs = row["lights"] as? [String] else { return nil }
            return HueTarget(id: "group:" + id, name: row["name"] as? String ?? "Room " + id, kind: kind, reachable: !memberIDs.isEmpty && memberIDs.allSatisfy { member in lamps.contains { $0.id == "light:" + member && $0.reachable } })
        }
        return (rooms + lamps).sorted { ($0.kind, $0.name) < ($1.kind, $1.name) }
    }
    static func flash(host: String, pin: String, key: String, target: HueTarget, wake: Bool) async throws {
        var body: [String: Any] = ["alert": "lselect"]
        if wake { body["on"] = true }
        let (value, _) = try await request(host: host, expected: pin, path: "/\(key)/" + target.path, method: "PUT", body: body)
        guard let result = value as? [[String: Any]], result.contains(where: { $0["success"] != nil }) else { throw AppError.message("Hue did not confirm the alert command.") }
    }
}
