import ByStoreDomain
import Foundation

/// SideStore wire keys are decoded into immutable values instead of persistence entities.
enum SourceFormatWire {
    enum Rejection: Error { case invalid, duplicate }

    struct Document: Decodable {
        let version: UInt32?
        let identifier: String?
        let name: String
        let subtitle: String?
        let summary: String?
        let iconURL: String?
        let headerURL: String?
        let website: String?
        let patreonURL: String?
        let userInfo: SourceAuthenticationAndPledgeHeritage.LegacyUserInfo?
        let apps: [App]
        let news: [News]
        let featuredApps: [String]?

        private enum CodingKeys: String, CodingKey {
            case version, identifier, name, subtitle, iconURL, headerURL, website, patreonURL, userInfo, apps, news, featuredApps
            case summary = "description"
        }

        init(from decoder: any Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            version = try fields.decodeIfPresent(UInt32.self, forKey: .version)
            identifier = try fields.decodeIfPresent(String.self, forKey: .identifier)
            name = try fields.decode(String.self, forKey: .name)
            subtitle = try fields.decodeIfPresent(String.self, forKey: .subtitle)
            summary = try fields.decodeIfPresent(String.self, forKey: .summary)
            iconURL = try fields.decodeIfPresent(String.self, forKey: .iconURL)
            headerURL = try fields.decodeIfPresent(String.self, forKey: .headerURL)
            website = try fields.decodeIfPresent(String.self, forKey: .website)
            patreonURL = try fields.decodeIfPresent(String.self, forKey: .patreonURL)
            userInfo = try fields.decodeIfPresent(SourceAuthenticationAndPledgeHeritage.LegacyUserInfo.self, forKey: .userInfo)
            apps = try fields.decodeIfPresent([App].self, forKey: .apps) ?? []
            news = try fields.decodeIfPresent([News].self, forKey: .news) ?? []
            featuredApps = try fields.decodeIfPresent([String].self, forKey: .featuredApps)
        }
    }

    struct App: Decodable {
        enum CodingKeys: String, CodingKey {
            case name, bundleIdentifier, developerName, localizedDescription, subtitle, category, iconURL
            case screenshots, screenshotURLs, appPermissions, marketplaceID, platformURLs, downloadURL
            case releaseChannels, versions, version, versionDescription, versionDate, size, beta
            case isPledgeRequired, isPledged, isHiddenWithoutPledge, prefersCustomPledge, pledgeAmount, pledgeCurrency
        }

        let name: String
        let bundle: String
        let developer: String
        let summary: String
        let subtitle: String?
        let category: String?
        let iconURL: String
        let screenshots: [Screenshot]
        let permissions: Permissions?
        let marketplaceID: String?
        let pledge: CatalogPledgeMetadata?
        let platformURLs: [PlatformURL]?
        let downloadURL: String?
        let tracks: [Track]

        init(from decoder: any Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            name = try fields.decode(String.self, forKey: .name)
            bundle = try fields.decode(String.self, forKey: .bundleIdentifier)
            developer = try fields.decode(String.self, forKey: .developerName)
            summary = try fields.decode(String.self, forKey: .localizedDescription)
            subtitle = try fields.decodeIfPresent(String.self, forKey: .subtitle)
            category = try fields.decodeIfPresent(String.self, forKey: .category)
            iconURL = try fields.decode(String.self, forKey: .iconURL)
            if let modern = try fields.decodeIfPresent(Screenshots.self, forKey: .screenshots) {
                screenshots = modern.values
            } else {
                let older = try fields.decodeIfPresent([String].self, forKey: .screenshotURLs) ?? []
                screenshots = older.map { Screenshot(url: $0, width: 750, height: 1334, device: .iphone) }
            }
            permissions = try fields.decodeIfPresent(Permissions.self, forKey: .appPermissions)
            marketplaceID = try fields.decodeIfPresent(String.self, forKey: .marketplaceID)
            pledge = try SourceAuthenticationAndPledgeHeritage.pledge(in: fields)
            platformURLs = try fields.decodeIfPresent([PlatformURL].self, forKey: .platformURLs)
            downloadURL = try fields.decodeIfPresent(String.self, forKey: .downloadURL)
            tracks = try Self.releaseTracks(in: fields)
        }

