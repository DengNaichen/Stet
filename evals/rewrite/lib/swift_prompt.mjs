import { readFileSync } from 'node:fs';
import { extname, resolve } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { EVAL_DIR, WORKTREE_ROOT } from './env.mjs';
import { selectDictionaryCandidates, shouldIncludeAppContext } from './candidate_selector.mjs';

export const SWIFT_PROMPT_PATH = resolve(
  WORKTREE_ROOT, 'Packages/StetEngine/Sources/StetAI/TextRewriteService.swift',
);

export function extractBaseSystemPrompt(source) {
  const match = source.match(
    /\bfunc baseSystemPrompt\(audience: AppAudience\) -> String \{\s*"""\r?\n([\s\S]*?)\r?\n([ \t]*)"""[ \t]*\r?\n[ \t]*\}/,
  );
  if (!match) throw new Error('Cannot find the baseSystemPrompt Swift multiline literal');

  const [, body, indent] = match;
  return body.split(/\r?\n/).map((line) => {
    if (line.startsWith(indent)) return line.slice(indent.length);
    if (/^[ \t]*$/.test(line) && indent.startsWith(line)) return '';
    throw new Error('Invalid indentation in the baseSystemPrompt Swift multiline literal');
  }).join('\n');
}

export function readBaseSystemPrompt() {
  return extractBaseSystemPrompt(readFileSync(SWIFT_PROMPT_PATH, 'utf8'));
}

export async function readPromptOverride(promptFile, context) {
  const url = promptFile.startsWith('file:')
    ? new URL(promptFile)
    : pathToFileURL(resolve(EVAL_DIR, promptFile));
  if (['.js', '.mjs', '.cjs'].includes(extname(fileURLToPath(url)))) {
    const { default: renderPrompt } = await import(url.href);
    return renderPrompt(context);
  }
  return readFileSync(url, 'utf8');
}

const CLEANUP_INSTRUCTION = 'Clean the following raw transcription according to your instructions. Return exactly one JSON object with a single string field named "text" and no other fields. Do not wrap the JSON in Markdown or code fences.';
const STRUCTURED_OUTPUT = '\n\nStructured output: return exactly one JSON object matching this shape: {"text":"the final cleaned transcript"}. Include no other fields and do not wrap the JSON in Markdown or code fences.';

const V2_CONTEXT_MARKER = '<!--stet-v2-context-->\n';
const V3_ARCH_MARKER = '<!--stet-v3-architecture-->\n';

function dictionaryInstructions(preferredSpellings) {
  if (preferredSpellings.length === 0) return '';
  return `\n\nPersonal dictionary entries are canonical spellings for domain terms: ${preferredSpellings.join(', ')}.
Only replace a transcript span with a dictionary entry when it is clearly a speech-to-text phonetic distortion, garbled spelling, split word, or wrong capitalization of that exact term.
Never translate ordinary Chinese words into English dictionary entries (for example, keep 普通中文名词 as Chinese rather than replacing them with an English acronym or synonym from the dictionary). Never force an unrelated word into a dictionary entry when the pronunciation does not closely match.
Preserve matched dictionary entries exactly as written.`;
}

// Foundation's whitespacesAndNewlines includes U+200B and excludes U+FEFF.
export function trimSwiftWhitespace(text) {
  return text.replace(/^[\p{White_Space}\u200B]+|[\p{White_Space}\u200B]+$/gu, '');
}

export function buildPreparedPayload(
  { rawText, appName, languageCode, preferredSpellings = [] },
  baseSystemPrompt = readBaseSystemPrompt(),
) {
  const useV2Context = baseSystemPrompt.startsWith(V2_CONTEXT_MARKER);
  const marker = useV2Context ? V2_CONTEXT_MARKER : V3_ARCH_MARKER;
  const cleanBasePrompt = baseSystemPrompt.startsWith(marker) ? baseSystemPrompt.slice(marker.length) : baseSystemPrompt;
  const text = trimSwiftWhitespace(rawText);
  const language = trimSwiftWhitespace(languageCode ?? '');

  const candidates = useV2Context ? [] : selectDictionaryCandidates(text, preferredSpellings);
  const hintsBlock = candidates.length > 0
    ? `\nOptional spelling hints (apply ONLY if a span in the transcript clearly sounds like one of these terms; ignore unrelated hints and never translate Chinese into English): ${candidates.join(', ')}\n`
    : '';

  let systemPrompt = cleanBasePrompt + (useV2Context ? dictionaryInstructions(preferredSpellings) : '') + STRUCTURED_OUTPUT;
  if (language) {
    systemPrompt += `\n\nLanguage lock: preserve the detected transcript language (${language}) exactly. Do not translate, paraphrase into another language, or normalize mixed-language text into a single language.`;
  }
  if (appName != null) {
    if (useV2Context) {
      systemPrompt += `\n\nThe user is currently typing inside the application "${appName}". Treat this only as background context for domain vocabulary. Never replace a different app name, tool name, or noun in the transcript with "${appName}" unless the speaker actually said "${appName}".`;
    } else if (shouldIncludeAppContext(appName)) {
      systemPrompt += `\n\nBackground app context: "${appName}". Only use this to recognize domain terminology; never replace another tool or noun in the transcript with "${appName}".`;
    }
  }

  return {
    systemPrompt,
    userPrompt: `Instruction:\n${CLEANUP_INSTRUCTION}${hintsBlock}\nText:\n${text}`,
    selectedDictionaryCandidates: candidates,
  };
}
