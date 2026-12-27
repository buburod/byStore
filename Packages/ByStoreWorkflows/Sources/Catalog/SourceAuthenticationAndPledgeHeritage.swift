import ByStoreDomain
import Foundation

/// Extracts descriptive data from bounded feed bytes. Source credentials and pledge claims
/// never become session, authorization or release-selection inputs.
enum SourceAuthenticationAndPledgeHeritage {
    struct LegacyUserInfo: Decodable {
        let tokenFieldPresent: Bool
        let skipPatreonDownloads: String?

        init(from decoder: any Decoder) throws {
            let fields = try decoder.singleValueContainer().decode([String: String].self)
            tokenFieldPresent = fields["patreonAccessToken"] != nil
            skipPatreonDownloads = fields["skipPatreonDownloads"]
        }
    }

    static func source(supportURL: URL?, userInfo: LegacyUserInfo?) throws -> CatalogSourceAuthenticationHeritage? {
        let token = userInfo?.tokenFieldPresent == true
        let skip = userInfo?.skipPatreonDownloads
        guard supportURL != nil || token || skip != nil else { return nil }
        return try CatalogSourceAuthenticationHeritage(supportURL: supportURL, legacyTokenFieldPresent: token,
            skipPatreonDownloads: skip)
    }

    static func pledge(in fields: KeyedDecodingContainer<SourceFormatWire.App.CodingKeys>) throws -> CatalogPledgeMetadata? {
        let isRequired = try fields.decodeIfPresent(Bool.self, forKey: .isPledgeRequired)
        let isPledged = try fields.decodeIfPresent(Bool.self, forKey: .isPledged)
        let isHidden = try fields.decodeIfPresent(Bool.self, forKey: .isHiddenWithoutPledge)
        let prefersCustom = try fields.decodeIfPresent(Bool.self, forKey: .prefersCustomPledge)
        let amount = try fields.decodeIfPresent(Decimal.self, forKey: .pledgeAmount)
        let currency = try fields.decodeIfPresent(String.self, forKey: .pledgeCurrency)
        guard isRequired != nil || isPledged != nil || isHidden != nil || prefersCustom != nil ||
              amount != nil || currency != nil else { return nil }
        let claim = try CatalogPledgeMetadata.LegacyClaim(isRequired: isRequired, isPledged: isPledged,
            isHidden: isHidden, prefersCustomPledge: prefersCustom, amount: amount, currency: currency)
        return try CatalogPledgeMetadata(legacyClaim: claim)
    }
}
