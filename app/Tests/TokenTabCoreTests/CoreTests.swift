// Parity tests for the Swift core — ported from ../../test/core.test.mjs.
// Same fixtures, same expected numbers, so the native engine reconciles with the
// audited JS engine (and thus with ccusage). Synthetic values only — no real content.

import XCTest
@testable import TokenTabCore

private func date(_ iso: String) -> Date {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime]
    return f.date(from: iso)!
}

private func u(_ i: Int, _ cc: Int, _ cr: Int, _ o: Int) -> TokenUsage {
    TokenUsage(input: i, cacheCreate: cc, cacheRead: cr, output: o)
}

private func rec(messageId: String = "m1", requestId: String? = "r1",
                 model: String = "claude-opus-4-8", usage: TokenUsage = u(10, 20, 30, 5),
                 timestamp: String? = "2026-06-20T12:00:00Z", isSidechain: Bool = false) -> UsageRecord {
    UsageRecord(messageId: messageId, requestId: requestId, model: model, usage: usage,
                timestamp: timestamp.map(date), isSidechain: isSidechain)
}

final class CoreTests: XCTestCase {

    func testUsageSumAllFourClasses() {
        XCTAssertEqual(u(1, 2, 4, 8).sum, 15)
        XCTAssertEqual(TokenUsage().sum, 0)
    }

    func testSingleRecordAggregates() {
        let a = aggregate([rec()])
        XCTAssertEqual(a.total, 65)
        XCTAssertEqual(a.byClass.input, 10)
        XCTAssertEqual(a.byClass.cacheCreate, 20)
        XCTAssertEqual(a.byClass.cacheRead, 30)
        XCTAssertEqual(a.byClass.output, 5)
        XCTAssertEqual(a.bySurface[.subscription], 65)
        XCTAssertEqual(a.byModel["claude-opus-4-8"], 65)
        XCTAssertEqual(a.counted, 1)
    }

    func testDedupKeepLast() {
        let partial = rec(usage: u(5, 1151, 34462, 2))   // 35620
        let final = rec(usage: u(5, 1151, 34462, 227))   // 35845
        let a = aggregate([partial, final])
        XCTAssertEqual(a.counted, 1)
        XCTAssertEqual(a.duplicatesDropped, 1)
        XCTAssertEqual(a.total, 35845, "keep-last: final (larger output) wins")
        XCTAssertEqual(a.byClass.output, 227)
    }

    func testMissingRequestIdAlwaysCounted() {
        let a = aggregate([rec(messageId: "m9", requestId: nil),
                           rec(messageId: "m9", requestId: nil)])
        XCTAssertEqual(a.counted, 2)
        XCTAssertTrue(a.approximate)
    }

    func testSidechainIsRealSpendAndSplits() {
        let a = aggregate([rec(messageId: "m1"),
                           rec(messageId: "m2", requestId: "r2", isSidechain: true)])
        XCTAssertEqual(a.counted, 2)
        XCTAssertEqual(a.total, 130)
        XCTAssertEqual(a.split.mainTokens, 65)
        XCTAssertEqual(a.split.subTokens, 65)
    }

    func testSurfaceRouting() {
        XCTAssertEqual(ModelUtil.classifySurface("claude-opus-4-8"), .subscription)
        XCTAssertEqual(ModelUtil.classifySurface("claude-fable-5"), .subscription)
        XCTAssertEqual(ModelUtil.classifySurface("sonnet"), .subscription)
        XCTAssertEqual(ModelUtil.classifySurface("us.anthropic.claude-3-5-sonnet-20241022-v2:0"), .bedrock)
        XCTAssertEqual(ModelUtil.classifySurface("anthropic.claude-3-haiku-20240307-v1:0"), .bedrock)
        XCTAssertEqual(ModelUtil.classifySurface("eu.anthropic.claude-sonnet-4-20250514-v1:0"), .bedrock)
        XCTAssertEqual(ModelUtil.classifySurface("apac.anthropic.claude-opus-4-1-20250101-v1:0"), .bedrock)
        XCTAssertEqual(ModelUtil.classifySurface("us-gov.anthropic.claude-3-5-haiku-20241022-v1:0"), .bedrock)
        XCTAssertEqual(ModelUtil.classifySurface("<synthetic>"), .untracked)
        XCTAssertEqual(ModelUtil.classifySurface("gpt-5.5"), .untracked)
    }

    func testResolveSurfacePrecedence() {
        // In-app choice wins over everything.
        XCTAssertEqual(resolveSurface(inApp: .bedrock, envOverride: .subscription,
                                      forceBedrock: false, dominant: .subscription), .bedrock)
        // No in-app choice → env override wins over the flag and dominant.
        XCTAssertEqual(resolveSurface(inApp: nil, envOverride: .subscription,
                                      forceBedrock: true, dominant: .bedrock), .subscription)
        // No in-app, no env → the bedrock flag forces bedrock.
        XCTAssertEqual(resolveSurface(inApp: nil, envOverride: nil,
                                      forceBedrock: true, dominant: .subscription), .bedrock)
        // Nothing set → auto-detected dominant.
        XCTAssertEqual(resolveSurface(inApp: nil, envOverride: nil,
                                      forceBedrock: false, dominant: .subscription), .subscription)
    }

