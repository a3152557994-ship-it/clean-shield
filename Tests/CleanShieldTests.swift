import XCTest
import ImageIO
import UniformTypeIdentifiers
import UIKit
import WebKit
@testable import CleanShield

final class CleanShieldTests: XCTestCase {

    func testBlockerRuleOrderingPlacesIronWhitelistLast() throws {
        var config = ShieldBlockerConfig()
        config.customBlockedDomains = ["https://ads.badtracker.org/banner"]
        config.customWhitelistDomains = ["mybank.example.com"]
        config.blockJumpBannersPro = true

        let data = try BlockerRuleCompiler.compileJSONData(config: config, isPro: true)
        let parsed = try JSONSerialization.jsonObject(with: data) as? [[String: Any]]
        XCTAssertNotNil(parsed)
        guard let rules = parsed else { return }
        XCTAssertGreaterThan(rules.count, 50)

        // Verify the very last rules are `ignore-previous-rules` so banking/maps can never be broken
        let lastAction = (rules.last?["action"] as? [String: Any])?["type"] as? String
        XCTAssertEqual(lastAction, "ignore-previous-rules")

        // Verify custom blocked domain was sanitized and included before whitelist
        let allFilters = rules.compactMap { ($0["trigger"] as? [String: Any])?["url-filter"] as? String }
        XCTAssertTrue(allFilters.contains(where: { $0.contains("ads\\.badtracker\\.org") }))
        XCTAssertTrue(allFilters.contains(where: { $0.contains("mybank\\.example\\.com") }))
    }

    func testPhotoPrivacyScrubberStripsGPSAndEXIF() throws {
        // Create an opaque synthetic image with injected GPS & TIFF dictionaries
        let fmt = UIGraphicsImageRendererFormat.default()
        fmt.scale = 1.0
        fmt.opaque = true
        let img = UIGraphicsImageRenderer(size: CGSize(width: 120, height: 90), format: fmt).image { ctx in
            UIColor.systemTeal.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 120, height: 90))
        }
        let cgImg = try XCTUnwrap(img.cgImage)

        let rawWithGPS = NSMutableData()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(rawWithGPS, UTType.png.identifier as CFString, 1, nil))
        let dirtyProps: [CFString: Any] = [
            kCGImagePropertyGPSDictionary: [
                kCGImagePropertyGPSLatitude: 30.2741,
                kCGImagePropertyGPSLatitudeRef: "N",
                kCGImagePropertyGPSLongitude: 120.1551,
                kCGImagePropertyGPSLongitudeRef: "E"
            ],
            kCGImagePropertyTIFFDictionary: [
                kCGImagePropertyTIFFModel: "iPhone 17 Pro"
            ]
        ]
        CGImageDestinationAddImage(dest, cgImg, dirtyProps as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))

        let beforeReport = try XCTUnwrap(PhotoPrivacyScrubber.inspect(imageData: rawWithGPS as Data))
        XCTAssertTrue(beforeReport.hasGPS)
        XCTAssertEqual(beforeReport.deviceModel, "iPhone 17 Pro")

        let scrubbed = try XCTUnwrap(PhotoPrivacyScrubber.stripMetadata(from: rawWithGPS as Data))
        let afterReport = try XCTUnwrap(PhotoPrivacyScrubber.inspect(imageData: scrubbed))
        XCTAssertFalse(afterReport.hasGPS)
        XCTAssertNil(afterReport.latitude)
        XCTAssertNil(afterReport.deviceModel)
        XCTAssertEqual(afterReport.pixelWidth, 120)
        XCTAssertEqual(afterReport.pixelHeight, 90)
    }

    func testAuditCatalogCompletenessAndScoring() {
        XCTAssertEqual(AuditCatalog.items.count, 30)
        let freeItems = AuditCatalog.items.filter(\.isFreeTier)
        XCTAssertEqual(freeItems.count, 10)

        let emptyScore = AuditCatalog.calculateScore(completedIDs: [])
        XCTAssertEqual(emptyScore, 15)

        let fullIDs = Set(AuditCatalog.items.map(\.id))
        let fullScore = AuditCatalog.calculateScore(completedIDs: fullIDs)
        XCTAssertEqual(fullScore, 100)
    }

    @MainActor
    func testExpanded800DomainsAnd80AntiJumpSelectorsCompileInWebKitContentBlocker() async throws {
        let totalDomains = BlockerRuleCompiler.adDomains.count + BlockerRuleCompiler.trackerDomains.count
        XCTAssertGreaterThanOrEqual(totalDomains, 800, "Must contain 800+ real ad & tracker domains")
        XCTAssertEqual(
            Set(BlockerRuleCompiler.adDomains + BlockerRuleCompiler.trackerDomains).count,
            totalDomains,
            "All ad & tracker domains must be unique"
        )
        for dom in BlockerRuleCompiler.adDomains + BlockerRuleCompiler.trackerDomains {
            XCTAssertNotNil(BlockerRuleCompiler.sanitizeDomain(dom), "Invalid domain format: \(dom)")
        }

        XCTAssertGreaterThanOrEqual(
            BlockerRuleCompiler.totalAntiJumpSelectorCount,
            80,
            "Must contain 80+ anti-jump & anti-overlay CSS selectors"
        )

        let coveredSites = Set(BlockerRuleCompiler.siteSpecificAntiJumpRules.flatMap(\.domains))
        for expected in ["zhihu.com", "baidu.com", "csdn.net", "xiaohongshu.com", "weibo.com", "bilibili.com", "toutiao.com", "sohu.com", "163.com"] {
            XCTAssertTrue(coveredSites.contains(expected), "Missing mobile anti-jump site coverage for \(expected)")
        }

        // Compile full Pro ruleset (including all 800+ domains, 80+ anti-jump CSS rules & iron whitelist) inside real WebKit engine!
        var proConfig = ShieldBlockerConfig()
        proConfig.blockWebAds = true
        proConfig.blockTrackers = true
        proConfig.enableIronWhitelist = true
        proConfig.blockJumpBannersPro = true
        proConfig.customBlockedDomains = ["popup.malicious-example.net"]
        proConfig.customWhitelistDomains = ["trusted.partner-example.com"]

        let jsonData = try BlockerRuleCompiler.compileJSONData(config: proConfig, isPro: true)
        let jsonString = try XCTUnwrap(String(data: jsonData, encoding: .utf8))
        XCTAssertLessThan(jsonData.count, 5 * 1024 * 1024, "Compiled JSON must stay compact and well under Safari limits")

        let compiledRuleList = try await WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: "CleanShieldProValidationTest",
            encodedContentRuleList: jsonString
        )
        XCTAssertNotNil(compiledRuleList, "WebKit Content Blocker engine must compile all rules with zero syntax/regex/CSS errors")
        try? await WKContentRuleListStore.default().removeContentRuleList(forIdentifier: "CleanShieldProValidationTest")

        // Also verify default Free tier ruleset compiles cleanly in WebKit
        let freeData = try BlockerRuleCompiler.compileJSONData(config: ShieldBlockerConfig(), isPro: false)
        let freeString = try XCTUnwrap(String(data: freeData, encoding: .utf8))
        let compiledFreeList = try await WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: "CleanShieldFreeValidationTest",
            encodedContentRuleList: freeString
        )
        XCTAssertNotNil(compiledFreeList)
        try? await WKContentRuleListStore.default().removeContentRuleList(forIdentifier: "CleanShieldFreeValidationTest")
    }
}
