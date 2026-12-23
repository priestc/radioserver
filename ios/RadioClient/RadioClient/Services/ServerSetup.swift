import Foundation

/// What a server's QR code (or a radioserver:// link) carries:
/// `radioserver://add?local=http://192.168.1.50:9437&remote=http://100.64.0.1:9437&key=…`
/// Older servers' QR codes hold just the bare API key; those parse to a link with
/// only `key` set.
struct ServerLink: Equatable {
    var local: String?
    var remote: String?
    var key: String

    init?(string: String) {
        let text = string.trimmingCharacters(in: .whitespacesAndNewlines)
        if let url = URL(string: text), url.scheme?.lowercased() == "radioserver" {
            guard let link = ServerLink(url: url) else { return nil }
            self = link
            return
        }
        // A bare API key (64 hex characters from older servers).
        guard !text.isEmpty, !text.contains(" "), !text.contains("://") else { return nil }
        key = text
    }

    init?(url: URL) {
        guard url.scheme?.lowercased() == "radioserver", url.host?.lowercased() == "add",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              let key = items.first(where: { $0.name == "key" })?.value, !key.isEmpty else { return nil }
        func value(_ name: String) -> String? {
            items.first(where: { $0.name == name })?.value.flatMap { $0.isEmpty ? nil : $0 }
        }
        self.key = key
        local = value("local")
        remote = value("remote")
    }

    func apply(to api: APIService) {
        if let local { api.localURL = local }
        if let remote { api.remoteURL = remote }
        api.apiKey = key
    }
}

/// Looks for radioservers on the Wi-Fi network by asking every address in the
/// phone's subnet (up to 254 of them) for /library/api/server_info/ on port 9437.
/// The first scan makes iOS ask for Local Network permission; until it's granted,
/// every request fails and nothing is found.
enum LANScanner {
    struct Found: Identifiable, Hashable {
        let host: String
        let name: String
        let isPublic: Bool
        var id: String { host }
        var url: String { "http://\(host):\(port)" }
    }

    static let port = 9437

    enum ScanError: LocalizedError {
        case noWiFi
        var errorDescription: String? { "Not connected to Wi-Fi, so there's no local network to search." }
    }

    static func scan() async throws -> [Found] {
        guard let (address, mask) = wifiIPv4() else { throw ScanError.noWiFi }
        let hosts = candidateHosts(address: address, mask: mask)

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 1.5
        config.timeoutIntervalForResource = 3
        config.waitsForConnectivity = false
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        var found: [Found] = []
        // In batches, so a /24 takes a few seconds without opening 254 sockets at once.
        for batch in stride(from: 0, to: hosts.count, by: 48).map({ Array(hosts[$0..<min($0 + 48, hosts.count)]) }) {
            try Task.checkCancellation()
            await withTaskGroup(of: Found?.self) { group in
                for host in batch {
                    group.addTask { await probe(host: host, session: session) }
                }
                for await result in group {
                    if let result { found.append(result) }
                }
            }
        }
        return found.sorted { $0.host.compare($1.host, options: .numeric) == .orderedAscending }
    }

    private static func probe(host: String, session: URLSession) async -> Found? {
        guard let url = URL(string: "http://\(host):\(port)/library/api/server_info/") else { return nil }
        if let (data, response) = try? await session.data(from: url),
           (response as? HTTPURLResponse)?.statusCode == 200,
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           json["server"] as? String == "radioserver" {
            return Found(host: host, name: json["name"] as? String ?? "radioserver",
                         isPublic: json["public"] as? Bool ?? false)
        }
        // Servers from before server_info existed: the channels endpoint answers 401
        // with radioserver's own error message.
        guard let channels = URL(string: "http://\(host):\(port)/library/api/channels/"),
              let (data, response) = try? await session.data(from: channels),
              (response as? HTTPURLResponse)?.statusCode == 401,
              String(data: data, encoding: .utf8)?.contains("Authentication required") == true else { return nil }
        return Found(host: host, name: "radioserver", isPublic: false)
    }

    /// Every host address in the phone's subnet, or its /24 if the subnet is bigger.
    private static func candidateHosts(address: UInt32, mask: UInt32) -> [String] {
        let mask = max(mask, 0xFFFF_FF00) // never scan more than a /24
        let network = address & mask
        let broadcast = network | ~mask
        guard broadcast > network + 1 else { return [] }
        return (network + 1..<broadcast).filter { $0 != address }.map { ip in
            "\(ip >> 24 & 0xFF).\(ip >> 16 & 0xFF).\(ip >> 8 & 0xFF).\(ip & 0xFF)"
        }
    }

    /// The Wi-Fi interface's IPv4 address and netmask (host byte order).
    private static func wifiIPv4() -> (UInt32, UInt32)? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }
        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let iface = ptr.pointee
            guard String(cString: iface.ifa_name) == "en0",
                  let addr = iface.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET),
                  let netmask = iface.ifa_netmask else { continue }
            let ip = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            let mask = netmask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            return (ip, mask)
        }
        return nil
    }
}