    func testOneMSuffixNormalizes() {
        let n = ModelUtil.normalize("claude-opus-4-8[1m]")
        XCTAssertEqual(n.base, "claude-opus-4-8")
        XCTAssertTrue(n.oneM)
        XCTAssertEqual(ModelUtil.classifySurface("claude-opus-4-8[1m]"), .subscription)
    }

    func testUnknownModelStillCounts() {
        let a = aggregate([rec(messageId: "mx", requestId: "rx", model: "totally-unknown-model")])
        XCTAssertEqual(a.total, 65)
        XCTAssertEqual(a.bySurface[.untracked], 65)
    }

    func testWindowActiveResetExactNoGuessedPct() {
        let now = date("2026-06-20T18:00:00Z")
        let records = [
            rec(messageId: "y", requestId: "yr", timestamp: "2026-06-19T10:00:00Z", isSidechain: false),
            rec(messageId: "a1", requestId: "ar1", usage: u(200, 0, 0, 0), timestamp: "2026-06-20T16:30:00Z"),
            rec(messageId: "a2", requestId: "ar2", usage: u(100, 0, 0, 0), timestamp: "2026-06-20T17:00:00Z"),
        ]
        let a = aggregate(records, options: AggregateOptions(now: now))
        XCTAssertTrue(a.window.active)
        XCTAssertEqual(a.window.tokens, 300)
        XCTAssertEqual(a.window.calibratedCap, 65)
        XCTAssertNil(a.window.tokenPct, "never invent a % without a cap")
        XCTAssertEqual(a.window.resetAt, date("2026-06-20T21:30:00Z"))
        XCTAssertEqual(a.window.secondsToReset(now: now)!, 3.5 * 3600, accuracy: 0.5)
    }

    func testWindowCapGivesPct() {
        let now = date("2026-06-20T18:00:00Z")
        let records = [
            rec(messageId: "a1", requestId: "ar1", usage: u(200, 0, 0, 0), timestamp: "2026-06-20T16:30:00Z"),
            rec(messageId: "a2", requestId: "ar2", usage: u(100, 0, 0, 0), timestamp: "2026-06-20T17:00:00Z"),
        ]
        let a = aggregate(records, options: AggregateOptions(now: now, cap: 600))
        XCTAssertEqual(a.window.tokenPct, 50)
    }

    /// The framing fix: a "% left" must always mean quota, never the clock. Without a cap
    /// there is NO quota %, even though the window is active and most of its TIME is left —
    /// that time is exposed only as a fraction (for the countdown ring), never as a percent.
    func testRunwayFramingTimeNeverPosesAsQuota() {
        let now = date("2026-06-20T18:00:00Z")
        let records = [
            rec(messageId: "a1", requestId: "ar1", usage: u(200, 0, 0, 0), timestamp: "2026-06-20T16:30:00Z"),
            rec(messageId: "a2", requestId: "ar2", usage: u(100, 0, 0, 0), timestamp: "2026-06-20T17:00:00Z"),
        ]
        // No cap → no quota %, but 70% of the 5h window's time remains (3.5h of 5h).
        let noCap = aggregate(records, options: AggregateOptions(now: now))
        XCTAssertNil(noCap.window.quotaLeftPercent(), "no cap → never report time as a quota %")
        XCTAssertEqual(noCap.window.timeLeftFraction(now: now)!, 0.7, accuracy: 0.01)

        // With a cap the quota % is real and token-based (100 − 50% used), not time-derived.
        let capped = aggregate(records, options: AggregateOptions(now: now, cap: 600))
        XCTAssertEqual(capped.window.quotaLeftPercent(), 50)

        // Idle window: neither basis exists.
        let idle = aggregate([rec(messageId: "y", requestId: "yr", usage: u(1000, 0, 0, 0), timestamp: "2026-06-19T10:00:00Z")],
                             options: AggregateOptions(now: now))
        XCTAssertNil(idle.window.quotaLeftPercent())
        XCTAssertNil(idle.window.timeLeftFraction(now: now))
    }

    func testCalibrateCapFromLiveSessionPct() {
        // cap ≈ tokens / (pct/100). 300 tokens at 50% → 600 (inverse of testWindowCapGivesPct).
        XCTAssertEqual(calibrateCap(windowTokens: 300, sessionPct: 50), 600)
        XCTAssertEqual(calibrateCap(windowTokens: 1000, sessionPct: 10), 10_000)
        // Below the trust floor (default 10%) we decline — a tiny sample makes a noisy cap.
        XCTAssertNil(calibrateCap(windowTokens: 300, sessionPct: 9))
        XCTAssertNil(calibrateCap(windowTokens: 300, sessionPct: 1))
        // No tokens in the window → nothing to calibrate from.
        XCTAssertNil(calibrateCap(windowTokens: 0, sessionPct: 50))
    }

