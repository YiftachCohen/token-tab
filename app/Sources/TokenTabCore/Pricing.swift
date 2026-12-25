// Token Tab — price table + cost math (Swift port of ../../src/pricing.mjs).
//
// Dollars are an ESTIMATE, not an invoice. A bundled per-model rate table applied to the
// four token classes the logs already carry — no network call, no key, just arithmetic.
// Rates are USD per MILLION tokens. Input and output are per model; the two cache classes
// are derived from the input rate using PER-PROVIDER multipliers (cache economics differ
// between vendors — see `cacheMultipliers` below):
//   Claude: write = 1.25× input (5-minute-TTL cache write), read = 0.10× input — except
//        where Anthropic publishes a model-specific read multiplier (Opus/Sonnet 5.5
//        and 5.6: 0.05×, Fable 5.1/5.2: 0.025×), carried on the entry as `cacheRead`.
//   Codex (OpenAI): write = 0 (the Codex parser never splits cache writes out; they
//        price as plain input, though GPT-5.6 and later bill them higher), read = 0.10× input, or 0.05× on GPT-6.1 and later via `cacheRead`.
//
// Unknown models are NEVER invented a price for: `cost` returns priced:false and the
// caller still counts the tokens. A guessed figure that disagrees with the real bill is
// worse than an honest "no rate."

import Foundation

public struct Pricing: CostModel {
    private struct CacheMult { let write: Double; let read: Double }

    // Per-provider cache multipliers, relative to each model's own input rate (design
    // doc section 3). Mirrors CACHE_MULTIPLIERS in pricing.mjs.
    private static let cacheMultipliers: [String: CacheMult] = [
        "claude": CacheMult(write: 1.25, read: 0.10),
        "codex": CacheMult(write: 0, read: 0.10),
    ]

    /// Second rate card for requests whose prompt (input + cache writes + cache reads, not
    /// output) is over `above` tokens: the WHOLE request bills at it, not just the excess.
    private struct LongPrompt { let above: Int; let input: Double; let output: Double }

    /// `cacheRead`, when set, is a per-model cache-read multiplier overriding the provider's.
    private struct Rate {
        let input: Double
        let output: Double
        var cacheRead: Double? = nil
        var longPrompt: LongPrompt? = nil
    }

    // input / output USD per 1M tokens (Anthropic list pricing). Mirrors RATES in pricing.mjs.
    private static let rates: [String: Rate] = [
        // Current models.
        "claude-fable-5-2": Rate(input: 8, output: 40, cacheRead: 0.025),
        "claude-opus-5-6": Rate(input: 4, output: 20, cacheRead: 0.05),
        "claude-sonnet-5-6": Rate(input: 2, output: 10, cacheRead: 0.05),
        "claude-haiku-5-5": Rate(input: 0.1, output: 0.5, longPrompt: LongPrompt(above: 100000, input: 0.5, output: 2.5)),
        // Previous generation, still available.
        "claude-fable-5-1": Rate(input: 10, output: 50, cacheRead: 0.025),
        "claude-opus-5-5": Rate(input: 4, output: 20, cacheRead: 0.05),
        "claude-sonnet-5-5": Rate(input: 2, output: 10, cacheRead: 0.05),
        // Sonnet 5: the $2/$10 launch price was made the standard list price (the scheduled
        // 2026-09-01 increase to $3/$15 was cancelled).
        "claude-sonnet-5": Rate(input: 2, output: 10),
        "claude-haiku-4-5": Rate(input: 1, output: 5),
        "claude-fable-5": Rate(input: 10, output: 50),
        "claude-opus-5": Rate(input: 5, output: 25),
        "claude-opus-4-8": Rate(input: 5, output: 25),
        "claude-opus-4-7": Rate(input: 5, output: 25),
        "claude-opus-4-6": Rate(input: 5, output: 25),
        "claude-sonnet-4-6": Rate(input: 3, output: 15),
        // Older, still-billable models.
        "claude-opus-4-5": Rate(input: 5, output: 25),
        "claude-opus-4-1": Rate(input: 15, output: 75),
        "claude-opus-4": Rate(input: 15, output: 75),
        "claude-sonnet-4-5": Rate(input: 3, output: 15),
        "claude-sonnet-4": Rate(input: 3, output: 15),
        "claude-3-5-haiku": Rate(input: 0.8, output: 4),
    ]

    private static let aliases: [String: String] = [
        "opus": "claude-opus-5-6",
        "sonnet": "claude-sonnet-5-6",
        "haiku": "claude-haiku-5-5",
    ]

