# Stet rewrite evals

The suite runs 48 anonymized transcripts across eight categories against DeepSeek Official and Google AI Studio. [The current prompt](prompts/current.mjs) reads [Stet's live Swift prompt](../../Packages/StetEngine/Sources/StetAI/TextRewriteService.swift). Each result is graded on the decoded transcript after Stet's trailing-period removal, using shared deterministic checks and case-specific assertions.

## Run the suite

Use a Node.js version supported by the current Promptfoo release and an `npx` executable. Provide `DEEPSEEK_API_KEY` and `GEMINI_API_KEY` in your shell or in one of the local `.env` files. The loader checks the process environment first, then `evals/rewrite/.env`, the worktree root `.env`, and the main repository root `.env`. See [.env.example](.env.example) for model and thinking settings.

```sh
evals/rewrite/run.sh
```

The runner passes additional arguments to Promptfoo, writes `evals/rewrite/.results/latest.json`, and prints the pass rate and nearest-rank p50/p95 request latencies by category, provider, and prompt. The configured providers receive the anonymized transcripts. With `EVAL_JUDGE_MODEL=gemini-4-hydrogen`, Google AI Studio also grades each output for cleanup, fidelity, and naturalness. An empty judge model or `EVAL_SKIP_JUDGE=1` skips that grading.

Place additional prompt functions alongside [current.mjs](prompts/current.mjs) and list them under `prompts` in [the Promptfoo config](promptfooconfig.yaml). Each function returns a base system prompt. The provider adds the dictionary, structured-output instructions, and language and application context. A provider's `config.promptFile` can override the rendered base prompt with a text file or a JavaScript prompt function relative to this directory. A separate Google provider entry can set `config.modelEnv` to use another model environment variable such as `EVAL_GEMINI_LITE_MODEL`.

## Verify locally

```sh
node evals/rewrite/test_harness.mjs
npx --yes promptfoo@latest validate -c evals/rewrite/promptfooconfig.yaml
```

The harness uses Git fixtures and loopback HTTP with synthetic credentials. [The cases file](datasets/cases.yaml) uses JSON syntax, a YAML subset that Node can read without a YAML dependency.