    /// The admissibility overload — the rule the refresh loop and `--probe` share, so the
    /// diagnostic can't advertise a cap the app refuses to learn. Each guard gets a case.
    func testCalibrateCapFromLiveReadingRequiresTheCurrentBlock() {
        let now = date("2026-06-23T10:00:00Z")
        // A block that began at 08:00 and resets at 13:00 (5h), 500 tokens in so far.
        let window = WindowStats(active: true, tokens: 500,
                                 resetAt: date("2026-06-23T13:00:00Z"),
                                 blockSeconds: 5 * 3600, cap: 0, calibratedCap: 0)
        let inBlock = LiveUsage(sessionPct: 50, capturedAt: date("2026-06-23T09:58:00Z"))
        XCTAssertEqual(calibrateCap(from: inBlock, window: window, now: now), 1000,
                       "a fresh reading from inside this block is what calibration is for")

        // THE BUG: captured at 07:59, one minute before this block began — so it describes
        // the PREVIOUS block. It is still "fresh" (2 minutes inside the 360s TTL as of the
        // 08:01 refresh), which is exactly why freshness alone was not enough. Here that
        // pre-reset 50% would divide this block's 500 tokens and learn a cap of 1000 for a
        // window whose real cap is far larger.
        let previousBlock = LiveUsage(sessionPct: 50, capturedAt: date("2026-06-23T07:59:00Z"))
        XCTAssertNil(calibrateCap(from: previousBlock, window: window, now: date("2026-06-23T08:01:00Z")),
                     "a reading from the previous block is not evidence about this one")
        XCTAssertTrue(previousBlock.isFresh(now: date("2026-06-23T08:01:00Z")),
                      "and it really is fresh — freshness is not the check that catches it")

        // Exactly at the block boundary counts as inside it (>=). Read at 08:02, so the
        // reading is also still fresh — the two guards are independent and this case is
        // isolating the boundary one.
        let atBoundary = LiveUsage(sessionPct: 50, capturedAt: date("2026-06-23T08:00:00Z"))
        XCTAssertEqual(calibrateCap(from: atBoundary, window: window, now: date("2026-06-23T08:02:00Z")), 1000)

        // Stale, no percentage, no capture time, idle window, below the floor: all decline.
        XCTAssertNil(calibrateCap(from: LiveUsage(sessionPct: 50, capturedAt: date("2026-06-23T09:00:00Z")),
                                  window: window, now: now), "an hour old is past the TTL")
        XCTAssertNil(calibrateCap(from: LiveUsage(capturedAt: date("2026-06-23T09:58:00Z")),
                                  window: window, now: now), "no session %")
        XCTAssertNil(calibrateCap(from: LiveUsage(sessionPct: 50), window: window, now: now),
                     "no capture time — nothing to place in a block")
        let idle = WindowStats(active: false, tokens: 0, resetAt: nil,
                               blockSeconds: 5 * 3600, cap: 0, calibratedCap: 0)
        XCTAssertNil(calibrateCap(from: inBlock, window: idle, now: now),
                     "no active block to attribute the reading to")
        XCTAssertNil(calibrateCap(from: LiveUsage(sessionPct: 9, capturedAt: date("2026-06-23T09:58:00Z")),
                                  window: window, now: now), "below calibrateCap's minPct floor")
    }

    func testLiveFreshness() {
        let now = date("2026-06-23T10:00:00Z")
        XCTAssertTrue(LiveUsage(sessionPct: 9, capturedAt: date("2026-06-23T09:55:00Z")).isFresh(now: now),
                      "5 minutes old is fresh")
        XCTAssertTrue(LiveUsage(sessionPct: 9, capturedAt: date("2026-06-23T09:54:00Z")).isFresh(now: now),
                      "one-minute scheduling slack remains fresh after the expected 5-minute cadence")
        XCTAssertFalse(LiveUsage(sessionPct: 9, capturedAt: date("2026-06-23T09:53:59Z")).isFresh(now: now),
                       "a missed helper run must not keep posing as live")
        XCTAssertFalse(LiveUsage(sessionPct: 9, capturedAt: date("2026-06-23T09:30:00Z")).isFresh(now: now),
                       "30 minutes old is stale")
        XCTAssertTrue(LiveUsage(sessionPct: 9, capturedAt: date("2026-06-23T10:00:30Z")).isFresh(now: now),
                      "tolerate minor clock skew (sidecar slightly ahead)")
        XCTAssertFalse(LiveUsage(sessionPct: 9, capturedAt: nil).isFresh(now: now),
                       "no timestamp is never fresh")
    }