    // ---------------------------------------------------------------------------
    // OpenAI (Codex) rate table — kept in its own map so the Claude table above stays
    // visually intact. GPT-6.x, GPT-5.6, GPT-5.5 and GPT-5.4 entries VERIFIED 2026-12-25 against
    // OpenAI's API pricing page (standard tier, short context); the gpt-5.x-codex line 2026-07-31.
    // Mirrors OPENAI_RATES in pricing.mjs.
    //
    // The GPT-5.6 family (Sol/Terra/Luna) went GA in Codex on 2026-07-09 and is now the bulk
    // of Codex traffic, so its absence here was not an edge case — it was most of the bill.
    // NOTE for the next update: Terra and Luna were REPRICED DOWN on 2026-07-30 (terra
    // $2.50/$15 -> $2.00/$12, luna $1.00/$6 -> $0.20/$1.20); most third-party pricing pages
    // still quote the launch rates.
    //
    // Cached input is 0.10x input (cacheMultipliers) unless the entry sets `cacheRead`.
    // Long-context (>272K input) surcharges are NOT modeled, consistent with the rest
    // of the table.
    //
    // Deliberately absent (NO published rate we could verify — never guess): gpt-5.3-codex-spark
    // (research preview, "credit rates not final"), gpt-5.4-codex (no such published model),
    // codex-auto-review (internal Codex slug), <codex-unknown>. gpt-5.4-pro/gpt-5.5-pro are
    // absent for a different reason — they're priced, but they aren't Codex CLI models.
    // NO entry → the caller's existing unpriced bucket.
    private static let openAIRates: [String: Rate] = [
        "gpt-6.3-astra": Rate(input: 8.0, output: 40.0, cacheRead: 0.05),
        "gpt-6.2-astra": Rate(input: 8.0, output: 40.0, cacheRead: 0.05),
        "gpt-6.2-sol": Rate(input: 2.0, output: 10.0, cacheRead: 0.05),
        "gpt-6.1-sol": Rate(input: 2.0, output: 10.0, cacheRead: 0.05),
        "gpt-6.1-terra": Rate(input: 1.0, output: 5.0, cacheRead: 0.05),
        "gpt-6-astra": Rate(input: 10.0, output: 50.0),
        "gpt-6-sol": Rate(input: 2.0, output: 10.0),
        "gpt-6-luna": Rate(input: 0.1, output: 0.5),
        "gpt-5.6-sol": Rate(input: 5.0, output: 30.0),
        "gpt-5.6-terra": Rate(input: 2.0, output: 12.0),
        "gpt-5.6-luna": Rate(input: 0.2, output: 1.2),
        "gpt-5.5": Rate(input: 5.0, output: 30.0),
        "gpt-5.4": Rate(input: 2.5, output: 15.0),
        "gpt-5.4-mini": Rate(input: 0.75, output: 4.5),
        "gpt-5.4-nano": Rate(input: 0.2, output: 1.25),
        "gpt-5.3-codex": Rate(input: 1.75, output: 14.0),
        "gpt-5.2-codex": Rate(input: 1.75, output: 14.0),
        "gpt-5.1-codex": Rate(input: 1.25, output: 10.0),
        "gpt-5.1-codex-max": Rate(input: 1.25, output: 10.0),
        "gpt-5-codex": Rate(input: 1.25, output: 10.0),
    ]

    private static let openAIAliases: [String: String] = [:]

    private static func rates(for provider: String) -> [String: Rate] {
        provider == "codex" ? openAIRates : rates
    }
    private static func aliases(for provider: String) -> [String: String] {
        provider == "codex" ? openAIAliases : aliases
    }

    /// The rate-table's model keys, exposed so tests can assert the shared parity
    /// fixture covers the table exhaustively (see RatesCoverageTests). Claude-only by
    /// default for back-compat; pass a provider to get that provider's keys.
    public static func ratedModelIds(provider: String = "claude") -> Set<String> {
        Set(rates(for: provider).keys)
    }
    public static func aliasIds(provider: String = "claude") -> Set<String> {
        Set(aliases(for: provider).keys)
    }
    // Back-compat computed properties (Claude table).
    public static var ratedModelIds: Set<String> { ratedModelIds(provider: "claude") }
    public static var aliasIds: Set<String> { aliasIds(provider: "claude") }
    // Codex-side equivalent, for the (provider, model)-keyed coverage test.
    public static var openAIRatedModelIds: Set<String> { ratedModelIds(provider: "codex") }

