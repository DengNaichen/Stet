import { spawnSync } from 'node:child_process';
import { mkdirSync, readFileSync, statSync } from 'node:fs';
import { dirname } from 'node:path';
import { rewriteSettings } from '../provider.mjs';
import { loadEnv } from './env.mjs';

const resultsFile = 'evals/rewrite/.results/latest.json';

function percentile(sorted, fraction) {
  return sorted.length ? sorted[Math.ceil(sorted.length * fraction) - 1].toFixed(0) : '—';
}

function printSummary(results) {
  const groups = new Map();
  for (const result of results) {
    const category = result.testCase?.metadata?.category ?? 'uncategorized';
    const metadata = result.response?.metadata;
    const provider = result.provider?.label ?? result.provider?.id ?? metadata?.backend ?? 'unknown';
    const prompt = result.prompt?.label ?? 'current';
    const key = JSON.stringify([category, provider, prompt]);
    if (!groups.has(key)) groups.set(key, { category, provider, prompt, total: 0, passed: 0, latencies: [] });
    const group = groups.get(key);
    group.total += 1;
    if (result.success) group.passed += 1;
    const latency = metadata?.latencyMs ?? result.latencyMs;
    if (Number.isFinite(latency)) group.latencies.push(latency);
  }

  const rows = [...groups.entries()].sort(([a], [b]) => a.localeCompare(b)).map(([, group]) => {
    const { category, provider, prompt, passed, total, latencies } = group;
    latencies.sort((a, b) => a - b);
    return [
      category, provider, prompt, `${passed}/${total} (${(100 * passed / total).toFixed(1)}%)`,
      percentile(latencies, 0.50), percentile(latencies, 0.95),
    ];
  });
  const header = ['Category', 'Provider', 'Prompt', 'Pass rate', 'p50 ms', 'p95 ms'];
  const table = [header, ...rows];
  const widths = header.map((_, index) => Math.max(...table.map((row) => row[index].length)));
  console.log('\nRewrite evaluation by category');
  for (const row of [header, widths.map((width) => '-'.repeat(width)), ...rows]) {
    console.log(row.map((cell, index) => cell.padEnd(widths[index])).join('  ').trimEnd());
  }
}

function run() {
  loadEnv();
  const settings = ['deepseek', 'google'].map((backend) => ({ backend, ...rewriteSettings({ backend }) }));
  const missing = settings.filter(({ apiKeyName }) => !process.env[apiKeyName]?.trim());
  if (missing.length) {
    throw new Error(`Required environment variables: ${missing.map(({ apiKeyName }) => apiKeyName).join(', ')}`);
  }

  for (const { backend, model, thinking } of settings) {
    console.log(`${backend}: ${model} (thinking: ${thinking})`);
  }
  const judge = process.env.EVAL_JUDGE_MODEL?.trim();
  console.log(`judge: ${judge && process.env.EVAL_SKIP_JUDGE !== '1' ? judge : 'skipped'}`);

  mkdirSync(dirname(resultsFile), { recursive: true });
  const previous = statSync(resultsFile, { bigint: true, throwIfNoEntry: false });
  const child = spawnSync('npx', [
    '--yes', 'promptfoo@latest', 'eval', '-c', 'evals/rewrite/promptfooconfig.yaml', '-o', resultsFile,
    ...process.argv.slice(2),
  ], { stdio: 'inherit' });
  if (child.error) throw child.error;

  const latest = statSync(resultsFile, { bigint: true, throwIfNoEntry: false });
  if (latest && (!previous || previous.ino !== latest.ino || previous.mtimeNs !== latest.mtimeNs)) {
    printSummary(JSON.parse(readFileSync(resultsFile, 'utf8')).results.results);
  } else if (child.status === 0) {
    throw new Error(`Promptfoo did not write ${resultsFile}`);
  }
  return child.status ?? 1;
}

try {
  process.exitCode = run();
} catch (error) {
  console.error(error.message);
  process.exitCode = 1;
}
