import Foundation

#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#endif

/// Path canonicalization and classification. Every file check goes through here.
public enum PathPolicy {
    /// Makes `path` absolute (relative to `base`), expands `~`, resolves symlinks for the
    /// longest existing prefix with `realpath(3)`, and normalizes `.`/`..` in the remainder.
    ///
    /// Resolving the existing prefix first matters: `link/../x` must follow `link` before
    /// applying `..`, otherwise a symlink could escape the workspace.
    public static func canonicalize(_ path: String, relativeTo base: URL? = nil, home: URL? = nil) -> URL {
        canonicalize(path, relativeTo: base, home: home, depth: 0)
    }

    private static func canonicalize(_ path: String, relativeTo base: URL?, home: URL?, depth: Int) -> URL {
        let homePath = (home ?? FileManager.default.homeDirectoryForCurrentUser).path
        var raw = path
        if raw == "~" {
            raw = homePath
        } else if raw.hasPrefix("~/") {
            raw = homePath + String(raw.dropFirst(1))
        }
        if !raw.hasPrefix("/") {
            let basePath = base?.path ?? FileManager.default.currentDirectoryPath
            raw = basePath + "/" + raw
        }

        // Split into components and find the longest existing prefix.
        let components = raw.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        var existingCount = components.count
        while existingCount > 0 {
            let prefix = "/" + components.prefix(existingCount).joined(separator: "/")
            if FileManager.default.fileExists(atPath: prefix) || isSymlink(prefix) { break }
            existingCount -= 1
        }
        let existingPrefix = "/" + components.prefix(existingCount).joined(separator: "/")
        var resolved: String
        if let real = realPath(existingPrefix) {
            resolved = real
        } else if isSymlink(existingPrefix), depth < 16,
            let target = try? FileManager.default.destinationOfSymbolicLink(atPath: existingPrefix)
        {
            // Dangling symlink: follow it manually so writes through it cannot escape unnoticed.
            let parent = URL(fileURLWithPath: existingPrefix).deletingLastPathComponent()
            resolved = canonicalize(target, relativeTo: parent, home: home, depth: depth + 1).path
        } else {
            resolved = lexicallyNormalized(existingPrefix)
        }

        // Append the non-existing remainder, normalizing "." and "..".
        var parts = resolved.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        for component in components.dropFirst(existingCount) {
            switch component {
            case ".": continue
            case "..": if !parts.isEmpty { parts.removeLast() }
            default: parts.append(component)
            }
        }
        resolved = "/" + parts.joined(separator: "/")
        return URL(fileURLWithPath: resolved)
    }

    /// True when `path` is `root` or inside it. Both must be canonical.
    public static func isInside(_ path: URL, root: URL) -> Bool {
        let p = comparable(path.path)
        let r = comparable(root.path)
        if p == r { return true }
        let rootWithSlash = r.hasSuffix("/") ? r : r + "/"
        return p.hasPrefix(rootWithSlash)
    }

    /// Reason string when the canonical path points at credentials or private data.
    public static func sensitiveReason(for path: URL, home: URL) -> String? {
        let full = path.path
        let homePath = home.path
        let relative: String? =
            full.hasPrefix(homePath + "/") ? String(full.dropFirst(homePath.count + 1)) : nil
        let lowered = full.lowercased()
        let name = path.lastPathComponent.lowercased()

        if let relative {
            let rel = relative.lowercased()
            for (prefix, reason) in sensitiveHomePrefixes {
                let p = prefix.lowercased()
                if rel == p || rel.hasPrefix(p + "/") { return reason }
            }
        }
        for (fragment, reason) in sensitiveFragments where lowered.contains(fragment) {
            return reason
        }
        if sensitiveFileNames.contains(name) { return "credential file \(name)" }
        if name.hasPrefix(".env.") && !name.hasSuffix(".example") && !name.hasSuffix(".sample") {
            return "environment file \(name)"
        }
        if name.hasSuffix(".keychain") || name.hasSuffix(".keychain-db") { return "keychain" }
        return nil
    }

    /// Paths relative to the home directory that hold secrets or private browsing data.
    static let sensitiveHomePrefixes: [(String, String)] = [
        (".ssh", "SSH keys (~/.ssh)"),
        (".gnupg", "GPG keys (~/.gnupg)"),
        (".aws", "AWS credentials (~/.aws)"),
        (".azure", "Azure credentials (~/.azure)"),
        (".config/gcloud", "Google Cloud credentials"),
        (".config/gh", "GitHub CLI credentials"),
        (".kube", "Kubernetes credentials (~/.kube)"),
        (".docker", "Docker credentials (~/.docker)"),
        (".password-store", "password store"),
        ("Library/Keychains", "keychains"),
        ("Library/Cookies", "browser cookies"),
        ("Library/Safari", "Safari profile"),
        ("Library/Containers/com.apple.Safari", "Safari profile"),
        ("Library/Application Support/Google/Chrome", "Chrome profile"),
        ("Library/Application Support/Chromium", "Chromium profile"),
        ("Library/Application Support/BraveSoftware", "Brave profile"),
        ("Library/Application Support/Microsoft Edge", "Edge profile"),
        ("Library/Application Support/Firefox", "Firefox profile"),
        ("Library/Application Support/Arc", "Arc profile"),
        ("Library/Application Support/com.apple.TCC", "privacy database"),
        ("Library/Messages", "Messages history"),
        ("Library/Mail", "Mail data"),
    ]

    /// Fragments that indicate secrets anywhere in a path.
    static let sensitiveFragments: [(String, String)] = [
        ("/.ssh/", "SSH keys"),
        ("/library/keychains", "keychains"),
        ("/etc/sudoers", "sudo configuration"),
        ("/etc/master.passwd", "system password database"),
        ("/etc/shadow", "system password database"),
    ]

    static let sensitiveFileNames: Set<String> = [
        ".netrc", ".npmrc", ".pypirc", ".git-credentials", ".env", "credentials.json",
        "id_rsa", "id_ed25519", "id_ecdsa", "id_dsa", ".pgpass", ".my.cnf",
    ]

    // MARK: - Helpers

    static func comparable(_ path: String) -> String {
        #if os(macOS)
            // APFS is case-insensitive by default; compare accordingly.
            return path.lowercased()
        #else
            return path
        #endif
    }

    static func realPath(_ path: String) -> String? {
        guard let pointer = realpath(path, nil) else { return nil }
        defer { free(pointer) }
        return String(cString: pointer)
    }

    static func isSymlink(_ path: String) -> Bool {
        // attributesOfItem does not follow a final symlink (lstat semantics).
        let attributes = try? FileManager.default.attributesOfItem(atPath: path)
        return (attributes?[.type] as? FileAttributeType) == .typeSymbolicLink
    }

    static func lexicallyNormalized(_ path: String) -> String {
        var parts: [String] = []
        for component in path.split(separator: "/", omittingEmptySubsequences: true) {
            switch component {
            case ".": continue
            case "..": if !parts.isEmpty { parts.removeLast() }
            default: parts.append(String(component))
            }
        }
        return "/" + parts.joined(separator: "/")
    }
}
