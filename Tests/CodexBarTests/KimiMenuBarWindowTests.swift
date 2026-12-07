import AppKit
import Foundation
import Testing
@testable import CodexBar
@testable import CodexBarCore

struct KimiMenuBarWindowTests {
    @Test
    func `monthly only quota reaches the automatic metric icon and switcher`() {
        let monthly = Self.monthly(used: 15)
        let snapshot = UsageSnapshot(primary: nil, secondary: nil, extraRateWindows: [monthly], updatedAt: Date())
        #expect(MenuBarMetricWindowResolver.rateWindow(
            preference: .automatic, provider: .kimi, snapshot: snapshot, supportsAverage: false) == monthly.window)
        let icon = IconRemainingResolver.resolvedPercents(snapshot: snapshot, style: .kimi, showUsed: false)
        #expect(icon.primary == 85)
        #expect(icon.secondary == nil)
        #expect(StatusItemController.switcherWeeklyMetricPercent(
            for: .kimi, snapshot: snapshot, showUsed: false) == 85)
    }

    @Test
    func `unknown monthly usage does not create a menu bar reading`() {
        let snapshot = UsageSnapshot(
            primary: nil, secondary: nil, extraRateWindows: [Self.monthly(used: 0, known: false)], updatedAt: Date())
        #expect(MenuBarMetricWindowResolver.rateWindow(
            preference: .automatic, provider: .kimi, snapshot: snapshot, supportsAverage: false) == nil)
        #expect(IconRemainingResolver.resolvedPercents(
            snapshot: snapshot, style: .kimi, showUsed: false).primary == nil)
        #expect(StatusItemController.switcherWeeklyMetricPercent(
            for: .kimi, snapshot: snapshot, showUsed: false) == nil)
    }

    @Test
    func `monthly total can be selected independently of shorter Code quotas`() {
        let choice = MenuBarPercentWindowPreference.extra(id: "kimi-monthly")
        #expect(MenuBarPercentWindowPreference.available(for: .kimi).contains(choice))
        #expect(choice.applied(to: .defaultLayout).lines == [[.icon, .extraPercent(id: "kimi-monthly")]])
    }

    @Test
    @MainActor
    func `monthly only percentage renders as remaining usage`() throws {
        let monthly = Self.monthly(used: 15)
        let snapshot = UsageSnapshot(primary: nil, secondary: nil, extraRateWindows: [monthly], updatedAt: Date())
        let automatic = try #require(MenuBarMetricWindowResolver.rateWindow(
            preference: .automatic, provider: .kimi, snapshot: snapshot, supportsAverage: false))
        let fixture = MenuBarLayoutRendererTests()
        let data = fixture.data(
            automaticUsedPercent: automatic.usedPercent,
            provider: .kimi,
            extraRateWindows: [MenuBarLayoutRenderExtra(monthly)])
        let renderer = MenuBarLayoutRenderer()
        let layouts = [
            MenuBarLayout(lines: [[.percent(window: .automatic)]]),
            MenuBarLayout(lines: [[.extraPercent(id: "kimi-monthly")]]),
        ]
        let rendered = layouts.map { renderer.render(
            layout: $0, data: data, icon: nil, options: fixture.options(showUsed: false)) }
        #expect(rendered.allSatisfy { $0.attributedTitle.string.contains("85%") })
        guard let directory = ProcessInfo.processInfo.environment["CODEXBAR_KIMI_RENDER_PROOF_DIR"] else { return }
        let image = NSImage(size: NSSize(width: 620, height: 170))
        image.lockFocus()
        NSColor.white.setFill()
        NSRect(x: 0, y: 0, width: 620, height: 170).fill()
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 16), .foregroundColor: NSColor.black,
        ]
        ("Kimi Code · Monthly quota · Synthetic data" as NSString).draw(
            at: NSPoint(x: 20, y: 130), withAttributes: attributes)
        for (index, result) in rendered.enumerated() {
            let label = index == 0 ? "Automatic:" : "Total usage selected:"
            let y = CGFloat(85 - index * 40)
            (label as NSString).draw(at: NSPoint(x: 20, y: y), withAttributes: attributes)
            let title = NSMutableAttributedString(attributedString: result.attributedTitle)
            title.addAttributes(attributes, range: NSRange(location: 0, length: title.length))
            title.draw(at: NSPoint(x: 230, y: y))
        }
        image.unlockFocus()
        let tiff = try #require(image.tiffRepresentation)
        let bitmap = try #require(NSBitmapImageRep(data: tiff))
        let png = try #require(bitmap.representation(using: .png, properties: [:]))
        try png.write(to: URL(fileURLWithPath: directory).appendingPathComponent("kimi-monthly-menu-bar.png"))
    }

    @Test
    func `exhausted membership takes precedence over reset Code windows`() throws {
        let monthly = Self.monthly(used: 100)
        let weekly = Self.window(used: 0, minutes: 10080)
        let session = Self.window(used: 0, minutes: 300)
        #expect(try Self.resolve(primary: weekly, secondary: session, extra: monthly) == monthly.window)
    }

    @Test(arguments: [
        nil,
        Self.monthly(used: 99),
        Self.monthly(used: 100, known: false),
        NamedRateWindow(id: "unrelated", title: "Other", window: Self.window(used: 100, minutes: nil)),
    ])
    func `only known exhausted monthly usage overrides the session`(extra: NamedRateWindow?) throws {
        let session = Self.window(used: 25, minutes: 300)
        #expect(try Self.resolve(
            primary: Self.window(used: 50, minutes: 10080),
            secondary: session,
            extra: extra) == session)
    }

    @Test(arguments: [false, true])
    func `Code exhaustion still takes precedence over partial membership`(weeklyExhausted: Bool) throws {
        let weekly = Self.window(used: weeklyExhausted ? 100 : 0, minutes: 10080)
        let session = Self.window(used: weeklyExhausted ? 0 : 100, minutes: 300)
        #expect(try Self.resolve(primary: weekly, secondary: session, extra: Self.monthly(used: 50)) ==
            (weeklyExhausted ? weekly : session))
    }

    @Test(arguments: [
        ProviderMenuBarMetric.primary,
        .secondary,
        .primaryAndSecondary,
        .tertiary,
        .extraUsage,
        .average,
        .monthlyPlan,
    ])
    func `explicit metrics keep their standard resolution`(metric: ProviderMenuBarMetric) {
        let resolution = Self.resolution(
            metric: metric,
            primary: Self.window(used: 0, minutes: 10080),
            secondary: Self.window(used: 0, minutes: 300),
            extra: Self.monthly(used: 100))
        guard case .unhandled = resolution else {
            Issue.record("Kimi must leave explicit metric selection to the standard resolver")
            return
        }
    }

    @Test
    func `status indicator resolves monthly automatically and preserves explicit Code windows`() {
        let weekly = Self.window(used: 20, minutes: 10080)
        let session = Self.window(used: 0, minutes: 300)
        let monthly = Self.monthly(used: 100)
        let snapshot = UsageSnapshot(
            primary: weekly, secondary: session, extraRateWindows: [monthly], updatedAt: Date())
        for (preference, expected) in [
            (MenuBarMetricPreference.automatic, monthly.window), (.primary, weekly), (.secondary, session),
        ] {
            #expect(MenuBarMetricWindowResolver.rateWindow(
                preference: preference, provider: .kimi, snapshot: snapshot, supportsAverage: false) == expected)
        }
    }

    private static func resolve(
        primary: RateWindow?, secondary: RateWindow?, extra: NamedRateWindow?) throws -> RateWindow?
    {
        guard case let .resolved(window) = resolution(
            metric: .automatic, primary: primary, secondary: secondary, extra: extra)
        else {
            Issue.record("Kimi automatic metric should resolve")
            return nil
        }
        return window
    }

    private static func resolution(
        metric: ProviderMenuBarMetric, primary: RateWindow?, secondary: RateWindow?, extra: NamedRateWindow?)
        -> ProviderMenuBarWindowResolution
    {
        let now = Date(timeIntervalSince1970: 1_788_000_000)
        return KimiProviderDescriptor.descriptor.presentation.menuBarWindow(context: .init(
            metric: metric,
            snapshot: UsageSnapshot(
                primary: primary, secondary: secondary, extraRateWindows: extra.map { [$0] }, updatedAt: now),
            supportsAverage: false,
            prioritizesExhaustedQuotas: false,
            now: now))
    }

    private static func monthly(used: Double, known: Bool = true) -> NamedRateWindow {
        NamedRateWindow(
            id: "kimi-monthly",
            title: "Total usage",
            window: self.window(used: used, minutes: ProviderPaceCapability.monthlyWindowSentinelMinutes),
            usageKnown: known)
    }

    private static func window(used: Double, minutes: Int?) -> RateWindow {
        RateWindow(usedPercent: used, windowMinutes: minutes, resetsAt: nil, resetDescription: nil)
    }
}
