import Foundation
import NIOSSL
import X509
import _CryptoExtras

/// Locations of the files that make up a server root.
public struct ServerPaths {
    public let root: URL
    public init(root: URL) { self.root = root.standardizedFileURL }

    public var config: URL { root.appendingPathComponent("swirl.json") }
    public var users: URL { root.appendingPathComponent("users") }
    public var groups: URL { root.appendingPathComponent("groups") }
    public var news: URL { root.appendingPathComponent("news.json") }

    func resolve(_ path: String) -> URL {
        let expanded = (path as NSString).expandingTildeInPath
        return expanded.hasPrefix("/") ? URL(fileURLWithPath: expanded) : root.appendingPathComponent(expanded)
    }

    /// `~/Library/Application Support/Swirl` on macOS, `~/.swirl` elsewhere.
    public static var defaultRoot: URL {
        let home = FileManager.default.homeDirectoryForCurrentUser
        #if os(macOS)
        return home.appendingPathComponent("Library/Application Support/Swirl")
        #else
        return home.appendingPathComponent(".swirl")
        #endif
    }
}

public enum ServerSetup {
    /// Creates anything missing from a server root: config, accounts, the files
    /// folder with an Uploads and a Drop Box folder, and a TLS certificate.
    /// Returns the generated admin password if the admin account was just created.
    @discardableResult
    public static func prepare(root: URL) throws -> String? {
        let paths = ServerPaths(root: root)
        let fm = FileManager.default
        try fm.createDirectory(at: paths.root, withIntermediateDirectories: true)

        if !fm.fileExists(atPath: paths.config.path) {
            try ServerConfig().save(to: paths.config)
            Log.info("Created \(paths.config.path)")
        }
        let config = try ServerConfig.load(from: paths.config)

        var adminPassword: String?
        if !fm.fileExists(atPath: paths.users.path) {
            let accounts = AccountStore(usersURL: paths.users, groupsURL: paths.groups)
            // A groups file that is there stays as it is.
            try accounts.load()
            let password = randomPassword()
            var adminPrivileges = Privileges.all
            adminPrivileges[.cannotBeKicked] = 1
            try accounts.createUser(UserAccount(name: "admin", password: AccountStore.sha1Hex(password),
                                                group: "", privileges: adminPrivileges))
            try accounts.createUser(UserAccount(name: "guest", password: "", group: "", privileges: .guestDefault))
            adminPassword = password
        }
        if !fm.fileExists(atPath: paths.groups.path) {
            _ = fm.createFile(atPath: paths.groups.path, contents: Data(), attributes: [.posixPermissions: 0o600])
        }

        let filesURL = paths.resolve(config.filesDirectory)
        if !fm.fileExists(atPath: filesURL.path) {
            try fm.createDirectory(at: filesURL, withIntermediateDirectories: true)
            let store = FileStore(root: filesURL, showDotFiles: false)
            let uploads = filesURL.appendingPathComponent("Uploads")
            let dropBox = filesURL.appendingPathComponent("Drop Box")
            try fm.createDirectory(at: uploads, withIntermediateDirectories: true)
            try fm.createDirectory(at: dropBox, withIntermediateDirectories: true)
            try store.setFolderType(.uploads, of: uploads)
            try store.setFolderType(.dropBox, of: dropBox)
            Log.info("Created files folder at \(filesURL.path)")
        }

        let cert = paths.resolve(config.certificateFile)
        let key = paths.resolve(config.privateKeyFile)
        if !fm.fileExists(atPath: cert.path) || !fm.fileExists(atPath: key.path) {
            try TLSSetup.generateSelfSigned(certificate: cert, privateKey: key, commonName: config.name)
            Log.info("Generated a self-signed TLS certificate at \(cert.path)")
        }
        return adminPassword
    }

    static func randomPassword() -> String {
        let alphabet = Array("abcdefghjkmnpqrstuvwxyzABCDEFGHJKLMNPQRSTUVWXYZ23456789")
        var rng = SystemRandomNumberGenerator()
        return String((0..<16).map { _ in alphabet.randomElement(using: &rng)! })
    }

    /// Sets a user's password (creating no accounts). Used by `swirl passwd`.
    public static func setPassword(root: URL, user: String, password: String) throws {
        let paths = ServerPaths(root: root)
        let accounts = AccountStore(usersURL: paths.users, groupsURL: paths.groups)
        try accounts.load()
        guard var account = accounts.user(user) else { throw SetupError.noSuchUser(user) }
        account.password = password.isEmpty ? "" : AccountStore.sha1Hex(password)
        try accounts.editUser(account)
    }

    public enum SetupError: Error, CustomStringConvertible {
        case noSuchUser(String)
        public var description: String {
            switch self {
            case .noSuchUser(let name): return "There is no user account named \"\(name)\"."
            }
        }
    }
}

enum TLSSetup {
    /// RSA rather than ECDSA so that classic Wired clients (2004-era OpenSSL) can connect.
    static func generateSelfSigned(certificate: URL, privateKey: URL, commonName: String) throws {
        let rsaKey = try _RSA.Signing.PrivateKey(keySize: .bits2048)
        let key = Certificate.PrivateKey(rsaKey)
        let name = try DistinguishedName {
            CommonName(commonName.isEmpty ? "Swirl" : commonName)
            OrganizationName("Swirl Wired Server")
        }
        let now = Date()
        let cert = try Certificate(
            version: .v3,
            serialNumber: Certificate.SerialNumber(),
            publicKey: key.publicKey,
            notValidBefore: now.addingTimeInterval(-3600),
            notValidAfter: now.addingTimeInterval(20 * 365 * 24 * 3600),
            issuer: name,
            subject: name,
            signatureAlgorithm: .sha256WithRSAEncryption,
            extensions: Certificate.Extensions(),
            issuerPrivateKey: key
        )
        try cert.serializeAsPEM().pemString.write(to: certificate, atomically: true, encoding: .utf8)
        try rsaKey.pemRepresentation.write(to: privateKey, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: privateKey.path)
    }

    static func makeContext(config: ServerConfig, certificate: URL, privateKey: URL) throws -> NIOSSLContext {
        let chain = try NIOSSLCertificate.fromPEMFile(certificate.path)
        let key = try NIOSSLPrivateKey(file: privateKey.path, format: .pem)
        var tls = TLSConfiguration.makeServerConfiguration(
            certificateChain: chain.map { .certificate($0) },
            privateKey: .privateKey(key)
        )
        switch config.minimumTLSVersion {
        case "1.3": tls.minimumTLSVersion = .tlsv13
        case "1.2": tls.minimumTLSVersion = .tlsv12
        case "1.1": tls.minimumTLSVersion = .tlsv11
        default: tls.minimumTLSVersion = .tlsv1
        }
        if config.allowLegacyCiphers {
            // Plain-RSA CBC suites (AES256-SHA, AES128-SHA, DES-CBC3-SHA) are what
            // OpenSSL 0.9.7-based Wired clients offer.
            tls.cipherSuites = defaultCipherSuites + ":RSA+AES:RSA+3DES"
        }
        return try NIOSSLContext(configuration: tls)
    }
}