        private static func releaseTracks(in fields: KeyedDecodingContainer<CodingKeys>) throws -> [Track] {
            var tracks = try fields.decodeIfPresent([Track].self, forKey: .releaseChannels) ?? []
            guard Set(tracks.map(\.track)).count == tracks.count else { throw Rejection.duplicate }
            if !tracks.contains(where: { $0.track == "stable" }) {
                if let versions = try fields.decodeIfPresent([Release].self, forKey: .versions) {
                    if !versions.isEmpty { tracks.append(Track(track: "stable", releases: versions)) }
                } else if tracks.isEmpty || fields.contains(.version) {
                    let beta = try fields.decodeIfPresent(Bool.self, forKey: .beta) ?? false
                    let name = beta ? "nightly" : "stable"
                    if !tracks.contains(where: { $0.track == name }) {
                        tracks.append(Track(track: name, releases: [try Release(legacy: fields)]))
                    }
                }
            }
            guard !tracks.isEmpty, tracks.allSatisfy({ !$0.releases.isEmpty }) else { throw Rejection.invalid }
            return tracks
        }

        func project(remainingReleases: Int) throws -> DecodedCatalogApp {
            let versionCount = tracks.reduce(0) { $0 + $1.releases.count }
            guard versionCount <= remainingReleases, screenshots.count <= SourceApplication.maximumScreenshots,
                  platformURLs?.isEmpty != true else { throw Rejection.invalid }
            var releases: [DecodedCatalogRelease] = []
            var seen = Set<ReleaseIdentity>()
            for track in tracks {
                let key = try ReleaseTrackID(identifier(track.track, maximum: 128))
                for wire in track.releases {
                    guard marketplaceID == nil || wire.buildVersion != nil else { throw Rejection.invalid }
                    let release = try wire.project(track: key)
                    guard seen.insert(ReleaseIdentity(release)).inserted else { throw Rejection.duplicate }
                    releases.append(release)
                }
            }

            let downloads = try platformURLs?.map { try $0.project() } ?? []
            guard Set(downloads.map(\.platform)).count == downloads.count else { throw Rejection.duplicate }
            let entitlements = try permissions?.entitlements.map { try $0.project() } ?? []
            let privacy = try permissions?.privacy.map { try $0.project() } ?? []
            let names = (entitlements + privacy).map(\.identifier)
            guard names.count <= SourceApplication.maximumPermissions else { throw Rejection.invalid }
            guard Set(names).count == names.count else { throw Rejection.duplicate }

            return try DecodedCatalogApp(bundleID: bundleID(bundle), name: CatalogText(name),
                developer: optionalText(developer), summary: optionalText(summary), subtitle: optionalText(subtitle),
                category: optionalText(category?.lowercased()), icon: artwork(iconURL),
                screenshots: screenshots.map { try $0.project() }, entitlements: entitlements, privacy: privacy,
                releases: releases, platformURLs: downloads, fallbackDownloadURL: downloadURL.map(link),
                marketplaceID: marketplaceID.map { try CatalogText($0, maximumUTF8Count: 256) }, pledge: pledge)
        }
    }

    struct Track: Decodable {
        let track: String
        let releases: [Release]
    }

    struct Release: Decodable {
        let version: String
        let buildVersion: String?
        let date: WireDate
        let localizedDescription: String?
        let downloadURL: String
        let size: UInt64
        let sha256: String?
        let minOSVersion: String?
        let maxOSVersion: String?

        private enum CodingKeys: String, CodingKey {
            case version, buildVersion, date, localizedDescription, downloadURL, size, sha256, minOSVersion, maxOSVersion
        }

        init(from decoder: any Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            version = try fields.decode(String.self, forKey: .version)
            buildVersion = try fields.decodeIfPresent(String.self, forKey: .buildVersion)
            date = try fields.decode(WireDate.self, forKey: .date)
            localizedDescription = try fields.decodeIfPresent(String.self, forKey: .localizedDescription)
            downloadURL = try fields.decode(String.self, forKey: .downloadURL)
            size = try fields.decode(UInt64.self, forKey: .size)
            sha256 = try fields.decodeIfPresent(String.self, forKey: .sha256)
            minOSVersion = try fields.decodeIfPresent(String.self, forKey: .minOSVersion)
            maxOSVersion = try fields.decodeIfPresent(String.self, forKey: .maxOSVersion)
        }

        init(legacy fields: KeyedDecodingContainer<App.CodingKeys>) throws {
            version = try fields.decode(String.self, forKey: .version)
            buildVersion = nil
            date = try fields.decode(WireDate.self, forKey: .versionDate)
            localizedDescription = try fields.decodeIfPresent(String.self, forKey: .versionDescription)
            downloadURL = try fields.decode(String.self, forKey: .downloadURL)
            size = try fields.decode(UInt64.self, forKey: .size)
            sha256 = nil
            minOSVersion = nil
            maxOSVersion = nil
        }