    func testWindowIdle() {
        let now = date("2026-06-20T18:00:00Z")
        let a = aggregate([rec(messageId: "y", requestId: "yr", usage: u(1000, 0, 0, 0), timestamp: "2026-06-19T10:00:00Z")],
                          options: AggregateOptions(now: now))
        XCTAssertFalse(a.window.active)
        XCTAssertEqual(a.window.tokens, 0)
        XCTAssertNil(a.window.secondsToReset(now: now))
    }

    func testRolling5hHalfOpen() {
        let now = date("2026-06-20T18:00:00Z")
        let within = rec(messageId: "a", requestId: "1", timestamp: "2026-06-20T15:00:00Z")   // 3h ago
        let edgeOut = rec(messageId: "b", requestId: "2", timestamp: "2026-06-20T12:30:00Z")  // 5.5h ago
        let a = aggregate([within, edgeOut], options: AggregateOptions(now: now))
        XCTAssertEqual(a.rolling5h, 65)
        XCTAssertEqual(a.total, 130)
    }

    func testPricingOpus() {
        // opus-4-8: input 5, output 25, cacheWrite 6.25, cacheRead 0.5 (per 1M).
        let (usd, priced) = Pricing().cost(u(10, 20, 30, 5), model: "claude-opus-4-8")
        XCTAssertTrue(priced)
        // Split into sub-expressions so the type-checker doesn't time out on the
        // mixed Int/Double literal arithmetic (Swift 6.1.x).
        let input: Double = 10.0 * 5.0
        let cacheWrite: Double = 20.0 * 6.25
        let cacheRead: Double = 30.0 * 0.5
        let output: Double = 5.0 * 25.0
        let expected: Double = (input + cacheWrite + cacheRead + output) / 1_000_000.0
        XCTAssertEqual(usd, expected, accuracy: 1e-12)
    }

    func testPricingSonnet5() {
        // sonnet-5: $2/$10 list rate (the launch price made permanent); "sonnet" (Sonnet 5.6) costs the same.
        let direct = Pricing().cost(u(1_000_000, 0, 0, 1_000_000), model: "claude-sonnet-5")
        XCTAssertTrue(direct.priced)
        XCTAssertEqual(direct.usd, 12, accuracy: 1e-12) // 2 input + 10 output
        let alias = Pricing().cost(u(0, 0, 0, 1_000_000), model: "sonnet")
        XCTAssertEqual(alias.usd, 10, accuracy: 1e-12)
    }

    func testPricingPerModelCacheReadOverride() {
        // Opus 5.5 reads at 0.05x input, Fable 5.1 at 0.025x; writes keep the 1.25x default.
        let opus = Pricing().cost(u(0, 1_000_000, 1_000_000, 0), model: "claude-opus-5-5")
        XCTAssertEqual(opus.usd, 5.2, accuracy: 1e-12) // 4 x 1.25 write + 4 x 0.05 read
        let fable = Pricing().cost(u(0, 0, 1_000_000, 0), model: "claude-fable-5-1[1m]")
        XCTAssertEqual(fable.usd, 0.25, accuracy: 1e-12)
        let alias = Pricing().cost(u(0, 0, 1_000_000, 0), model: "opus")
        XCTAssertEqual(alias.usd, 0.2, accuracy: 1e-12)
        XCTAssertEqual(Fmt.modelName("claude-opus-5-5"), "Opus 5.5")
        XCTAssertEqual(Fmt.modelName("claude-fable-5-1"), "Fable 5.1")
    }

    func testPricingHaiku55LongPromptCard() {
        // Exactly 100K prompt tokens is still the standard card, however large the output.
        let standard = Pricing().cost(u(100_000, 0, 0, 1_000_000), model: "claude-haiku-5-5")
        XCTAssertEqual(standard.usd, 0.51, accuracy: 1e-12)
        // One value serves both cards from a single cached resolution; cache reads count
        // toward prompt length.
        let pricing = Pricing()
        let short = pricing.cost(u(1_000, 0, 0, 1_000_000), model: "haiku")
        let long = pricing.cost(u(1, 0, 1_000_000, 0), model: "haiku")
        XCTAssertEqual(short.usd, 0.5001, accuracy: 1e-12)
        XCTAssertEqual(long.usd, 0.0500005, accuracy: 1e-12)
        XCTAssertEqual(pricing.rateResolutionCount, 1)
    }

    func testPricingMemoizesRepeatedModelResolution() {
        let pricing = Pricing()
        let usage = u(10, 0, 0, 5)
        let model = "us.anthropic.claude-opus-4-8-20251101-v1:0"

        let first = pricing.cost(usage, model: model)
        _ = pricing.cost(usage, model: model)
        let third = pricing.cost(usage, model: model)

        XCTAssertEqual(pricing.rateResolutionCount, 1)
        XCTAssertTrue(third.priced)
        XCTAssertEqual(third.usd, first.usd, accuracy: 1e-12)
    }

