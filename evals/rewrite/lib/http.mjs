const GOOGLE_BASE_URL = 'https://generativelanguage.googleapis.com/v1beta';

export function googleGenerateUrl(model, apiKey, env = process.env) {
  const base = (env.EVAL_GEMINI_BASE_URL || GOOGLE_BASE_URL).replace(/\/+$/, '');
  return `${base}/models/${encodeURIComponent(model)}:generateContent?key=${encodeURIComponent(apiKey)}`;
}

export function googleContent(role, text) {
  return { role, parts: [{ text }] };
}

export function googleText(response) {
  const parts = response?.candidates?.[0]?.content?.parts;
  if (!Array.isArray(parts)) return '';
  return parts.filter((part) => part?.thought !== true && typeof part?.text === 'string')
    .map((part) => part.text).join('');
}

function isRetryableError(error) {
  if (!error) return false;
  if (error.name === 'TimeoutError') return true;
  const match = /^HTTP (\d{3})$/.exec(error.message ?? '');
  if (match) {
    const code = Number(match[1]);
    return code === 429 || (code >= 500 && code <= 599);
  }
  return error.name !== 'AbortError' && error.message !== 'Invalid JSON response envelope';
}

export async function postJson(url, body, { headers, signal, retries } = {}) {
  const maxRetries = retries ?? (process.env.EVAL_HTTP_RETRIES != null ? Number(process.env.EVAL_HTTP_RETRIES) : 2);
  let attempt = 0;
  while (true) {
    const timeout = AbortSignal.timeout(60_000);
    try {
      const response = await fetch(url, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', ...headers },
        body: JSON.stringify(body),
        signal: signal ? AbortSignal.any([signal, timeout]) : timeout,
      });
      if (!response.ok) {
        await response.body?.cancel();
        throw new Error(`HTTP ${response.status}`);
      }
      try {
        return await response.json();
      } catch {
        throw new Error('Invalid JSON response envelope');
      }
    } catch (error) {
      if (attempt >= maxRetries || signal?.aborted || !isRetryableError(error)) {
        throw error;
      }
      attempt += 1;
      await new Promise((resolve) => setTimeout(resolve, 1000 * attempt));
    }
  }
}

// Network errors can contain request URLs, and Google's URL carries the API key.
export function requestError(error) {
  if (/^(?:HTTP \d{3}|Invalid JSON response envelope)$/.test(error.message)) return error.message;
  if (error.name === 'TimeoutError') return 'Request timed out';
  if (error.name === 'AbortError') return 'Request cancelled';
  return 'Network request failed';
}