    /// Reduce any model id to the rate-table key.
    /// Claude: strip [1m], Bedrock region/vendor prefixes, the `-vN:M` Bedrock version
    /// suffix, and a trailing `-YYYYMMDD` date. Codex: OpenAI ids are already clean —
    /// just lowercase, no prefix/suffix stripping.
    public static func canonicalModelId(_ model: String, provider: String = "claude") -> String {
        var id = ModelUtil.normalize(model).base.lowercased()
        if provider == "codex" { return id } // OpenAI ids need no further normalization
        for prefix in ["us.", "eu.", "apac.", "us-gov."] where id.hasPrefix(prefix) {
            id = String(id.dropFirst(prefix.count)); break
        }
        if id.hasPrefix("anthropic.") { id = String(id.dropFirst("anthropic.".count)) }
        id = id.replacingOccurrences(of: #"-v\d+:\d+$"#, with: "", options: .regularExpression)
        id = id.replacingOccurrences(of: #"-\d{8}$"#, with: "", options: .regularExpression)
        return id
    }

    private struct ClassRates { let input, cacheWrite, cacheRead, output: Double }

    /// A model's resolved rate cards. Which one applies depends on the request, so the cache
    /// below holds both and `card(promptTokens:)` picks per record.
    private struct ResolvedRates {
        let standard: ClassRates
        let long: (above: Int, rates: ClassRates)?

        func card(promptTokens: Int) -> ClassRates {
            if let long, promptTokens > long.above { return long.rates }
            return standard
        }
    }

    /// Rate resolution canonicalizes model ids with regular expressions. A typical log has only
    /// a few model/provider pairs but many thousands of records, so retain both priced and
    /// unpriced resolutions for the life of this `Pricing` value — one aggregate()/dailyHistory()
    /// pass, since callers make a fresh `Pricing()` per run. The lock makes a value safe to share
    /// between the detached refresh and any future concurrent caller.
    private struct ResolutionKey: Hashable {
        let model: String
        let provider: String
    }
    private enum CachedResolution {
        case priced(ResolvedRates)
        case unpriced
    }
    private final class ResolutionCache: @unchecked Sendable {
        let lock = NSLock()
        var values: [ResolutionKey: CachedResolution] = [:]
        /// Misses only — how often the rate table was actually consulted.
        var resolutions = 0
    }
    private let resolutionCache: ResolutionCache

    public init() {
        resolutionCache = ResolutionCache()
    }

    /// Test-visible accounting for the performance invariant: repeated records for the same
    /// model/provider pair consult the rate table only once. Counts resolutions rather than
    /// cache entries, so an implementation that fills the cache but ignores it still fails.
    var rateResolutionCount: Int {
        resolutionCache.lock.lock()
        defer { resolutionCache.lock.unlock() }
        return resolutionCache.resolutions
    }

    private static func ratesFor(_ model: String, provider: String) -> ResolvedRates? {
        let id = canonicalModelId(model, provider: provider)
        let rateTable = rates(for: provider)
        let aliasTable = aliases(for: provider)
        let base = rateTable[id] ?? aliasTable[id].flatMap { rateTable[$0] }
        guard let base else { return nil }
        let mult = cacheMultipliers[provider] ?? cacheMultipliers["claude"]!
        func classRates(input: Double, output: Double) -> ClassRates {
            ClassRates(input: input,
                       cacheWrite: input * mult.write,
                       cacheRead: input * (base.cacheRead ?? mult.read),
                       output: output)
        }
        return ResolvedRates(
            standard: classRates(input: base.input, output: base.output),
            long: base.longPrompt.map { ($0.above, classRates(input: $0.input, output: $0.output)) })
    }

    private func cachedRatesFor(_ model: String, provider: String) -> ResolvedRates? {
        let key = ResolutionKey(model: model, provider: provider)
        resolutionCache.lock.lock()
        defer { resolutionCache.lock.unlock() }
        if let cached = resolutionCache.values[key] {
            switch cached {
            case .priced(let rates): return rates
            case .unpriced: return nil
            }
        }
        resolutionCache.resolutions += 1
        guard let rates = Pricing.ratesFor(model, provider: provider) else {
            resolutionCache.values[key] = .unpriced
            return nil
        }
        resolutionCache.values[key] = .priced(rates)
        return rates
    }

    /// `provider` selects the canonicalizer + rate table + cache multipliers (default
    /// "claude", matching aggregate()'s "absent provider ⇒ claude" convention).
    public func cost(_ usage: TokenUsage, model: String, provider: String = "claude") -> (usd: Double, priced: Bool) {
        guard let resolved = cachedRatesFor(model, provider: provider) else { return (0, false) }
        let r = resolved.card(promptTokens: usage.input + usage.cacheCreate + usage.cacheRead)
        let usd = (Double(usage.input) * r.input
                   + Double(usage.cacheCreate) * r.cacheWrite
                   + Double(usage.cacheRead) * r.cacheRead
                   + Double(usage.output) * r.output) / 1_000_000
        return (usd, true)
    }
}