    /// The unpriced branch is what keeps an unknown model from re-running the regex
    /// canonicalizer for every record, so it has to memoize the miss too.
    func testPricingMemoizesUnpricedModelResolution() {
        let pricing = Pricing()
        let usage = u(10, 0, 0, 5)

        _ = pricing.cost(usage, model: "gpt-5.5")
        _ = pricing.cost(usage, model: "gpt-5.5")
        let third = pricing.cost(usage, model: "gpt-5.5")

        XCTAssertEqual(pricing.rateResolutionCount, 1)
        XCTAssertFalse(third.priced)
        XCTAssertEqual(third.usd, 0, accuracy: 1e-12)
    }

    func testPricingResolvesEachModelProviderPairOnce() {
        let pricing = Pricing()
        let usage = u(10, 0, 0, 5)

        _ = pricing.cost(usage, model: "claude-opus-4-8")
        _ = pricing.cost(usage, model: "claude-sonnet-4-5")
        _ = pricing.cost(usage, model: "gpt-5.3-codex", provider: "codex")
        _ = pricing.cost(usage, model: "claude-opus-4-8")
        _ = pricing.cost(usage, model: "gpt-5.3-codex", provider: "codex")

        XCTAssertEqual(pricing.rateResolutionCount, 3)
    }

    func testPricingUnknownUnpriced() {
        let (usd, priced) = Pricing().cost(u(10, 0, 0, 5), model: "gpt-5.5")
        XCTAssertFalse(priced)
        XCTAssertEqual(usd, 0)
    }

    func testBedrockCanonicalizes() {
        XCTAssertEqual(Pricing.canonicalModelId("us.anthropic.claude-opus-4-8-20251101-v1:0"), "claude-opus-4-8")
        XCTAssertEqual(Pricing.canonicalModelId("claude-opus-4-8[1m]"), "claude-opus-4-8")
    }

    // MARK: - Burn-path aggregate fields (Swift-only; no JS twin → live here, not in ParityTests).

    func testLastHourTokensWindow() {
        let now = date("2026-06-20T18:00:00Z")
        let within = rec(messageId: "a", requestId: "1",
                         usage: u(10, 0, 0, 0), timestamp: "2026-06-20T17:30:00Z")   // 30m ago
        let outside = rec(messageId: "b", requestId: "2",
                          usage: u(20, 0, 0, 0), timestamp: "2026-06-20T16:30:00Z")  // 90m ago
        let a = aggregate([within, outside], options: AggregateOptions(now: now))
        XCTAssertEqual(a.lastHourTokens, 10, "only the record inside the last hour counts to burn")
        XCTAssertEqual(a.total, 30, "both still in all-time total")
    }

    func testTodaySplitMainVsSub() {
        let now = date("2026-06-20T18:00:00Z")
        let main = rec(messageId: "a", requestId: "1", usage: u(10, 0, 0, 0),
                       timestamp: "2026-06-20T12:00:00Z", isSidechain: false)
        let sub  = rec(messageId: "b", requestId: "2", usage: u(7, 0, 0, 0),
                       timestamp: "2026-06-20T12:30:00Z", isSidechain: true)
        let old  = rec(messageId: "c", requestId: "3", usage: u(99, 0, 0, 0),
                       timestamp: "2026-06-10T12:00:00Z", isSidechain: false)  // not today
        let a = aggregate([main, sub, old], options: AggregateOptions(now: now))
        XCTAssertEqual(a.todaySplit.mainTokens, 10)
        XCTAssertEqual(a.todaySplit.subTokens, 7)
        XCTAssertEqual(a.todaySplit.total, 17, "old record is excluded from today's split")
        XCTAssertEqual(a.split.mainTokens, 109, "all-time split still includes the old main record")
    }

    func testCostWindowsMirrorTokenWindows() {
        let now = date("2026-06-20T18:00:00Z")
        // $5 each (1M input tokens at $5/M opus-4-8).
        let recent = rec(messageId: "t", requestId: "1", model: "claude-opus-4-8",
                         usage: u(1_000_000, 0, 0, 0), timestamp: "2026-06-20T17:30:00Z") // today + 5h + 1h
        let older  = rec(messageId: "o", requestId: "2", model: "claude-opus-4-8",
                         usage: u(1_000_000, 0, 0, 0), timestamp: "2026-06-10T10:00:00Z") // all-time only
        let a = aggregate([recent, older], options: AggregateOptions(now: now), costModel: Pricing())
        XCTAssertEqual(a.cost?.total ?? .nan, 10, accuracy: 1e-9, "both records")
        XCTAssertEqual(a.cost?.today ?? .nan, 5, accuracy: 1e-9, "only the recent one")
        XCTAssertEqual(a.cost?.rolling5h ?? .nan, 5, accuracy: 1e-9)
        XCTAssertEqual(a.cost?.lastHour ?? .nan, 5, accuracy: 1e-9, "30m ago is inside the burn hour")
    }

