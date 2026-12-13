// Per-utterance dictionary candidate selector & container-app context filter.
// Pure, zero-dependency, <1ms logic designed to mirror identically in Swift (StetAI).

const CONTAINER_APPS = new Set([
  'herdr',
  'ghostty',
  'terminal',
  'iterm',
  'iterm2',
  'warp',
  'alacritty',
  'kitty',
  'wechat',
  'messages',
  'feishu',
  'lark',
  'dingtalk',
  'slack',
  'discord',
  'telegram',
  'safari',
  'google chrome',
  'chrome',
  'arc',
  'firefox',
  'ego-lite',
  'ego lite',
  'gemini',
  'chatgpt',
  'grok bot',
  'claude',
  'notes',
  'stet',
  'stet ios',
]);

// Minimal common Chinese character -> syllable map for hybrid ASR distortions like "Z的" -> "zde" (Zed).
const HYBRID_CJK_SYLLABLES = new Map([
  ['的', 'de'],
  ['得', 'de'],
  ['地', 'de'],
  ['特', 'te'],
  ['克', 'ke'],
  ['斯', 'si'],
  ['尔', 'er'],
  ['拉', 'la'],
  ['勒', 'le'],
  ['格', 'ge'],
  ['德', 'de'],
  ['达', 'da'],
  ['米', 'mi'],
  ['莫', 'mo'],
]);

export function shouldIncludeAppContext(appName) {
  if (typeof appName !== 'string') return false;
  const normalized = appName.trim().toLowerCase();
  if (!normalized) return false;
  return !CONTAINER_APPS.has(normalized);
}

function normalizeCompact(text) {
  return text.toLowerCase().replace(/[^a-z0-9]/g, '');
}

function phoneticKey(raw) {
  let s = normalizeCompact(raw);
  if (!s) return '';
  s = s
    .replace(/ph/g, 'f')
    .replace(/sh|ch|zh/g, 'x')
    .replace(/ck|qu|q/g, 'k')
    .replace(/c(?=[eiy])/g, 's')
    .replace(/c/g, 'k')
    .replace(/v/g, 'w')
    .replace(/z/g, 's')
    .replace(/gh/g, '')
    .replace(/([a-z0-9])\1+/g, '$1');
  if (s.length <= 2) return s;
  // Keep leading vowel class (normalized to 'a') + consonant skeleton so "Eaglelight" ~ "Ego-lite"
  // while "mihome" (mhm) != "mygo" (mk) and "iPhone" (afn) != "ANE" (an).
  const head = /[aeiou]/.test(s[0]) ? 'a' : s[0];
  const tail = s.slice(1).replace(/[aeiouyh]/g, '').replace(/([a-z0-9])\1+/g, '$1');
  return head + tail;
}

function consonantSkeleton(raw) {
  const s = normalizeCompact(raw)
    .replace(/ph/g, 'f')
    .replace(/sh|ch|zh/g, 'x')
    .replace(/ck|qu|q/g, 'k')
    .replace(/c(?=[eiy])/g, 's')
    .replace(/c/g, 'k')
    .replace(/v/g, 'w')
    .replace(/gh/g, '');
  return s.replace(/[aeiouy]/g, '').replace(/([a-z0-9])\1+/g, '$1');
}

function levenshtein(a, b) {
  if (a === b) return 0;
  if (!a.length) return b.length;
  if (!b.length) return a.length;
  const prev = new Array(b.length + 1);
  const curr = new Array(b.length + 1);
  for (let j = 0; j <= b.length; j++) prev[j] = j;
  for (let i = 1; i <= a.length; i++) {
    curr[0] = i;
    for (let j = 1; j <= b.length; j++) {
      const cost = a[i - 1] === b[j - 1] ? 0 : 1;
      curr[j] = Math.min(prev[j] + 1, curr[j - 1] + 1, prev[j - 1] + cost);
    }
    for (let j = 0; j <= b.length; j++) prev[j] = curr[j];
  }
  return prev[b.length];
}

function similarity(a, b) {
  const maxLen = Math.max(a.length, b.length);
  if (maxLen === 0) return 0;
  return 1 - levenshtein(a, b) / maxLen;
}

