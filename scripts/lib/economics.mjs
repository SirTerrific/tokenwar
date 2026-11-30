// Cache-aware cost model.
//
// The rule this module exists to enforce: a static block sitting in the prompt
// prefix is cached, so its recurring cost is a cache READ (0.1x or less), not a
// fresh input token (1.0x). Multiplying a prefix block by the turn count
// overstates the bill by roughly 9x. What that multiplication does describe is
// how often the block was presented, which is a context-window fact, not a
// billing one.

// Multipliers are the provider's, relative to base input price. The cache-read
// one is the default; a model that discounts reads further carries its own.
export const CACHE_READ_MULTIPLIER = 0.1;
export const CACHE_WRITE_5M_MULTIPLIER = 1.25;
export const CACHE_WRITE_1H_MULTIPLIER = 2.0;

// Per million tokens, base input/output, for the current model of each family:
// Fable 5.1, Opus 5.5, Sonnet 5.5, Haiku 4.5 — platform.claude.com pricing and
// models overview, checked 2026-10-04. Prices change with each generation;
// re-check before trusting a $ figure. Used only when the caller does not
// supply its own; every figure derived from these is labelled with the model.
export const PRICING = {
  "claude-fable": { input: 10, output: 50, cacheRead: 0.025, contextWindow: 1000000 },
  "claude-opus": { input: 4, output: 20, cacheRead: 0.05, contextWindow: 1000000 },
  "claude-sonnet": { input: 2, output: 10, contextWindow: 1000000 },
  "claude-haiku": { input: 1, output: 5, contextWindow: 200000 },
};

// $/M for a cache read on this model.
export function cacheReadRate(price) {
  return price.input * (price.cacheRead ?? CACHE_READ_MULTIPLIER);
}

export const DEFAULT_MODEL = "claude-sonnet";

export function pricingFor(model) {
  if (model && PRICING[model]) return { id: model, ...PRICING[model] };
  // Match a full model id (claude-opus-5[1m], claude-sonnet-5, ...) to a family.
  if (typeof model === "string") {
    for (const key of Object.keys(PRICING)) {
      if (model.includes(key.replace("claude-", ""))) return { id: key, ...PRICING[key] };
    }
  }
  // Unknown model (e.g. a Codex gpt-* id): borrow the default Claude price so
  // the maths still runs, but flag it. Callers must say the $ figures are assumed.
  return { id: DEFAULT_MODEL, ...PRICING[DEFAULT_MODEL], assumedFor: model || null };
}

export function dollars(tokens, perMillion) {
  return (tokens / 1_000_000) * perMillion;
}

// Multiplier on the input price for a cache write, given the share of writes
// that used the 1-hour TTL (2x) rather than the 5-minute TTL (1.25x). One place
// for the rule, so every cost estimate agrees with observedCost.
export function writeMultiplier(share1h = 0) {
  const share = Math.min(1, Math.max(0, share1h || 0));
  return CACHE_WRITE_5M_MULTIPLIER + share * (CACHE_WRITE_1H_MULTIPLIER - CACHE_WRITE_5M_MULTIPLIER);
}

// Share of cache-written tokens that used the 1-hour TTL.
export function write1hShare(total, written) {
  return written > 0 ? Math.min(1, (total || 0) / written) : 0;
}

// Actual spend from provider-reported usage. No estimation.
export function observedCost(usage, price) {
  const input = dollars(usage.freshInput || 0, price.input);
  // The 1-hour TTL is billed at 2x input; the rest of the writes at the 5-minute 1.25x.
  const write1h = Math.min(usage.cacheCreate1h || 0, usage.cacheCreate || 0);
  const write =
    dollars((usage.cacheCreate || 0) - write1h, price.input * CACHE_WRITE_5M_MULTIPLIER) +
    dollars(write1h, price.input * CACHE_WRITE_1H_MULTIPLIER);
  const read = dollars(usage.cacheRead || 0, cacheReadRate(price));
  const output = dollars(usage.output || 0, price.output);
  return { input, write, read, output, total: input + write + read + output };
}

// What the same volume would have cost with no caching at all. Used to show how
// much of the theoretical waste caching already absorbs, so the report never
// takes credit for a saving the provider is already giving.
export function uncachedCost(usage, price) {
  const presented = (usage.freshInput || 0) + (usage.cacheCreate || 0) + (usage.cacheRead || 0);
  return dollars(presented, price.input) + dollars(usage.output || 0, price.output);
}

// Cost of a static prefix block (a skill listing, an MCP schema set) across a
// session. Returns both the naive and the cache-adjusted number so a report can
// show the gap rather than quietly pick the flattering one.
export function prefixBlockCost({ blockTokens, turns, price, cacheWriteTurns = 1, write1h = 0 }) {
  const writeMult = writeMultiplier(write1h);
  const naiveTokens = blockTokens * turns;
  const naiveDollars = dollars(naiveTokens, price.input);

  // The block is written once per prefix rebuild and read on every other turn.
  // `cacheWriteTurns` must count rebuilds that actually re-send THIS block —
  // i.e. cold starts and inventory changes. Turns that merely append to the
  // conversation tail rewrite a later cache segment, leaving the static prefix
  // (and this block) still served as a read.
  const writes = Math.max(1, Math.min(cacheWriteTurns, turns));
  const reads = Math.max(0, turns - writes);
  const equivalentTokens =
    blockTokens * (writes * writeMult + reads * (price.cacheRead ?? CACHE_READ_MULTIPLIER));
  const cachedDollars =
    dollars(blockTokens * writes, price.input * writeMult) +
    dollars(blockTokens * reads, cacheReadRate(price));

  return {
    blockTokens,
    turns,
    naiveTokens,
    naiveDollars,
    equivalentTokens: Math.round(equivalentTokens),
    cachedDollars,
    overstatementFactor: cachedDollars > 0 ? naiveDollars / cachedDollars : 0,
    writes,
    reads,
  };
}

// Context-window occupancy. This is the cost caching does NOT discount: a
// cached token still holds its position in the window and still brings
// compaction forward.
export function windowOccupancy({ blockTokens, contextWindow, firstRequestTokens }) {
  return {
    blockTokens,
    contextWindow,
    windowShare: contextWindow ? blockTokens / contextWindow : 0,
    firstRequestShare: firstRequestTokens ? blockTokens / firstRequestTokens : 0,
  };
}

// Cost of one prefix invalidation: the prefix is rewritten at 1.25x instead of
// read at the cache-read rate — a 12.5x step at 0.1x, 25x on Opus 5.5 — on
// every token before the change point.
export function invalidationCost({ prefixTokens, price, write1h = 0 }) {
  const rewrite = dollars(prefixTokens, price.input * writeMultiplier(write1h));
  const read = dollars(prefixTokens, cacheReadRate(price));
  return { prefixTokens, rewrite, read, penalty: rewrite - read };
}

export function formatTokens(tokens) {
  const value = Math.round(tokens);
  if (Math.abs(value) >= 1_000_000) return `${(value / 1_000_000).toFixed(1)}M`;
  if (Math.abs(value) >= 1_000) return `${(value / 1_000).toFixed(1)}K`;
  return String(value);
}

export function formatDollars(amount) {
  if (amount === 0) return "$0.00";
  if (Math.abs(amount) < 0.01) return `$${amount.toFixed(4)}`;
  return `$${amount.toFixed(2)}`;
}

export function formatPercent(ratio, digits = 1) {
  return `${(ratio * 100).toFixed(digits)}%`;
}