    // MARK: - dailyHistory
    //
    // Day bucketing is LOCAL-time, so these assert TZ-robust facts only: timestamps sit at
    // noon UTC and ≥48h apart (distinct local days in any zone), and "today" is stamped at
    // the exact `now` instant (always the last bucket).

    func testDailyHistoryContiguousAndTotals() {
        let now = date("2026-06-20T12:00:00Z")
        let records = [
            rec(messageId: "t", requestId: "tr", usage: u(10, 0, 0, 5), timestamp: "2026-06-20T12:00:00Z"), // today, 15
            rec(messageId: "a", requestId: "ar", usage: u(100, 0, 0, 0), timestamp: "2026-06-18T12:00:00Z"), // -2d, 100
            rec(messageId: "b", requestId: "br", usage: u(0, 0, 0, 7), timestamp: "2026-06-16T12:00:00Z"),   // -4d, 7
        ]
        let h = dailyHistory(records, days: 7, now: now)
        XCTAssertEqual(h.count, 7, "always a contiguous run of `days` days")
        XCTAssertEqual(h.reduce(0) { $0 + $1.tokens }, 122, "every record falls in the window")
        XCTAssertEqual(h.last?.tokens, 15, "the now-stamped record is today (last bucket)")
        XCTAssertEqual(h.filter { $0.tokens > 0 }.count, 3, "three distinct days, gaps zero-filled")
    }

    func testDailyHistoryDedupKeepLast() {
        let now = date("2026-06-20T12:00:00Z")
        let partial = rec(messageId: "t", requestId: "tr", usage: u(5, 1151, 34462, 2),   timestamp: "2026-06-20T12:00:00Z")
        let final   = rec(messageId: "t", requestId: "tr", usage: u(5, 1151, 34462, 227), timestamp: "2026-06-20T12:00:00Z")
        let h = dailyHistory([partial, final], days: 3, now: now)
        XCTAssertEqual(h.reduce(0) { $0 + $1.tokens }, 35845, "same keep-last rule as aggregate")
        XCTAssertEqual(h.last?.tokens, 35845)
    }

    func testDailyHistoryCostAndModelBreakdown() {
        let now = date("2026-06-20T12:00:00Z")
        let h = dailyHistory([rec(messageId: "t", requestId: "tr",
                                  model: "claude-opus-4-8", usage: u(10, 20, 30, 5),
                                  timestamp: "2026-06-20T12:00:00Z")],
                             days: 3, now: now, costModel: Pricing())
        let expected: Double = (10.0 * 5.0 + 20.0 * 6.25 + 30.0 * 0.5 + 5.0 * 25.0) / 1_000_000.0
        XCTAssertEqual(h.last?.cost ?? -1, expected, accuracy: 1e-12)
        XCTAssertEqual(h.last?.tokensByModel["claude-opus-4-8"], 65)
        XCTAssertEqual(h.last?.costByModel["claude-opus-4-8"] ?? -1, expected, accuracy: 1e-12)
    }