        func project(track: ReleaseTrackID) throws -> DecodedCatalogRelease {
            guard (1...ArchivePolicy.maximumCompressedInputBytes).contains(size) else { throw Rejection.invalid }
            let version = try ReleaseVersion(identifier(version, maximum: 256))
            let build = try buildVersion.map { try ReleaseBuild(identifier($0, maximum: 128)) }
            let url = try link(downloadURL)
            let digest = try sha256.map { try ArtifactContentDigest(digest: SHA256Digest(hex: $0)) }
            let fields = ArtifactFields(url: url.absoluteString, size: size, contentDigest: digest?.digest)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            let descriptorDigest = try ArtifactDescriptorDigest(
                digest: LegacyAndModernSourceFormats.digest(encoder.encode(fields))
            )
            return try DecodedCatalogRelease(track: track, version: version, build: build, date: date.value,
                notes: optionalText(localizedDescription), downloadURL: url, contentDigest: digest,
                descriptorDigest: descriptorDigest, byteCount: size,
                operatingSystems: CatalogOSRange(minimum: minOSVersion.map(CatalogOSVersion.init),
                                                 maximum: maxOSVersion.map(CatalogOSVersion.init)))
        }
    }

    private struct ReleaseIdentity: Hashable {
        let track: ReleaseTrackID
        let version: ReleaseVersion
        let build: ReleaseBuild?
        let artifact: ArtifactDescriptorDigest

        init(_ value: DecodedCatalogRelease) {
            track = value.track
            version = value.version
            build = value.build
            artifact = value.descriptorDigest
        }
    }

    private struct ArtifactFields: Encodable {
        let url: String
        let size: UInt64
        let contentDigest: SHA256Digest?
    }

    struct PlatformURL: Decodable {
        let platform: String
        let downloadURL: String

        func project() throws -> DecodedCatalogPlatformURL {
            try DecodedCatalogPlatformURL(platform: ReleasePlatformID(identifier(platform, maximum: 64)), url: link(downloadURL))
        }
    }

    struct Screenshots: Decodable {
        let values: [Screenshot]

        private enum CodingKeys: String, CodingKey { case iphone, ipad }

        init(from decoder: any Decoder) throws {
            if let object = try? decoder.container(keyedBy: CodingKeys.self) {
                let phone = try object.decodeIfPresent([ScreenshotItem].self, forKey: .iphone) ?? []
                let tablet = try object.decodeIfPresent([ScreenshotItem].self, forKey: .ipad) ?? []
                values = phone.map { $0.screenshot(.iphone) } + tablet.map { $0.screenshot(.ipad) }
            } else {
                let scalar = try decoder.singleValueContainer()
                values = try scalar.decode([ScreenshotItem].self).map { $0.screenshot(.iphone) }
            }
        }
    }

    struct Screenshot {
        let url: String
        let width: Int16?
        let height: Int16?
        let device: CatalogScreenshotDevice

        func project() throws -> DecodedCatalogScreenshot {
            guard width.map({ $0 > 0 }) ?? true, height.map({ $0 > 0 }) ?? true else { throw Rejection.invalid }
            return try DecodedCatalogScreenshot(artwork: artwork(url), device: device, width: width, height: height)
        }
    }

    struct ScreenshotItem: Decodable {
        let imageURL: String
        let width: Int16?
        let height: Int16?

        private enum CodingKeys: String, CodingKey { case imageURL, width, height }

        init(from decoder: any Decoder) throws {
            if let scalar = try? decoder.singleValueContainer(), let url = try? scalar.decode(String.self) {
                imageURL = url
                width = nil
                height = nil
            } else {
                let object = try decoder.container(keyedBy: CodingKeys.self)
                imageURL = try object.decode(String.self, forKey: .imageURL)
                width = try object.decodeIfPresent(Int16.self, forKey: .width)
                height = try object.decodeIfPresent(Int16.self, forKey: .height)
            }
        }

        func screenshot(_ device: CatalogScreenshotDevice) -> Screenshot {
            Screenshot(url: imageURL, width: width, height: height, device: device)
        }
    }

    struct Permissions: Decodable {
        let entitlements: [Permission]
        let privacy: [Permission]

        private enum CodingKeys: String, CodingKey { case entitlements, privacy }

