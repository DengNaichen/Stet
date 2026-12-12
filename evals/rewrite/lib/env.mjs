import { execFileSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { dirname, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

export const EVAL_DIR = fileURLToPath(new URL('../', import.meta.url));
export const WORKTREE_ROOT = resolve(EVAL_DIR, '../..');

export function envPaths(worktreeRoot = WORKTREE_ROOT) {
  const gitCommonDir = execFileSync('git', ['rev-parse', '--git-common-dir'], {
    cwd: worktreeRoot,
    encoding: 'utf8',
  }).trim();

  return [...new Set([
    resolve(worktreeRoot, 'evals/rewrite/.env'),
    resolve(worktreeRoot, '.env'),
    resolve(dirname(resolve(worktreeRoot, gitCommonDir)), '.env'),
  ])];
}

function parseValue(value, file, lineNumber) {
  const quote = value[0];
  if (quote !== '"' && quote !== "'") {
    return value.split('#', 1)[0].trim();
  }

  const quoted = quote === '"' ? /^"((?:[^"\\]|\\.)*)"\s*(?:#.*)?$/ : /^'([^']*)'\s*(?:#.*)?$/;
  const match = value.match(quoted);
  if (!match) {
    throw new Error(`Invalid quoted .env value in ${file} at line ${lineNumber}`);
  }
  if (quote === "'") return match[1];

  const escapes = { n: '\n', r: '\r', t: '\t', '"': '"', '\\': '\\' };
  return match[1].replace(/\\([nrt"\\])/g, (_, character) => escapes[character]);
}

export function loadEnv({ worktreeRoot = WORKTREE_ROOT, env = process.env } = {}) {
  for (const file of envPaths(worktreeRoot)) {
    let contents;
    try {
      contents = readFileSync(file, 'utf8');
    } catch (error) {
      if (error.code === 'ENOENT') continue;
      throw error;
    }

    for (const [index, line] of contents.split(/\r?\n/).entries()) {
      const match = line.match(/^\s*(?:export\s+)?([A-Za-z_]\w*)\s*=\s*(.*)$/);
      if (match && !Object.hasOwn(env, match[1])) {
        env[match[1]] = parseValue(match[2], file, index + 1);
      }
    }
  }
  return env;
}