    /// `aggregateWithHistory` exists only to share ONE dedup pass between the two functions the
    /// app always calls together (two ~38 MB transient maps per refresh became one ~11 MB map).
    /// It is a memory optimisation, so the invariant that matters is that it changes NOTHING:
    /// every field must equal what calling the two separately returns. The fixture deliberately
    /// exercises the paths the shared pass could get wrong — a streaming duplicate (keep-last),
    /// an id-less record (never collapsed, sets `approximate`), records outside the history
    /// window, and a second provider.
    func testAggregateWithHistoryMatchesSeparateCalls() {
        let now = date("2026-06-20T12:00:00Z")
        var codex = rec(messageId: "c1", requestId: "cr1", model: "gpt-5.5",
                        usage: u(7, 0, 3, 2), timestamp: "2026-06-20T09:00:00Z")
        codex.provider = "codex"
        let records = [
            rec(messageId: "t", requestId: "tr", usage: u(5, 1151, 34462, 2),   timestamp: "2026-06-20T12:00:00Z"),
            rec(messageId: "t", requestId: "tr", usage: u(5, 1151, 34462, 227), timestamp: "2026-06-20T12:00:00Z"),
            rec(messageId: "old", requestId: "oldr", usage: u(90, 0, 0, 9), timestamp: "2026-01-02T12:00:00Z"),
            rec(messageId: "n", requestId: nil, usage: u(4, 0, 0, 1), timestamp: "2026-06-19T12:00:00Z"),
            rec(messageId: "s", requestId: "sr", usage: u(1, 2, 3, 4),
                timestamp: "2026-06-20T11:00:00Z", isSidechain: true),
            codex,
        ]
        let options = AggregateOptions(now: now, cap: 500)
        let separateAgg = aggregate(records, options: options, costModel: Pricing())
        let separateHistory = dailyHistory(records, days: 60, now: now, costModel: Pricing())
        let combined = aggregateWithHistory(records, options: options,
                                            historyDays: 60, costModel: Pricing())

        XCTAssertEqual(combined.aggregate.total, separateAgg.total)
        XCTAssertEqual(combined.aggregate.counted, separateAgg.counted)
        XCTAssertEqual(combined.aggregate.duplicatesDropped, separateAgg.duplicatesDropped)
        XCTAssertEqual(combined.aggregate.approximate, separateAgg.approximate)
        XCTAssertEqual(combined.aggregate.today, separateAgg.today)
        XCTAssertEqual(combined.aggregate.thisWeek, separateAgg.thisWeek)
        XCTAssertEqual(combined.aggregate.rolling5h, separateAgg.rolling5h)
        XCTAssertEqual(combined.aggregate.lastHourTokens, separateAgg.lastHourTokens)
        XCTAssertEqual(combined.aggregate.byModel, separateAgg.byModel)
        XCTAssertEqual(combined.aggregate.bySurface, separateAgg.bySurface)
        XCTAssertEqual(combined.aggregate.split.subTokens, separateAgg.split.subTokens)
        XCTAssertEqual(combined.aggregate.split.mainTokens, separateAgg.split.mainTokens)
        XCTAssertEqual(combined.aggregate.window.tokens, separateAgg.window.tokens)
        XCTAssertEqual(combined.aggregate.window.calibratedCap, separateAgg.window.calibratedCap)
        XCTAssertEqual(combined.aggregate.cost?.total ?? -1, separateAgg.cost?.total ?? -2, accuracy: 1e-12)
        XCTAssertEqual(combined.aggregate.providers["codex"]?.total, separateAgg.providers["codex"]?.total)
        XCTAssertEqual(combined.aggregate.providers["claude"]?.total, separateAgg.providers["claude"]?.total)

        XCTAssertEqual(combined.history.count, separateHistory.count)
        for (a, b) in zip(combined.history, separateHistory) {
            XCTAssertEqual(a.date, b.date)
            XCTAssertEqual(a.tokens, b.tokens)
            XCTAssertEqual(a.cost, b.cost, accuracy: 1e-12)
            XCTAssertEqual(a.tokensByModel, b.tokensByModel)
        }
        // Guard the fixture itself: a dedup rule that silently stopped collapsing (or stopped
        // counting the id-less line) would still pass an all-equal comparison.
        XCTAssertEqual(combined.aggregate.duplicatesDropped, 1, "the streaming pair collapsed")
        XCTAssertTrue(combined.aggregate.approximate, "the id-less record is counted, not collapsed")
        // 35845 (streaming, keep-last) + 5 (id-less) + 10 (sidechain) + 12 (codex).
        XCTAssertEqual(combined.history.reduce(0) { $0 + $1.tokens }, 35_872,
                       "history covers everything but the January record")
    }

    /// The dedup fingerprint is PERSISTED in the record cache, so it must be identical in every
    /// process, forever — not merely consistent within one run. Swift's own `Hasher` is seeded
    /// per process and would satisfy every other test here while silently breaking cross-launch
    /// dedup: cached records would stop collapsing against a resumed session's replayed copies
    /// and totals would inflate. This pins the exact value, computed independently, so swapping
    /// the algorithm has to be a deliberate act (with a cache version bump).
    func testDedupKeyIsStableAcrossProcesses() {
        XCTAssertEqual(UsageRecord.dedupKey(messageId: "m1", requestId: "r1"),
                       11_541_495_015_102_151_977,
                       "FNV-1a + SplitMix64 over messageId, 0xFF, requestId")
        XCTAssertEqual(rec(messageId: "m1", requestId: "r1").dedupKey,
                       UsageRecord.dedupKey(messageId: "m1", requestId: "r1"),
                       "the initializer stores exactly this fingerprint")
    }

    /// The two ids are fingerprinted with a separator, so the pair stays a PAIR: concatenating
    /// them would make ("ab","c") and ("a","bc") the same record and collapse one away.
    func testDedupKeySeparatesTheTwoIds() {
        XCTAssertNotEqual(UsageRecord.dedupKey(messageId: "ab", requestId: "c"),
                          UsageRecord.dedupKey(messageId: "a", requestId: "bc"))
        XCTAssertEqual(UsageRecord.dedupKey(messageId: "ab", requestId: "c"), 743_874_810_762_885_073)
        XCTAssertEqual(UsageRecord.dedupKey(messageId: "a", requestId: "bc"), 6_110_001_816_571_610_165)
    }

