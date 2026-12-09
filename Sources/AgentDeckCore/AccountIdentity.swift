import Foundation

/// Display identity from the selected CLI home. Credentials never enter the registry or UI.
enum AccountIdentity {
    static func email(provider: String, account: Account, userHome: URL) -> String? {
        let home = URL(fileURLWithPath: account.home)
        switch provider {
        case "claude":
            let legacy = home.appendingPathComponent(".config.json")
            let profile = FileManager.default.fileExists(atPath: legacy.path) ? legacy
                : (account.primary ? userHome.appendingPathComponent(".claude.json") : home.appendingPathComponent(".claude.json"))
            // ~/.claude.json holds the whole project history and can be many megabytes; it is parsed only when it changes.
            return cached(profile) { address($0["oauthAccount"]["emailAddress"]) }
        case "codex":
            return cached(home.appendingPathComponent("auth.json")) { codexEmail($0) }
        case "grok":
            return cached(home.appendingPathComponent("auth.json")) { auth in
                address(auth["email"]) ?? address(auth["user"]["email"]) ?? address(auth["account"]["email"])
            }
        default: return nil
        }
    }

    private static func codexEmail(_ auth: JSONValue) -> String? {
        // An API-key login may retain a previous ChatGPT token alongside it.
        if auth["auth_mode"].string == "apikey" || (auth["auth_mode"].string.isEmpty && !auth["OPENAI_API_KEY"].string.isEmpty) { return nil }
        let parts = auth["tokens"]["id_token"].string.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        var payload = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        payload += String(repeating: "=", count: (4 - payload.count % 4) % 4)
        guard let data = Data(base64Encoded: payload), let claims = try? JSONDecoder().decode(JSONValue.self, from: data) else { return nil }
        return address(claims["email"])
    }

    /// The registry is reloaded on every refresh and file event. A file's answer is reused while its
    /// identity (inode, size, modification time) is unchanged; any rewrite changes at least one.
    private struct Stamp: Equatable { let inode: UInt64, size: UInt64, modified: timespec
        static func == (a: Stamp, b: Stamp) -> Bool {
            a.inode == b.inode && a.size == b.size && a.modified.tv_sec == b.modified.tv_sec && a.modified.tv_nsec == b.modified.tv_nsec
        }
    }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var answers: [String: (Stamp, String?)] = [:]
    private static func cached(_ url: URL, _ extract: (JSONValue) -> String?) -> String? {
        var info = stat()
        guard stat(url.path, &info) == 0 else { return nil }
        let stamp = Stamp(inode: UInt64(info.st_ino), size: UInt64(info.st_size), modified: info.st_mtimespec)
        lock.lock(); let known = answers[url.path]; lock.unlock()
        if let known, known.0 == stamp { return known.1 }
        let value = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(JSONValue.self, from: $0) } ?? .null
        let answer = extract(value)
        lock.lock(); answers[url.path] = (stamp, answer); lock.unlock()
        return answer
    }

    private static func address(_ value: JSONValue) -> String? {
        let email = value.string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard email.contains("@"), email.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        return email
    }
}
