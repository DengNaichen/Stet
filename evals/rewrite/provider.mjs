import { googleContent, googleGenerateUrl, googleText, postJson, requestError } from './lib/http.mjs';
import { buildPreparedPayload, readPromptOverride, trimSwiftWhitespace } from './lib/swift_prompt.mjs';

export const DEFAULT_DICTIONARY = Object.freeze([
  'Stet', 'Herdr', 'Antigravity', 'Codex', 'Claude', 'Claude Code', 'Gemini', 'DeepSeek', 'OpenAI',
  'Grok', 'Ghostty', 'Shadowrocket', 'Vercel', 'Supabase', 'Redshift', 'Lambda', 'Harness', 'MCP',
  'CLI', 'ANE', 'mygo', 'Dog Fooding', 'Ego-lite', 'Tailscale', 'Zed', 'worktree', 'subagent', 'spec',
  'prototype',
]);

const CACHE_KEY = 'stet-rewrite-human';
const DEEPSEEK_BASE_URL = 'https://api.deepseek.com/v1';
const REWRITE_SCHEMA = {
  type: 'object',
  properties: { text: { type: 'string', description: 'The final cleaned transcript, ready to paste.' } },
  required: ['text'],
  additionalProperties: false,
};

export function rewriteSettings({ backend, model, modelEnv, thinking }, env = process.env) {
  switch (backend) {
    case 'deepseek':
      return {
        model: model || env[modelEnv ?? 'EVAL_DEEPSEEK_MODEL'] || 'deepseek-flash',
        thinking: thinking || env.EVAL_DEEPSEEK_THINKING || 'low',
        apiKeyName: 'DEEPSEEK_API_KEY',
      };
    case 'google':
      return {
        model: model || env[modelEnv ?? 'EVAL_GEMINI_MODEL'] || 'gemini-3.8-flash',
        thinking: thinking || env.EVAL_GEMINI_THINKING || 'low',
        apiKeyName: 'GEMINI_API_KEY',
      };
    default:
      throw new Error(`Unsupported rewrite backend: ${backend}`);
  }
}

function decodeContent(rawContent) {
  try {
    const value = JSON.parse(rawContent);
    if (typeof value?.text === 'string' && Object.keys(value).length === 1) {
      const text = trimSwiftWhitespace(value.text);
      if (text) {
        return { output: text.replace(/[。.]$/u, ''), validJson: true };
      }
    }
  } catch {
    // Keep the original response available to the assertions and report.
  }
  return { output: rawContent, validJson: false };
}

async function callDeepSeek({ model, thinking, apiKey, systemPrompt, userPrompt, signal }) {
  const base = (process.env.EVAL_DEEPSEEK_BASE_URL || DEEPSEEK_BASE_URL).replace(/\/+$/, '');
  const body = {
    model,
    messages: [
      { role: 'system', content: systemPrompt },
      { role: 'user', content: userPrompt },
    ],
    response_format: { type: 'json_object' },
    thinking: { type: thinking === 'off' ? 'disabled' : 'enabled' },
    prompt_cache_key: CACHE_KEY,
    user: CACHE_KEY,
  };
  if (['low', 'high', 'max'].includes(thinking)) body.reasoning_effort = thinking;

  const response = await postJson(`${base}/chat/completions`, body, {
    headers: { Authorization: `Bearer ${apiKey}`, Accept: 'application/json' },
    signal,
  });
  const content = response?.choices?.[0]?.message?.content;
  return {
    rawContent: typeof content === 'string' ? content : '',
    tokenUsage: {
      prompt: response?.usage?.prompt_tokens,
      completion: response?.usage?.completion_tokens,
      total: response?.usage?.total_tokens,
    },
  };
}

async function callGoogle({ model, thinking, apiKey, systemPrompt, userPrompt, signal }) {
  const generationConfig = {
    maxOutputTokens: 4096,
    responseMimeType: 'application/json',
    responseJsonSchema: REWRITE_SCHEMA,
  };
  if (['low', 'medium', 'high'].includes(thinking)) {
    generationConfig.thinkingConfig = { thinkingLevel: thinking };
  }

  const response = await postJson(googleGenerateUrl(model, apiKey), {
    system_instruction: { parts: [{ text: systemPrompt }] },
    contents: [googleContent('user', userPrompt)],
    generationConfig,
  }, { signal });
  return {
    rawContent: googleText(response),
    tokenUsage: {
      prompt: response?.usageMetadata?.promptTokenCount,
      completion: response?.usageMetadata?.candidatesTokenCount,
      total: response?.usageMetadata?.totalTokenCount,
    },
  };
}

export default class StetCloudRewriteProvider {
  constructor({ config = {} } = {}) {
    this.config = config;
    this.backend = config.backend;
    rewriteSettings(config);
  }

  id() {
    const { model, thinking } = rewriteSettings(this.config);
    return `stet-rewrite:${this.backend}:${model}:${thinking}`;
  }

  async callApi(prompt, context, { abortSignal } = {}) {
    const { backend, promptFile } = this.config;
    const { model, thinking, apiKeyName } = rewriteSettings(this.config);
    const apiKey = process.env[apiKeyName]?.trim();
    const vars = context?.vars ?? {};
    const metadata = { backend, model, thinking };
    if (!apiKey) return { error: `${apiKeyName} is required`, metadata };
    if (typeof vars.rawText !== 'string') return { error: 'rawText must be a string', metadata };

    const preferredSpellings = vars.preferredSpellings === 'default' ||
      (vars.preferredSpellings == null && context?.test?.metadata?.category === 'dictionary_app_hijack')
      ? DEFAULT_DICTIONARY
      : vars.preferredSpellings ?? [];
    const basePrompt = promptFile ? await readPromptOverride(promptFile, context) : prompt;
    const payload = buildPreparedPayload({ ...vars, preferredSpellings }, basePrompt);

    const start = performance.now();
    try {
      const request = backend === 'deepseek' ? callDeepSeek : callGoogle;
      const { rawContent, tokenUsage } = await request({ ...payload, model, thinking, apiKey, signal: abortSignal });
      const { output, validJson } = decodeContent(rawContent);
      return {
        output,
        tokenUsage,
        metadata: { ...metadata, validJson, rawContent, latencyMs: performance.now() - start },
      };
    } catch (error) {
      return {
        error: `${backend} rewrite: ${requestError(error)}`,
        metadata: { ...metadata, latencyMs: performance.now() - start },
      };
    }
  }
}