    /// A record missing either id has no fingerprint, which is what makes it uncollapsible —
    /// the `approximate` path. An empty string counts as missing, exactly as the old pair key did.
    func testDedupKeyIsNilWithoutBothIds() {
        XCTAssertNil(UsageRecord.dedupKey(messageId: nil, requestId: "r1"))
        XCTAssertNil(UsageRecord.dedupKey(messageId: "m1", requestId: nil))
        XCTAssertNil(UsageRecord.dedupKey(messageId: "", requestId: "r1"))
        XCTAssertNil(UsageRecord.dedupKey(messageId: "m1", requestId: ""))
        XCTAssertNotNil(UsageRecord.dedupKey(messageId: "m1", requestId: "r1"))
    }

    func testDailyHistorySkipsUntimestamped() {
        let now = date("2026-06-20T12:00:00Z")
        let records = [
            rec(messageId: "n", requestId: "nr", usage: u(9, 0, 0, 0), timestamp: nil),               // no day → skipped
            rec(messageId: "t", requestId: "tr", usage: u(0, 0, 0, 4), timestamp: "2026-06-20T12:00:00Z"),
        ]
        let h = dailyHistory(records, days: 3, now: now)
        XCTAssertEqual(h.reduce(0) { $0 + $1.tokens }, 4, "an undateable record can't be placed on a day")
    }

    func testModelName() {
        XCTAssertEqual(Fmt.modelName("claude-opus-4-1-20250514"), "Opus 4.1")
        XCTAssertEqual(Fmt.modelName("claude-sonnet-4-5"), "Sonnet 4.5")
        XCTAssertEqual(Fmt.modelName("claude-haiku-4-5"), "Haiku 4.5")
        XCTAssertEqual(Fmt.modelName("us.anthropic.claude-opus-4-8-20251101-v1:0"), "Opus 4.8")
        XCTAssertEqual(Fmt.modelName("claude-fable-5"), "Fable 5")
        XCTAssertEqual(Fmt.modelName("sonnet"), "Sonnet")
    }

    func testResetLabelAddsDayContextWhenResetIsNotToday() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let locale = Locale(identifier: "en_GB")
        let now = date("2026-08-02T20:00:00Z")
        let sameDay = date("2026-08-02T22:19:00Z")
        let nextWeek = date("2026-08-08T18:19:00Z")

        XCTAssertEqual(Fmt.resetLabel(sameDay, relativeTo: now, calendar: cal, locale: locale),
                       Fmt.clock(sameDay, calendar: cal, locale: locale))
        let weekly = Fmt.resetLabel(nextWeek, relativeTo: now, calendar: cal, locale: locale)
        XCTAssertTrue(weekly.contains("Sat"), "a future weekly reset must identify its day: \(weekly)")
        XCTAssertTrue(weekly.contains("18:19"), "the reset label still includes its clock: \(weekly)")
    }

    /// Twin of test/core.test.mjs "thisWeek: week start survives a midnight DST jump".
    /// Deliberately NOT a shared parity fixture: the fixtures pin calendar-day fields only
    /// where they are timezone-independent, and this case is the opposite of that — it only
    /// means anything in a zone whose clocks jump forward AT midnight.
    ///
    /// `aggregate` builds its calendar from `.current`, so the zone has to be overridden at
    /// the process level. Assigning `NSTimeZone.default` does NOT do that — under
    /// swift-foundation `TimeZone.current` reads the cached system zone and ignores it, so
    /// that idiom leaves the test running in the machine's own zone, passing everywhere and
    /// proving nothing. Setting TZ and resetting the cache is what actually moves it.
    func testWeekStartSurvivesMidnightDST() {
        // Asia/Beirut springs forward 00:00 -> 01:00 on 2026-03-29, so that day has no 00:00.
        let saved = getenv("TZ").map { String(cString: $0) }
        setenv("TZ", "Asia/Beirut", 1)
        NSTimeZone.resetSystemTimeZone()
        defer {
            if let saved { setenv("TZ", saved, 1) } else { unsetenv("TZ") }
            NSTimeZone.resetSystemTimeZone()
        }
        XCTAssertEqual(TimeZone.current.identifier, "Asia/Beirut",
                       "the zone override is the whole test — without it this proves nothing")

        // "now" is Sun 2026-03-29 12:00 local, so the Monday-based week began Mon 2026-03-23.
        let now = date("2026-03-29T09:00:00Z")
        // Mon 2026-03-23 00:30 local — inside that week, but before the 01:00 that the old
        // wall-clock-carrying implementation used as the week start.
        let firstHour = rec(messageId: "w", requestId: "1", usage: u(1000, 0, 0, 0),
                            timestamp: "2026-03-22T22:30:00Z")
        let a = aggregate([firstHour], options: AggregateOptions(now: now, weekStartsOn: 1))
        XCTAssertEqual(a.thisWeek, 1000, "the week's first hour must not fall outside the week")
        XCTAssertEqual(a.total, 1000)
    }
}