        init(from decoder: any Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            if fields.contains(.entitlements), try !fields.decodeNil(forKey: .entitlements) {
                let representation = try fields.superDecoder(forKey: .entitlements)
                if let object = try? representation.container(keyedBy: FieldName.self) {
                    // Entitlement values remain in the original bounded feed.
                    entitlements = object.allKeys.map(\.stringValue).sorted().map { Permission(name: $0, explanation: nil) }
                } else {
                    let values = try representation.singleValueContainer()
                    entitlements = try values.decode([EntitlementName].self).map { Permission(name: $0.name, explanation: nil) }
                }
            } else {
                entitlements = []
            }
            if fields.contains(.privacy), try !fields.decodeNil(forKey: .privacy) {
                let representation = try fields.superDecoder(forKey: .privacy)
                if let object = try? representation.container(keyedBy: FieldName.self) {
                    privacy = try object.allKeys.sorted { $0.stringValue < $1.stringValue }.map {
                        try Permission(name: $0.stringValue, explanation: object.decodeIfPresent(String.self, forKey: $0))
                    }
                } else {
                    let values = try representation.singleValueContainer()
                    privacy = try values.decode([LegacyPermission].self).map {
                        Permission(name: "NS\($0.name)UsageDescription", explanation: $0.usageDescription)
                    }
                }
            } else {
                privacy = []
            }
        }
    }

    struct Permission {
        let name: String
        let explanation: String?

        func project() throws -> CatalogPermission {
            try CatalogPermission(identifier: CatalogText(name, maximumUTF8Count: 512), explanation: optionalText(explanation))
        }
    }

    private struct LegacyPermission: Decodable {
        let name: String
        let usageDescription: String?
    }

    private struct EntitlementName: Decodable {
        let name: String

        init(from decoder: any Decoder) throws {
            if let scalar = try? decoder.singleValueContainer(), let name = try? scalar.decode(String.self) {
                self.name = name
            } else {
                name = try LegacyPermission(from: decoder).name
            }
        }
    }

    private struct FieldName: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    struct News: Decodable {
        let identifier: String
        let date: WireDate
        let title: String
        let caption: String
        let imageURL: String?
        let url: String?
        let appID: String?
        let notify: Bool?

        func project() throws -> DecodedCatalogNews {
            let item = try CatalogNewsItem(identifier: CatalogText(identifier, maximumUTF8Count: 256),
                title: CatalogText(title), body: CatalogText(caption), publishedAt: date.value, link: url.map(link))
            return try DecodedCatalogNews(item: item, appBundleID: appID.map(bundleID),
                                          artwork: imageURL.map(SourceFormatWire.artwork), requestsNotification: notify ?? false)
        }
    }

    struct WireDate: Decodable {
        let value: Date

        init(from decoder: any Decoder) throws {
            let text = try decoder.singleValueContainer().decode(String.self)
            guard text.utf8.count <= 64 else { throw Rejection.invalid }
            let parser = ISO8601DateFormatter()
            parser.formatOptions = [.withFullDate]
            let day = String(text.prefix(10))
            guard day.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil,
                  let calendarDate = parser.date(from: day), parser.string(from: calendarDate) == day else {
                throw Rejection.invalid
            }
            if text == day {
                value = calendarDate
                return
            }
            guard text.range(of: #"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?(Z|[+-]\d{2}:?\d{2})$"#,
                             options: .regularExpression) != nil else { throw Rejection.invalid }
            parser.formatOptions = text.contains(".") ? [.withInternetDateTime, .withFractionalSeconds] : [.withInternetDateTime]
            guard let date = parser.date(from: text) else { throw Rejection.invalid }
            value = date
        }
    }

    static func link(_ raw: String) throws -> URL {
        guard raw.utf8.count <= SourceURLIdentity.maximumURLUTF8Count,
              let url = URL(string: raw) else { throw Rejection.invalid }
        _ = try SourceURLIdentity(normalizing: url)
        return url
    }

    static func artwork(_ raw: String) throws -> CatalogArtwork { try CatalogArtwork(url: link(raw)) }

    static func optionalText(_ raw: String?) throws -> CatalogText? {
        guard let raw, !raw.isEmpty else { return nil }
        return try CatalogText(raw)
    }

    static func bundleID(_ raw: String) throws -> OriginalBundleID {
        guard raw.utf8.count <= 255 else { throw Rejection.invalid }
        let parts = raw.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count >= 2, parts.allSatisfy({ part in
            !part.isEmpty && part.utf8.allSatisfy {
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
            }
        }) else { throw Rejection.invalid }
        return OriginalBundleID(raw)
    }

    private static func identifier(_ raw: String, maximum: Int) throws -> String {
        guard !raw.isEmpty, raw.utf8.count <= maximum,
              !raw.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { throw Rejection.invalid }
        return raw
    }
}
