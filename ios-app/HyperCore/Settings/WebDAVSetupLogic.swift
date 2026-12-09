import Foundation

/// The pure logic of the WebDAV settings sheet, kept free of views so it stays easy to read and test: what a pasted server
/// address means, and the host a record points at.
enum WebDAVSetupLogic {
    /// A server address as typed or pasted ("nas.local:5008/games", "http://192.168.1.10/dav/") read as the config's `server`:
    /// `scheme://host[:port][/base path]`, no trailing slash.  A missing scheme means plain http (the LAN case); anything
    /// that is not http(s) with a host is refused, as are credentials, a query or a fragment inside the address.
    static func normalizedServer(_ raw: String) -> String? {
        var t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return nil }
        if !t.contains("://") { t = "http://" + t }
        guard var c = URLComponents(string: t), let scheme = c.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = c.host, !host.isEmpty,
              c.user == nil, c.password == nil, c.query == nil, c.fragment == nil else { return nil }
        c.scheme = scheme
        c.path = WebDAV.normalizedPath(c.path) == "/" ? "" : WebDAV.normalizedPath(c.path)
        return c.string
    }

    /// The host of a stored server address, for the sheet's summary line.
    static func host(of server: String) -> String {
        URLComponents(string: server)?.host ?? server
    }
}