function extractLatinWindows(rawText) {
  const tokens = [];
  // Match Latin/digit words, optionally followed by a single CJK phonetic syllable (e.g. "Z的" -> "zde").
  const regex = /([A-Za-z][A-Za-z0-9._-]*|[0-9]+[A-Za-z]+)([\u4e00-\u9fff])?/gu;
  let match;
  while ((match = regex.exec(rawText)) !== null) {
    const word = match[1];
    const cjk = match[2];
    const compact = normalizeCompact(word);
    if (compact) {
      tokens.push({ compact, start: match.index, end: match.index + word.length, isHybrid: false });
    }
    if (cjk && word.length <= 2 && HYBRID_CJK_SYLLABLES.has(cjk)) {
      tokens.push({
        compact: compact + HYBRID_CJK_SYLLABLES.get(cjk),
        start: match.index,
        end: match.index + word.length + 1,
        isHybrid: true,
      });
    }
  }

  const windows = [];
  for (let i = 0; i < tokens.length; i++) {
    windows.push(tokens[i].compact);
    if (tokens[i].isHybrid) continue;
    // Combine adjacent Latin tokens separated only by whitespace/punctuation (e.g. "Eagle Light", "C L I", "super base").
    let combined = tokens[i].compact;
    let prevEnd = tokens[i].end;
    for (let j = i + 1; j < Math.min(tokens.length, i + 4); j++) {
      if (tokens[j].isHybrid) break;
      const gap = rawText.slice(prevEnd, tokens[j].start);
      if (!/^[\s._-]*$/.test(gap)) break;
      combined += tokens[j].compact;
      prevEnd = tokens[j].end;
      windows.push(combined);
    }
  }
  return [...new Set(windows)];
}

function scoreLatinEntry(entryCompact, windows) {
  if (!entryCompact) return 0;
  const entryPhon = phoneticKey(entryCompact);
  const entrySkel = consonantSkeleton(entryCompact);
  let best = 0;

  for (const w of windows) {
    if (w === entryCompact) return 1.0;

    // Very short entries (<= 3 chars like CLI, ANE, MCP, Zed, S3): strict matching to prevent magnetism.
    if (entryCompact.length <= 3) {
      if (Math.abs(w.length - entryCompact.length) <= 1 && w[0] === entryCompact[0]) {
        const sim = similarity(w, entryCompact);
        const pSim = similarity(phoneticKey(w), entryPhon);
        if (sim >= 0.66 || pSim >= 0.85) {
          best = Math.max(best, Math.max(sim, pSim));
        }
      }
      continue;
    }

    // Length ratio guard: prevent 4-char "mygo" matching 6-char "mihome" or 3-char matching 8-char.
    const minLen = Math.min(w.length, entryCompact.length);
    const maxLen = Math.max(w.length, entryCompact.length);
    if (minLen / maxLen < 0.58) continue;

    // Short 4-char entries (like "mygo", "Grok", "Stet", "Sail") need tighter phonetic agreement.
    const rawSim = similarity(w, entryCompact);
    const phonSim = similarity(phoneticKey(w), entryPhon);
    const skelSim = similarity(consonantSkeleton(w), entrySkel);

    if (entryCompact.length <= 4) {
      if (rawSim >= 0.72 || (phonSim >= 0.85 && skelSim >= 0.66 && w[0] === entryCompact[0])) {
        best = Math.max(best, Math.max(rawSim, phonSim));
      }
      continue;
    }

    // Standard length (>= 5 chars): Shadowrocket ~ ShallowRocket, Ego-lite ~ Eaglelight, Tailscale ~ telescale.
    const score = Math.max(rawSim, phonSim * 0.95);
    if (rawSim >= 0.65 || (phonSim >= 0.75 && skelSim >= 0.6)) {
      best = Math.max(best, score);
    }
  }
  return best;
}

function normalizeEntrySpec(entry) {
  if (typeof entry === 'string') return { term: entry, aliases: [] };
  return { term: String(entry.term ?? ''), aliases: Array.isArray(entry.aliases) ? entry.aliases : [] };
}

/**
 * Selects only the dictionary entries plausibly referenced in `rawText`.
 * Supports both plain strings and structured `{ term, aliases }` entries.
 */
export function selectDictionaryCandidates(rawText, entries = [], { maxCandidates = 5 } = {}) {
  if (!rawText || !Array.isArray(entries) || entries.length === 0) return [];
  const lowerRaw = rawText.toLowerCase();
  const windows = extractLatinWindows(rawText);
  const scored = [];

  for (const rawEntry of entries) {
    const { term, aliases } = normalizeEntrySpec(rawEntry);
    const trimmed = term.trim();
    if (!trimmed) continue;

    let score = 0;

    // 1. Explicit learned alias match (exact case-insensitive substring)
    for (const alias of aliases) {
      const a = String(alias).trim().toLowerCase();
      if (a && lowerRaw.includes(a)) {
        score = 1.0;
        break;
      }
    }

    // 2. CJK-containing entries: require direct character overlap (Swift prod uses CFStringTransform pinyin)
    if (score === 0 && /[\u4e00-\u9fff]/u.test(trimmed)) {
      if (rawText.includes(trimmed)) {
        score = 1.0;
      }
    } else if (score === 0) {
      // 3. Latin/technical entries: phonetic + edit-distance window match
      const compact = normalizeCompact(trimmed);
      score = scoreLatinEntry(compact, windows);
    }

    if (score > 0) {
      scored.push({ term: trimmed, score });
    }
  }

  scored.sort((a, b) => b.score - a.score || a.term.localeCompare(b.term));
  const unique = [];
  const seen = new Set();
  for (const item of scored) {
    if (!seen.has(item.term)) {
      seen.add(item.term);
      unique.push(item.term);
      if (unique.length >= maxCandidates) break;
    }
  }
  return unique;
}
