import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { once } from 'node:events';
import { mkdtempSync, mkdirSync, readFileSync, realpathSync, rmSync, writeFileSync } from 'node:fs';
import { createServer } from 'node:http';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import {
  checkNaturalnessAndFidelity, checkNoCjkLatinSpace, checkNoHalfwidthPunctInZh,
  checkNoLeftoverCorrectionMarkers, checkNoNoiseOrMeta, checkValidJson,
} from './assertions.mjs';
import { envPaths, loadEnv, WORKTREE_ROOT } from './lib/env.mjs';
import { buildPreparedPayload, extractBaseSystemPrompt, SWIFT_PROMPT_PATH } from './lib/swift_prompt.mjs';
import currentPrompt from './prompts/current.mjs';
import StetCloudRewriteProvider, { DEFAULT_DICTIONARY, rewriteSettings } from './provider.mjs';

function tempDir(t) {
  const dir = mkdtempSync(join(realpathSync(tmpdir()), 'stet-rewrite-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  return dir;
}

function git(cwd, ...args) {
  return execFileSync('git', ['-c', 'core.hooksPath=/dev/null', ...args], { cwd, stdio: 'pipe' })
    .toString().trim();
}

function exampleUserPrompt(rawText) {
  return [
    'Instruction:',
    'Clean the following raw transcription according to your instructions. Return exactly one JSON object with a single string field named "text" and no other fields. Do not wrap the JSON in Markdown or code fences.',
    'Text:',
    rawText,
  ].join('\n');
}

test('extracts the current Swift prompt and preserves its multiline whitespace', () => {
  const source = readFileSync(SWIFT_PROMPT_PATH, 'utf8');
  const swiftLines = source.split(/\r?\n/);
  const declaration = swiftLines.findIndex((line) => line.includes('func baseSystemPrompt('));
  const closing = swiftLines.findIndex((line, index) => index > declaration + 1 && line.trim() === '"""');
  const indentation = swiftLines[closing].indexOf('"""');
  assert.ok(declaration >= 0 && closing > declaration + 2);
  const expected = swiftLines.slice(declaration + 2, closing).map((line) => line.slice(indentation)).join('\n');
  assert.equal(currentPrompt(), expected);
  assert.ok(currentPrompt().includes('Self-corrections, restarts, and abandoned fragments:'));
  assert.equal(extractBaseSystemPrompt([
    'func baseSystemPrompt(audience: AppAudience) -> String {',
    '    """', '    first  ', '      nested', '  ', '    last', '    """', '}',
  ].join('\r\n')), 'first  \n  nested\n\nlast');
  assert.throws(() => extractBaseSystemPrompt('let prompt = "unrelated"'), /Cannot find/);
  assert.throws(() => extractBaseSystemPrompt([
    'func baseSystemPrompt(audience: AppAudience) -> String {',
    '    """', '  invalid indentation', '    """', '}',
  ].join('\n')), /Invalid indentation/);
});

test('builds the exact Swift dictionary, structured output, context, and user prompt', () => {
  const payload = buildPreparedPayload({
    rawText: '\u200b  原始文本\n下一行 \u0085',
    appName: 'Herdr',
    languageCode: ' \nzh\t',
    preferredSpellings: ['Claude Code', 'Ego-lite'],
  }, 'Candidate prompt');
  assert.equal(payload.userPrompt, exampleUserPrompt('原始文本\n下一行'));
  assert.equal(payload.systemPrompt, [
    'Candidate prompt',
    '',
    'Structured output: return exactly one JSON object matching this shape: {"text":"the final cleaned transcript"}. Include no other fields and do not wrap the JSON in Markdown or code fences.',
    '',
    'Language lock: preserve the detected transcript language (zh) exactly. Do not translate, paraphrase into another language, or normalize mixed-language text into a single language.',
  ].join('\n'));
  assert.deepEqual(payload.selectedDictionaryCandidates, []);
  const hinted = buildPreparedPayload({
    rawText: '  在Z的里面打开  ', appName: 'Xcode', preferredSpellings: DEFAULT_DICTIONARY,
  });
  assert.deepEqual(hinted.selectedDictionaryCandidates, ['Zed']);
  assert.equal(hinted.userPrompt, exampleUserPrompt('在Z的里面打开').replace('\nText:',
    '\nOptional spelling hints (apply ONLY if a span in the transcript clearly sounds like one of these terms; ignore unrelated hints and never translate Chinese into English): Zed\n\nText:'));
  assert.equal(hinted.systemPrompt, buildPreparedPayload({ rawText: 'word', appName: 'Xcode' }).systemPrompt);
  assert.ok(hinted.systemPrompt.endsWith('Background app context: "Xcode". Only use this to recognize domain terminology; never replace another tool or noun in the transcript with "Xcode".'));
  const emptyContext = buildPreparedPayload({ rawText: 'word', languageCode: ' ' });
  assert.equal(emptyContext.systemPrompt, currentPrompt() + '\n\n' + payload.systemPrompt.split('\n\n')[1]);
  assert.equal(emptyContext.userPrompt, exampleUserPrompt('word'));
});

test('compiled Swift and evals emit byte-identical payloads for the dataset', {
  skip: process.platform !== 'darwin',
}, (t) => {
  const dir = tempDir(t);
  const sources = join(WORKTREE_ROOT, 'Packages/StetEngine/Sources');
  const coreObject = join(dir, 'StetCore.o');
  execFileSync('swiftc', ['-parse-as-library', '-emit-module', '-module-name', 'StetCore',
    '-emit-module-path', join(dir, 'StetCore.swiftmodule'), '-c', join(sources, 'StetCore/AppAudience.swift'),
    '-o', coreObject]);
  const main = join(dir, 'main.swift');
  writeFileSync(main, `
import Foundation

struct Input: Decodable {
    let rawText: String
    let appName: String?
    let languageCode: String?
    let preferredSpellings: [String]
}

let inputs = try JSONDecoder().decode([Input].self, from: FileHandle.standardInput.readDataToEndOfFile())
for input in inputs {
    let payload = PreparedCloudRewritePayload(request: .cleanup(
        input.rawText, preferredSpellings: input.preferredSpellings,
        languageCode: input.languageCode, appName: input.appName))
    let fields = [payload.systemPrompt, payload.userPrompt] + payload.selectedDictionaryCandidates
    print(String(decoding: try JSONEncoder().encode(fields), as: UTF8.self))
}
`);
  const executable = join(dir, 'payload');
  execFileSync('swiftc', ['-I', dir, coreObject, main, SWIFT_PROMPT_PATH,
    join(sources, 'StetAI/DictionaryCandidateSelector.swift'), join(sources, 'StetAI/AppContextPolicy.swift'),
    '-o', executable]);
  const cases = JSON.parse(readFileSync(new URL('./datasets/cases.yaml', import.meta.url), 'utf8'));
  const inputs = cases.map(({ vars }) => ({
    ...vars, preferredSpellings: vars.preferredSpellings === 'default' ? DEFAULT_DICTIONARY : vars.preferredSpellings,
  }));
  inputs.push(
    { rawText: '  super base ... code x\n', preferredSpellings: DEFAULT_DICTIONARY, appName: 'Cursor', languageCode: ' en ' },
    { rawText: '  在Z的里面打开  ', preferredSpellings: DEFAULT_DICTIONARY, appName: ' HERDR ' },
    { rawText: 'word', preferredSpellings: [] },
  );
  const output = execFileSync(executable, { input: JSON.stringify(inputs), encoding: 'utf8', maxBuffer: 4 * 1024 * 1024 });
  const lines = output.trimEnd().split('\n');
  assert.equal(lines.length, inputs.length);
  inputs.forEach((input, index) => {
    const payload = buildPreparedPayload(input, currentPrompt());
    const [system, user, ...terms] = JSON.parse(lines[index]);
    const id = cases[index]?.metadata.id ?? index;
    assert.ok(Buffer.from(system).equals(Buffer.from(payload.systemPrompt)), `systemPrompt ${id}`);
    assert.ok(Buffer.from(user).equals(Buffer.from(payload.userPrompt)), `userPrompt ${id}`);
    assert.deepEqual(terms, payload.selectedDictionaryCandidates, `candidates ${id}`);
  });
});

test('resolves dotenv priority from a linked worktree and the Git common directory', (t) => {
  const fixture = tempDir(t);
  const main = join(fixture, 'canonical repo');
  const worktree = join(fixture, 'linked worktree');
  mkdirSync(main);
  git(main, 'init', '-q');
  git(main, '-c', 'user.name=Eval Harness', '-c', 'user.email=harness@example.invalid',
    'commit', '-q', '--allow-empty', '--no-gpg-sign', '-m', 'Fixture');
  git(main, 'worktree', 'add', '-q', '--detach', worktree);

  const evalEnv = join(worktree, 'evals/rewrite/.env');
  const worktreeEnv = join(worktree, '.env');
  const mainEnv = join(main, '.env');
  assert.deepEqual(envPaths(worktree), [evalEnv, worktreeEnv, mainEnv]);
  assert.deepEqual(envPaths(main), [join(main, 'evals/rewrite/.env'), mainEnv]);
  assert.equal(envPaths()[1], join(WORKTREE_ROOT, '.env'));

  writeFileSync(mainEnv, 'MAIN_ONLY=main\nSHARED=main\nWORKTREE_ONLY=main\n');
  writeFileSync(worktreeEnv, 'SHARED=worktree\nWORKTREE_ONLY=worktree\nEMPTY=worktree\n');
  assert.deepEqual(loadEnv({ worktreeRoot: worktree, env: {} }), {
    MAIN_ONLY: 'main', SHARED: 'worktree', WORKTREE_ONLY: 'worktree', EMPTY: 'worktree',
  });

  mkdirSync(join(worktree, 'evals/rewrite'), { recursive: true });
  writeFileSync(evalEnv, [
    'export SHARED="eval # literal" # comment', 'PROCESS=eval', 'EMPTY=',
    'ESCAPED="first\\nsecond"', "SINGLE='literal # comment?'", 'UNQUOTED=value # trailing comment',
    'DUP=first', 'DUP=second',
  ].join('\r\n'));
  const env = { PROCESS: '' };
  assert.equal(loadEnv({ worktreeRoot: worktree, env }), env);
  assert.deepEqual(env, {
    PROCESS: '', SHARED: 'eval # literal', EMPTY: '', ESCAPED: 'first\nsecond',
    SINGLE: 'literal # comment?', UNQUOTED: 'value', DUP: 'first',
    MAIN_ONLY: 'main', WORKTREE_ONLY: 'worktree',
  });
});

test('all 48 YAML cases have targeted assertions, unique IDs, and anonymized data', () => {
  // JSON syntax is valid YAML, and keeps the harness independent of npm.
  const source = readFileSync(new URL('./datasets/cases.yaml', import.meta.url), 'utf8');
  const cases = JSON.parse(source);
  assert.equal(cases.length, 48);
  assert.doesNotMatch(source, /[\w.+-]+@[\w.-]+\.[a-z]{2,}|新龙城|张伟|海智|西云/iu);
  const groups = [
    ['imp', 'implicit_self_correction', 8], ['exp', 'explicit_self_correction', 8],
    ['rst', 'abandoned_restart', 6], ['fil', 'filler_scaffolding', 6],
    ['hij', 'dictionary_app_hijack', 8], ['lst', 'list_and_paragraph', 5],
    ['pnc', 'punctuation_spacing_numerals', 3], ['fid', 'fidelity_control', 4],
  ];
  const expected = groups.flatMap(([prefix, category, count]) => Array.from({ length: count }, (_, i) => ({
    id: prefix + '-' + String(i + 1).padStart(2, '0'), category,
  })));
  assert.deepEqual(cases.map((item) => item.metadata), expected);
  for (const { description, metadata, vars, assert: checks } of cases) {
    assert.ok(description && vars.rawText && vars.appName && checks.length > 0, metadata.id);
    assert.equal(vars.languageCode, metadata.id === 'fid-04' ? 'en' : 'zh');
    if (metadata.category === 'dictionary_app_hijack' || ['fil-03', 'fil-05'].includes(metadata.id)) {
      assert.equal(vars.preferredSpellings, 'default');
    } else {
      assert.deepEqual(vars.preferredSpellings, []);
    }
    for (const { type, value } of checks) {
      assert.ok(['contains', 'icontains', 'not-contains', 'not-equals', 'regex', 'not-regex'].includes(type) && value);
      if (type.endsWith('regex')) assert.doesNotThrow(() => new RegExp(value));
    }
  }
  assert.equal(cases.at(-1).vars.skipCjkSpaceCheck, true);
  assert.equal(cases.at(-1).vars.skipZhPunctCheck, true);
});

test('deterministic assertions catch each violation and honor case overrides', () => {
  const context = { providerResponse: { metadata: { validJson: true } } };
  assert.equal(checkValidJson('干净的文本', context), true);
  assert.equal(checkValidJson('  ', context), false);
  assert.equal(checkValidJson({ text: '文本' }, context), false);
  assert.equal(checkValidJson('文本', { providerResponse: { metadata: { validJson: false } } }), false);
  assert.equal(checkValidJson('文本', {}), false);

  for (const output of ['用 Swift写', 'Swift 写', '用 2个', '2 个']) {
    assert.equal(checkNoCjkLatinSpace(output, {}), false, output);
  }
  assert.equal(checkNoCjkLatinSpace('用Swift写AI coding代码', {}), true);
  assert.equal(checkNoCjkLatinSpace('用 Swift', { vars: { skipCjkSpaceCheck: true } }), true);
  for (const punctuation of [',', '?', '!', ';']) {
    assert.equal(checkNoHalfwidthPunctInZh('中文' + punctuation, {}), false);
  }
  assert.equal(checkNoHalfwidthPunctInZh('中文，英文English?', {}), true);
  assert.equal(checkNoHalfwidthPunctInZh('中文?', { vars: { skipZhPunctCheck: true } }), true);
  for (const output of ['/sil', '（此处原文', '那個', '...', '……']) {
    assert.equal(checkNoNoiseOrMeta(output, {}), false, output);
  }
  assert.equal(checkNoNoiseOrMeta('文本……', { vars: { allowEllipsis: true } }), true);
  assert.equal(checkNoNoiseOrMeta('/sil……', { vars: { allowEllipsis: true } }), false);
  for (const output of ['说错了', '啊不对', '怎么说呢']) {
    assert.equal(checkNoLeftoverCorrectionMarkers(output, {}), false, output);
  }
  assert.equal(checkNoLeftoverCorrectionMarkers('说错了', { vars: { allowCorrectionMarker: true } }), true);
  assert.equal(checkNoLeftoverCorrectionMarkers('这是最终的版本', {}), true);
});

async function mockHttp(t) {
  const pending = [];
  const requests = [];
  const server = createServer(async (request, response) => {
    let raw = '';
    for await (const chunk of request) raw += chunk;
    requests.push({ method: request.method, url: request.url, headers: request.headers, body: JSON.parse(raw) });
    const reply = pending.shift();
    response.writeHead(reply?.status ?? 500, { 'Content-Type': 'application/json' });
    response.end(JSON.stringify(reply?.body ?? { error: 'Unexpected request' }));
  });
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  t.after(() => new Promise((resolve) => server.close(resolve)));
  t.after(() => assert.deepEqual(pending, []));
  return {
    base: 'http://127.0.0.1:' + server.address().port,
    enqueue: (body, status = 200) => pending.push({ body, status }),
    requests,
  };
}

function setEnv(t, values) {
  const previous = Object.fromEntries(Object.keys(values).map((key) => [key, process.env[key]]));
  const apply = (env) => {
    for (const [key, value] of Object.entries(env)) {
      if (value === undefined) delete process.env[key];
      else process.env[key] = value;
    }
  };
  apply(values);
  t.after(() => apply(previous));
}

function deepSeekResponse(content) {
  return {
    choices: [{ message: { content } }],
    usage: { prompt_tokens: 31, completion_tokens: 6, total_tokens: 37 },
  };
}

function googleResponse(...parts) {
  return {
    candidates: [{ content: { parts } }],
    usageMetadata: { promptTokenCount: 74, candidatesTokenCount: 9, totalTokenCount: 98 },
  };
}

test('DeepSeek official matches the Chat Completions payload and handles malformed output', async (t) => {
  const mock = await mockHttp(t);
  setEnv(t, {
    EVAL_DEEPSEEK_BASE_URL: mock.base + '/v1/', DEEPSEEK_API_KEY: 'mock-deepseek',
    EVAL_DEEPSEEK_MODEL: undefined, EVAL_DEEPSEEK_THINKING: undefined,
  });
  const provider = new StetCloudRewriteProvider({ config: { backend: 'deepseek' } });
  assert.equal(provider.id(), 'stet-rewrite:deepseek:deepseek-flash:low');
  const vars = { rawText: '  原始文本  ', appName: 'Herdr', languageCode: 'zh', preferredSpellings: 'default' };
  const prompt = currentPrompt();
  const expected = buildPreparedPayload({ ...vars, preferredSpellings: DEFAULT_DICTIONARY }, prompt);
  const content = '{"text":" 干净文本。。 " }';
  mock.enqueue(deepSeekResponse(content));
  const result = await provider.callApi(prompt, { vars });
  const request = mock.requests[0];
  assert.equal(request.method, 'POST');
  assert.equal(request.url, '/v1/chat/completions');
  assert.equal(request.headers.authorization, 'Bearer mock-deepseek');
  assert.equal(request.headers['content-type'], 'application/json');
  const expectedBody = {
    model: 'deepseek-flash',
    messages: [
      { role: 'system', content: expected.systemPrompt },
      { role: 'user', content: exampleUserPrompt('原始文本') },
    ],
    response_format: { type: 'json_object' },
    thinking: { type: 'enabled' },
    reasoning_effort: 'low',
    prompt_cache_key: 'stet-rewrite-human',
    user: 'stet-rewrite-human',
  };
  assert.deepEqual(request.body, expectedBody);
  assert.equal(result.output, '干净文本。');
  assert.deepEqual(result.tokenUsage, { prompt: 31, completion: 6, total: 37 });
  assert.deepEqual(result.metadata, {
    validJson: true, rawContent: content, backend: 'deepseek', model: 'deepseek-flash',
    thinking: 'low', latencyMs: result.metadata.latencyMs,
  });
  assert.ok(Number.isFinite(result.metadata.latencyMs) && result.metadata.latencyMs >= 0);
  assert.equal(checkValidJson(result.output, { providerResponse: result }), true);

  for (const thinking of ['off', 'high', 'max', 'medium']) {
    process.env.EVAL_DEEPSEEK_THINKING = thinking;
    process.env.EVAL_DEEPSEEK_MODEL = 'deepseek-mock-model';
    mock.enqueue(deepSeekResponse('{"text":"Done."}'));
    assert.equal((await provider.callApi(prompt, { vars })).output, 'Done');
    const active = { ...expectedBody, model: 'deepseek-mock-model', thinking: { type: 'enabled' } };
    if (thinking === 'off') active.thinking.type = 'disabled';
    if (['high', 'max'].includes(thinking)) active.reasoning_effort = thinking;
    else delete active.reasoning_effort;
    assert.deepEqual(mock.requests.at(-1).body, active);
  }

  for (const invalid of ['plain text.', '~~~json\n{"text":"fenced"}\n~~~', '{"text":24}',
    '{"text":"  "}', '{"text":"ok","extra":true}', '[]']) {
    mock.enqueue(deepSeekResponse(invalid));
    const failed = await provider.callApi(prompt, { vars });
    assert.equal(failed.output, invalid);
    assert.equal(failed.metadata.rawContent, invalid);
    assert.equal(checkValidJson(failed.output, { providerResponse: failed }), false);
  }

  mock.enqueue({ error: { message: 'should not be passed through' } }, 401);
  assert.equal((await provider.callApi(prompt, { vars })).error, 'deepseek rewrite: HTTP 401');
  delete process.env.DEEPSEEK_API_KEY;
  assert.equal((await provider.callApi(prompt, { vars })).error, 'DEEPSEEK_API_KEY is required');
});

test('Google AI Studio matches native request shape and supports model and prompt variants', async (t) => {
  const mock = await mockHttp(t);
  setEnv(t, {
    GEMINI_API_KEY: 'mock +/?&key',
    EVAL_GEMINI_BASE_URL: mock.base + '/v1beta',
    EVAL_GEMINI_MODEL: undefined, EVAL_GEMINI_THINKING: undefined,
    EVAL_GEMINI_LITE_MODEL: 'mock-flash-lite',
  });
  const provider = new StetCloudRewriteProvider({ config: { backend: 'google' } });
  const vars = { rawText: 'check the timeout', appName: 'Herdr', languageCode: 'en' };
  const prompt = 'Alternate base prompt';
  const content = '{"text":"Check the timeout?"}';
  mock.enqueue(googleResponse({ thought: true, text: 'Reasoning' }, { inlineData: {} },
    { text: content.slice(0, 12) }, { text: content.slice(12) }));
  const result = await provider.callApi(prompt, { vars });
  const request = mock.requests[0];
  const expectedBody = {
    system_instruction: { parts: [{ text: buildPreparedPayload(vars, prompt).systemPrompt }] },
    contents: [{ role: 'user', parts: [{ text: exampleUserPrompt(vars.rawText) }] }],
    generationConfig: {
      maxOutputTokens: 4096,
      responseMimeType: 'application/json',
      responseJsonSchema: {
        type: 'object',
        properties: { text: { type: 'string', description: 'The final cleaned transcript, ready to paste.' } },
        required: ['text'],
        additionalProperties: false,
      },
      thinkingConfig: { thinkingLevel: 'low' },
    },
  };
  assert.equal(request.method, 'POST');
  assert.equal(request.url, '/v1beta/models/gemini-3.8-flash:generateContent?key=mock%20%2B%2F%3F%26key');
  assert.equal(request.headers.authorization, undefined);
  assert.deepEqual(request.body, expectedBody);
  assert.equal(result.output, 'Check the timeout?');
  assert.deepEqual(result.tokenUsage, { prompt: 74, completion: 9, total: 98 });
  assert.equal(result.metadata.validJson, true);
  assert.equal(result.metadata.rawContent, content);
  assert.equal(result.metadata.model, 'gemini-3.8-flash');
  assert.equal(result.metadata.thinking, 'low');

  for (const thinking of ['medium', 'high']) {
    process.env.EVAL_GEMINI_THINKING = thinking;
    mock.enqueue(googleResponse({ text: '{"text":"Check."}' }));
    assert.equal((await provider.callApi(prompt, { vars })).output, 'Check');
    assert.deepEqual(mock.requests.at(-1).body.generationConfig.thinkingConfig, { thinkingLevel: thinking });
  }

  const promptFile = join(tempDir(t), 'override.mjs');
  writeFileSync(promptFile, 'export default ({ vars }) => "Override for " + vars.appName;\n');
  const lite = new StetCloudRewriteProvider({ config: { backend: 'google', modelEnv: 'EVAL_GEMINI_LITE_MODEL', promptFile } });
  assert.equal(lite.id(), 'stet-rewrite:google:mock-flash-lite:high');
  process.env.EVAL_GEMINI_THINKING = 'off';
  mock.enqueue(googleResponse({ text: '{"text":"Clean…"}' }));
  const context = { vars, test: { metadata: { category: 'dictionary_app_hijack' } } };
  assert.equal((await lite.callApi(prompt, context)).output, 'Clean…');
  const liteRequest = mock.requests.at(-1);
  assert.match(liteRequest.url, /^\/v1beta\/models\/mock-flash-lite:generateContent\?/);
  assert.equal(liteRequest.body.system_instruction.parts[0].text, buildPreparedPayload({
    ...vars, preferredSpellings: DEFAULT_DICTIONARY,
  }, 'Override for Herdr').systemPrompt);
  assert.equal(Object.hasOwn(liteRequest.body.generationConfig, 'thinkingConfig'), false);

  process.env.EVAL_GEMINI_MODEL = 'another-main-model';
  assert.equal(rewriteSettings({ backend: 'google' }).model, 'another-main-model');
  const invalid = 'not JSON';
  mock.enqueue(googleResponse({ text: invalid }));
  const failed = await provider.callApi(prompt, { vars });
  assert.equal(failed.output, invalid);
  assert.equal(failed.metadata.validJson, false);
});

test('Gemini judge is opt-in and sends raw text, output, and category with a strict schema', async (t) => {
  const mock = await mockHttp(t);
  setEnv(t, {
    GEMINI_API_KEY: 'mock-gemini',
    EVAL_GEMINI_BASE_URL: mock.base + '/v1beta',
    EVAL_JUDGE_MODEL: undefined,
    EVAL_SKIP_JUDGE: undefined,
  });
  const context = {
    vars: { rawText: 'Um, do this, wait no, do that.' },
    test: { metadata: { category: 'explicit_self_correction' } },
  };
  const output = 'Do that';
  const skipped = { pass: true, score: 1, reason: 'EVAL_JUDGE_MODEL unset (skipped)' };
  assert.deepEqual(await checkNaturalnessAndFidelity(output, context), skipped);
  process.env.EVAL_JUDGE_MODEL = 'gemini-4-hydrogen';
  process.env.EVAL_SKIP_JUDGE = '1';
  assert.deepEqual(await checkNaturalnessAndFidelity(output, context), skipped);
  assert.equal(mock.requests.length, 0);

  process.env.EVAL_HTTP_RETRIES = '0';
  process.env.EVAL_SKIP_JUDGE = '0';
  const grade = { pass: true, score: 0.95, reason: 'Kept the correction' };
  mock.enqueue(googleResponse({ thought: true, text: 'reasoning' }, { text: JSON.stringify(grade) }));
  assert.deepEqual(await checkNaturalnessAndFidelity(output, context), grade);
  const request = mock.requests[0];
  assert.equal(request.method, 'POST');
  assert.equal(request.url, '/v1beta/models/gemini-4-hydrogen:generateContent?key=mock-gemini');
  const { system_instruction: system, contents, generationConfig } = request.body;
  assert.deepEqual(JSON.parse(contents[0].parts[0].text), {
    RAW: context.vars.rawText, OUTPUT: output, CATEGORY: context.test.metadata.category, APP_NAME: '', DICTIONARY: [],
  });
  for (const criterion of ['改口', '实质诉求', '自然', '不要扣分']) {
    assert.ok(system.parts[0].text.includes(criterion));
  }
  assert.deepEqual(generationConfig, {
    responseMimeType: 'application/json',
    responseJsonSchema: {
      type: 'object',
      properties: { pass: { type: 'boolean' }, score: { type: 'number' }, reason: { type: 'string' } },
      required: ['pass', 'score', 'reason'],
      additionalProperties: false,
    },
    temperature: 0,
  });

  const rejection = { pass: false, score: 0.3, reason: 'Changed intent' };
  mock.enqueue(googleResponse({ text: JSON.stringify(rejection) }));
  assert.deepEqual(await checkNaturalnessAndFidelity(output, context), rejection);
  mock.enqueue(googleResponse({ text: '{"pass":"false","score":1,"reason":"Wrong type"}' }));
  assert.equal((await checkNaturalnessAndFidelity(output, context)).pass, false);
  mock.enqueue({ error: {} }, 429);
  assert.deepEqual(await checkNaturalnessAndFidelity(output, context), {
    pass: false, score: 0, reason: 'Google AI Studio judge: HTTP 429',
  });
});
