# Langertha — CLAUDE.md

Canonical instruction file for the Langertha repo. Langertha is a Perl LLM framework supporting
~25 engines via composable Moose roles: chat, tool calling (MCP), streaming, embeddings,
transcription, and structured output. The autonomous agent (Raider) lives in the
sibling distribution langertha-raider (`Langertha::Raider`, `requires 'Langertha'`).

This distribution ships its own agent skills (`.claude/skills/`), agents (`.claude/agents/`),
and house rules (`.claude/rules/`). The engineering discipline, delegation, coordination,
publish and release rules are shared house rules (skilletor bundle `getty-cpan-dist@getty`);
what is true only here (public issues, live-test spend) lives in
`.claude/rules/langertha-rules.md` — imported here so it loads for the main agent and every
subagent.

@.claude/rules/langertha-rules.md

## Delegation

Delegate behavior-relevant code to the right agent instead of touching it yourself — principle
and lane are in the house rules. Agents in this repo:

| Task | Agent |
|---|---|
| Implement / refactor / debug / test behavior-relevant code | `langertha-worker` (default) |
| Async & transport: Future/IO::Async semantics, HTTP backend seam, streaming, MetricsPoll, hangs | `langertha-async-worker` |
| Change the wire seam itself: Tool/ToolCall/ToolResult/ToolChoice, capability registry, `chat_f` rewrite matrix, reasoning/cache wire formats | `langertha-wire-worker` |
| Review a diff / branch / fix wave (read-only, severity-ranked findings + verdict) | `langertha-reviewer` |
| Write / extend tests (regression, TDD red phase, fixtures, transport tests) | `langertha-test-writer` |
| User-facing POD, `lib/Langertha.pm` catalogues | `langertha-pod-writer` |
| Commits, `Changes`, card → done, pre-release audit | `langertha-release-manager` |
| Backfill & record architecture decisions in `docs/adr/` | `langertha-adr-auditor` |
| Validate / red-team a plan against LLM-provider reality; market & provider Sonderheiten | `langertha-llm-advisor` (shared: the siblings install it too) |

The natural chain: orchestrator plans → `langertha-llm-advisor` validates it against provider
reality → `langertha-worker` (or the `langertha-async-worker` / `langertha-wire-worker`
specialist) implements → `langertha-reviewer` reviews → `langertha-adr-auditor` records the
decision → `langertha-release-manager` audits before a release.

`OWNERS` (repo top) names one write owner per tracked path; look it up before assigning and before review.

The agents carry their skills via `skills:` (see `.claude/agents/`); the main agent
delegates rather than loading them. Skill sources live under `.claude/skills/`.

## Coordination & public issues

- **karr** (`refs/karr/*`, board state in git refs) is the internal AI work board — always in
  scope, just use it (`karr board`, `karr list`, `karr create …`). One board, single repo.
- **GitHub issues** (`gh`, `github.com/Getty/langertha`) are the **public** tracker — real
  users' bug reports. **Never touch without explicit instruction.** Guardrails: house rules +
  skill `langertha-github-issues`.

## Architecture decisions (ADRs)

`docs/adr/` records the WHY behind architecturally-significant decisions so it survives
refactors:

- **0001** — tool wire-translation routes through value objects keyed by `tool_wire_format`
- **0002** — engine capabilities derive from the composed role inventory; `supports($cap)` is the one question, streaming entry points and both send sites included (k461); configuration `capabilities` rules sit in layer 3, under the learned layer (k446)
- **0003** — `Response.tool_calls` is the single source of truth for emitted tool calls
- **0004** — provider-specific wire extras extend the request body / `Response` (no `extra_body` side-channel)
- **0005** — structured output and forced tool calling are unified; `chat_f` auto-rewrites per capability
- **0006** — engine inheritance encodes the wire dialect; roles encode capabilities
- **0007** — Raider keeps a never-compressed session archive plus an auto-compressed working history
- **0008** — Raider exposes its control surface to the model as virtual self-tools
- **0009** — request-side control params (reasoning effort, prompt caching) as a per-concern wire-format quartet
- **0010** — canonical inbound `ToolCall->extract($fmt,$data)` + symmetric `ToolChoice->to($fmt)` complete the value-object seam
- **0011** — response timing: engine-agnostic seconds + engine-native stages, first-write-wins
- **0012** — self-hosted runtime knobs as a per-concern wire-format value object
- **0013** — the wire envelope is a composed role (parallel `AnthropicCompatible`), nuancing 0006
- **0014** — self-hosted engines expose runtime metrics via `Role::Runtime::MetricsPoll` (Prometheus `/metrics` scrape)
- **0015** — `-excludes` role-composition pattern + per-family `engine_capabilities` correction (cache-control direction-pair); the per-dialect generation-parameter block as a deliberate dialect split
- **0016** — a wire envelope becomes a `Role::<X>Compatible` only when a second consumer needs it from a different parent; capability roles are roles from day one
- **0017** — `Response.created` is a `Langertha::Moment` value object (`0+` = epoch, `""` = ISO stamp with sub-seconds), reversing karr #92's engine-side epoch conversion
- **0018** — where a provider's wire *spelling* is normalized: value-object door (universal) / dialect role (family) / engine `around chat_response` (one provider)
- **0019** — model-scoped capability corrections (amends 0002): declarative `model_capability_corrections` keyed on `chat_model` (layer 3); no model-dependent branch and no `image_input` clear left in layer 2 (Gemini generations, Groq no-model guard, the vLLM/SGLang/HuggingFace/Replicate/NousResearch/AKIAnthropic no-claims are rows, k446); configuration rules fold in after the rows; `Engine::OpenAI` clears `reasoning_effort` for non-reasoning `gpt-4*` / `gpt-3.5*` / `chatgpt-*` / `gpt-5(.N)-chat` (silent drop, `thinking_budget` no longer croaks, temperature kept; config `+capabilities` claims it back, k462; `gpt-6-astra` / `gpt-6.1-sol` clear `tools_native`, `tool_choice_*`, `parallel_tool_use` on `Engine::OpenAI`, `OpenAIResponses` claims them back, k392)
- **0020** — Open-Responses envelope as third composed role `Role::ResponsesCompatible` (OpenAIResponses + Perplexity, divergence hooks — six since k213); both builders go through `generation_kwargs_for`, so `prompt_cache_key` reaches `/v1/responses` (Perplexity unchanged, k462)
- **0021** — pairwise capability exclusions (tools + `response_format`) croak at the `chat_f`/streaming layer — mechanism superseded by 0024
- **0022** — `RateLimit` resets split into typed instant (`*_reset_at`) + duration (`*_reset_after`), `undef` when the wire sent neither; `retry_after` seconds from `Retry-After`, errors (429) recorded before the croak (k300)
- **0023** — per-model reasoning wire-truth is a typed `Reasoning::Profile` resolved via `for_model($id)`; carries `is_reasoning_model` (k186) and multi-digit guards (k196); engines resolve through `reasoning_profile_for($model)` (configuration rules first, then the unchanged registry; `Profile->registry`, optional `Reasoning.profile`, k446)
- **0024** — pairwise capability exclusions are model-scoped (`model_capability_exclusions` on `Role::Chat`), engine-scoped on Groq/Cerebras; the effort-aware gpt-6 Chat Completions tools guard (astra / 6.1-sol refuse tools, luna / sol only at effort `none`) sits in `Engine::OpenAI`'s request builders instead, because the exclusions see no resolved effort and the tool loop never consults them (k392)
- **0025** — `temperature` emission is gated on the resolved reasoning effort, including the model's server default when none is set, for OpenAI reasoning models (gpt-5.1/5.2/5.4 default to reasoning off and keep temperature; an explicit `none` keeps it where the model accepts `none`); drop+carp, `temperature=1` passes
- **0026** — Raider/Raid extracted to sibling dist `langertha-raider`; core keeps generic primitives (`RunContext`, `Role::Runnable`) and the seams
- **0027** — sync LWP fallback for the async `_f` transport (`Request::SyncHTTP`, backend selection in `Role::AsyncHTTP`); IO::Async/Net::Async::HTTP are `recommends`; the shim fails a body shorter than its `Content-Length` like `Net::Async::HTTP` (k455)
- **0028** — public hook surface for sibling dists: `async_request_f`, `async_loop` (`Maybe[loop]`), `langfuse_timestamp`, `Usage->from_raw`; `tool_loop_response` / `tool_loop_calls` (k341); plugin hooks: `plugin_llm_call_failed` (each plugin hears of a call once, caller error unchanged), streams fire `plugin_after_llm_response` once with the aggregated `Response`, optional trailing `$call` on the after/tool hooks (k407, k410); `url_is_moved` + class-side `builtin_url` (k483); `Usage` `has_*_tokens` reported-predicates, Gemini missing-in-block = reported 0 (k411); `Role::PluginHost` name resolution: the first candidate whose file exists wins or dies with Perl's own load error, only a missing file moves on (k436); the nine `Role::Chat` helpers other files called are public and documented (`langertha_carp`, `gate_tool_choice`, `parallel_tool_calls_kwarg`, `url_model`; for engine wrappers `warn_model_override`, `system_messages`, `normalize_content_blocks`, `can_stream`, `aggregate_response`), no aliases, image-prefetch / realtime-stream privates stay private, their home after step 2 → ADR 0044 (k447)
- **0029** — provider manifest v1 (`Langertha::Manifest`): strict structure, open values, no secrets, dialect vocabulary incl. `anthropic-compat`, model-scoped capability allowlist; a config-only engine's `provider_id` is its `provider_name` / own name, and `engine.dialect` in a configuration file is checked against `dialect_for_engine` (k446)
- **0030** — server-side tools are a wire-pinned value object (`Langertha::ServerTool`, croaks off its wire) + `Role::ServerTools`/`server_tools` flag; provider-executed calls go to `Response.server_tool_calls`, never `tool_calls`; citations merged, deduped by url without `utm_*`
- **0031** — `Usage.input_tokens` keeps the wire's meaning; `input_includes_cache` records whether cache reads/writes are in it, and `Pricing` (optional cache rates) prices each token once
- **0032** — learned model capabilities: explicit `probe_model_capabilities_f` reads the provider's own model metadata (`Langertha::ModelProbe`, keyed by `model_metadata_format`) into a per-instance store applied after layer 3 and the generated file's `learned` facts, under the hand file's rules and `learned` facts (hand configuration is never overridden by probed data, k446) and under the layer-1/2 wire gates; `image_input` only; never implicit
- **0033** — `tool_wire_format` is model-scoped on `Engine::NousResearch`: resolved per instance from `chat_model` via `_is_hermes_model` (`hermes` for Hermes models, `openai` default for the ~341-model gateway's other slugs); the k251 capability rule and the `reasoning` prompt follow the same predicate (amends 0001/0002/0019, k238)
- **0034** — non-chat calls (embedding / transcription / image) return an opt-in `Langertha::CallResult` (value + `usage` via `Usage->from_raw`, `rate_limit`, `model`, `total_seconds`, `raw`) from `simple_embedding_result(_f)` / `simple_transcription_call(_f)` / `simple_image_result(_f)`; deliberately not `Langertha::Response` (chat-shaped), bare methods unchanged
- **0035** — a bound Gemini `cachedContent` owns `systemInstruction` / `tools` / `toolConfig`: `generateContent` drops them (both spellings, body and `%extra`) and carps once per engine, rather than croaking or merging into the cache; evidence is the observed server 400, not the docs (k340)
- **0036** — one Langertha-owned redirect policy (`Langertha::HTTP::Redirect`) on both transports: same origin unchanged, cross-origin keeps only representation headers and strips chain credentials from the URL, GET/HEAD only, no https→http; default `user_agent` is `Langertha::HTTP::UserAgent`, injected clients keep their own (k374, amends 0027)
- **0037** — `connect_address` pins an engine's TCP connection to a caller-checked IP (DNS-rebinding defence); Host, SNI and the certificate check keep the host name; async `on_ready` / sync request-scoped `_extra_sock_opts` + `_check_sock` wraps verify every connection before writing; cross-host redirects and unpinnable setups refuse (k375, amends 0036)
- **0038** — `stream_usage` capability (`Role::StreamUsage`): `OpenAICompatible::chat_stream_request` sends `stream_options.include_usage` itself (before `%extra`, the caller's value wins) on engines whose provider docs name the field; composed per engine, off when in doubt; `OpenAIResponses` clears it; not published in the manifest
- **0039** — images / PDFs in tool results are public capabilities `tool_result_images` / `tool_result_pdf` (`Role::ToolResultImages` / `Role::ToolResultPDF`); the registry is the single source `format_tool_results` reads (private `_tool_result_*_on_wire` hooks gone); base dependencies after the learned layer: both need a native form on the current `tool_wire_format` (`ToolResult->carries_native`), vision-needing forms (images; PDFs on responses/gemini, `ToolResult->native_needs_vision`) need `image_input`; anthropic PDF follows `_tool_result_source_blocks_on_wire` (not vision-gated); Gemini 3 and later; not published in the manifest (k380)
- **0040** — new `reasoning_wire_format` `chat_template_kwargs` (`Reasoning->to_chat_template_kwargs`, default on LlamaCpp + SGLang, opt-in elsewhere, vLLM stays `openai`): `none` → only `enable_thinking` JSON false, other levels → `enable_thinking` true + unclamped `reasoning_effort`; tri-state `thinking_enabled` is one concern with `reasoning_effort` (a per-request value of either replaces both engine values, croak only within one layer, off = effort `none`, a switch without a wire form carps, never croaks); caller `chat_template_kwargs` merged one level, caller keys win (unlike ADR 0038's whole-replace); amends 0009 (k382)
- **0041** — OTLP traces: pure payload builder `Langertha::Trace::OTLP` (no transport, no host needed) + PluginHost plugin `Plugin::OTel`, OTLP/HTTP JSON only (no protobuf, no OTel SDK); GenAI semconv pinned at v1.41.1 (`schemaUrl` …/schemas/1.41.1, re-pin k404); the exporter (not `Usage`, ADR 0031 unchanged) folds cache reads/writes into `gen_ai.usage.input_tokens` when `input_includes_cache` is false; `capture_content` off by default (on: `gen_ai.input/output.messages`, system prompt stays in input messages, image bytes stripped); no root span (k405), `execute_tool` spans are children of the requesting chat span, image generation = `generate_content` + `gen_ai.output.type=image`, provider name from an explicit table (gateways name the gateway); shared plumbing with `Plugin::Langfuse` in internal `Role::TracePlugin` (k403); streamed/failed calls traced, tool spans paired by call id, unreported counts omitted (k407, k410, k411); a config-only engine names itself (`provider_name` or the own name) ahead of the table (k446)
- **0042** — provider failures are a structured `Langertha::Error` (stringifies byte-identically to the old text, carries the sanitized full response, provider `code`, `kind` / `is_retryable` from plain-data rules); every engine `_f` fails with the object alone (Future 0.52 forbids "object via `->get`" plus "category in the failure list"), the transport category is `Error->category`, the request details are dropped; transport failures (both backends, LWP's synthetic 500 included) are kind `transport` without status; a 200 that is no usable answer throws it; `/metrics`, Langfuse, the `Content::Image` fetch and caller-usage croaks stay plain; methods are safe on `$@` itself; the GPU prose rule fires only on 500/502/503/504 or a failure in a 200 body or open stream; rules are code, a subclass changes them, no configuration section; the engine throws the subclass named by the constructor-only `error_class` on `Role::HTTP` (must already be loaded, never loaded by name; checked at construction with its rules compiled on the class; carried to clones, the model probe, config-only engines and every engine-building method; `_error_class` returns it, an override still wins) (k389, k454, k460, k466)
- **0043** — engine configuration as data: a per-class YAML (no secrets, never from the cwd; on POSIX refused when group/world-writable or foreign-owned, root accepts only root-owned; Windows loads unchecked, `%APPDATA%` fallback) under `${XDG_CONFIG_HOME:-~/.config}/langertha/{engines,generated}/<name>.yaml`; layers built-in < generated < hand < ENV (`LANGERTHA_ENGINE_<NAME>_*`, legacy `LANGERTHA_<NAME>_API_KEY` kept, new wins) < constructor; bare key replaces / `+key` adds / `-key` removes, `defaults`/`engine` always key by key; patterns exact id or `/re/i`; merged at the consuming seams: `capabilities` rules after the built-in rows (claims the wire cannot carry warn and are ignored), `reasoning_profiles` through `reasoning_profile_for` (first match: hand > generated > built-in; `for_model` unchanged), `defaults.response_size` a number or a map (exact > longest pattern > `default` > built-in per-model); no `errors` section (classification stays code); config-only engines: `Langertha->engine('Base','OwnName',…)` makes `Langertha::Engine::Configured::<OwnName>` once per process (own name = ENV prefix, file, manifest `provider_id`, trace provider name; collisions croak) and reads only its own `LANGERTHA_ENGINE_<OWNNAME>_API_KEY`, never a variable of its base, at the one seam `api_key_from_env`; `engine.base_url` sets the url on every engine (a url moved by ENV or file drops the legacy key; the new-style key is sent by design), `engine.dialect` is checked, `extends` is compared by name, never loaded; a hand-written subclass with its own url is deliberately left as it is (k467); whether the url moved is one rule, public as `Class->url_is_moved(%args)` / `$engine->url_is_moved` (a constructor url never counts, a refused file croaks as in `new`), `builtin_url` works on the class (k483); a key goes only to a host the user named (k485 audit): `AKI->openai`/`anthropic` hand no key to a moved url (k490, k497), a false url croaks instead of the OpenAPI spec server (k491), the ENV url is checked like `engine.base_url` (k493), the generated file may not set `engine`/`extends`/`provider_name` (k494), HuggingFace sends its key to the Hub only for its router or an explicit `hub_url` (k492); `langertha config update <engine>` (`bin/langertha`, `Langertha::Config::Update`) writes only the generated file (`models`, probed `learned` facts), `Langertha::Config->ignore_generated` lets it replace a refused one; hand configuration is never overridden by generated or probed data (order: built-in + generated rules < generated `learned` < instance probe < hand rules < hand `learned`); `verification_level` (`live` | `documentation-derived` | `unverified`, file > built-in; TSystems / NousResearch-Hermes documentation-derived, Replicate / config-only unverified) and `extensions.langertha.verification` per manifest model; no prices or context windows shipped; phases 1-5 and 7-9 landed, 6 dropped; gap k464; amends 0019/0023/0029/0032 (k446)
- **0044** — `Role::Chat` is split into infrastructure roles it composes itself (`Role::Warnings`: `langertha_carp` + once-per-engine record; `Role::ChatControls`: per-request controls, `gate_tool_choice`, `parallel_tool_calls_kwarg`; `Role::ContentBlocks`: `normalize_content_blocks`, `inline_image_*`), none a capability (allowlisted in `t/78`), same public methods and constructor arguments on every chat engine; engine-free stream reducers + `openai_tool_call_deltas` in the plain module `Langertha::Stream::Aggregate` (public for siblings, first consumer skeid, k440; `ToolCall->extract` stays the door; `aggregate_response` stays on `Role::Chat`); a moved helper warns through `langertha_carp` and croaks through `Langertha::Config->croak_at_caller`, which skip every `Langertha::` frame, so there is no `@CARP_NOT` list (k477; `t/76` pins the caller's line for every entry point); `content_format`, image prefetch, async streaming, `chat_f` and the exclusions stay; `Role::Tools`' two unguarded `langertha_carp` sites fall back to a plain `carp` (k476), and whether `Role::Tools`/`ReasoningEffort` compose `Role::Warnings` stays open (k476); step 3 (`Role::Langfuse` off `Role::Chat`) is dropped from 0.600 by the k447 coordinator decision because no current composer benefits and `Plugin::Langfuse`/`Plugin::OTel` retain the method-library dependency; this is not a maintainer decision on the long-term structure (k447)

Format + when-to-write: skill `langertha-adr`; backfill new ones via the `langertha-adr-auditor`
agent. `CONTEXT.md` is the domain language for the tools lane (canonical terms, not a decision
log) — ADRs link to it, they don't restate it.

## Build & test

Uses the `[@Author::GETTY]` Dist::Zilla plugin bundle.

```bash
dzil test                       # Build and test (recursive)
maint/test                      # Whole suite: recursive, parallel, failures only, names every skip
maint/test t/60_tool_calling.t  # Only these files or directories
prove -lv t/60_tool_calling.t   # Single test, verbose
```

**Verify recursively.** `prove -l t/` is NOT recursive and silently skips `t/` subdir tests.
Use `maint/test` or `dzil test`; `maint/test` refuses to run while any `TEST_LANGERTHA_*`
variable is set. Live tests (the `t/8x` files gated in `BEGIN` — list in skill
`langertha-testing`) cost real money — be selective. A key alone arms nothing: each needs the master
switch `TEST_LANGERTHA_LIVE=1` plus `TEST_LANGERTHA_<ENGINE>_API_KEY` (self-hosted ones a server
URL). Pro / Opus pins also need `TEST_LANGERTHA_LIVE_EXPENSIVE=1`; image generation (`t/84`) needs
all four of `TEST_LANGERTHA_LIVE`, `_EXPENSIVE`, `_ULTRALARGE` and `_IMAGES`. The switches never go
into `.env`.
**TSystems is not live-testable** — no developer key is available to the project (the `.env`
key is empty and none is obtainable), so its wire behavior is **documentation-derived, not
live-verified**; treat `docs.llmhub.t-systems.net` as the source of truth for it
(→ ADR 0024 / karr #184).
Requires perl 5.24 (`cpanfile`, pinned by `t/00_minimum_perl.t`: `Future::AsyncAwait` passes a
cancel on to the awaited future only from there on).
Test framework: `Test2::Bundle::More`. Shared test helpers live in `t/lib/Test/` (`FreePort`,
`FixtureHTTP`, `LocalHTTPDaemon`, `MockAsyncHTTP`, …). `dzil release` is forbidden without explicit go-ahead
(house rules).

## OOP / Async / MCP / POD

- **Moose exclusively.** Every class ends with `__PACKAGE__->meta->make_immutable`. One
  documented exception: `Langertha::Moment` subclasses the XS `Time::Moment` (blessed SCALARs,
  constructors bless from inside XS) — do not "convert it to Moose". → **ADR 0017**.
- **`Future::AsyncAwait`** (>= 0.66) for all async methods; **IO::Async** event loop when
  `Net::Async::HTTP` is installed, else a blocking sync LWP fallback (IO::Async is `recommends`) → **ADR 0027**.
- **JSON booleans** go through `JSON->true` / `JSON->false` (or `JSON::MaybeXS::true` / `false`)
  and `JSON::MaybeXS::is_bool`, never a `JSON::PP::Boolean` class name; `JSON::PP` is not a
  direct prerequisite. `YAML::PP`'s `boolean => 'JSON::PP'` is a YAML::PP mode name, leave it:
  it makes YAML::PP load JSON::PP and return `JSON::PP::Boolean` objects, which `is_bool`
  recognizes.
- **MCP**: any `Net::Async::MCP`-compatible client via `mcp_servers` (user-supplied, not a core
  dependency since ADR 0026), `MCP::Server` (tool definitions, `inputSchema` camelCase).
- **POD**: `@Author::GETTY` PodWeaver. `# ABSTRACT:` required on every `.pm`; inline `=attr`,
  `=method`, `=seealso`. Use the `langertha-pod-writer` agent for documentation.
- **Naming** (enforced by `.perlcriticrc` on every `dzil test`): packages are
  `CamelCase` (`vLLM` brand exempt), subroutines and variables are `snake_case`.
  Moose lifecycle methods (`BUILD`, `DEMOLISH`, `FOREIGNBUILDARGS`, …) and tied-method
  names are exempt. Ambiguous single-letter names (`$x`, `$obj`, …) are prohibited.
  Run `perlcritic --profile .perlcriticrc lib/ bin/ maint/` locally.

## Architecture

### Engine hierarchy (`lib/Langertha/Engine/`)

```
Engine::Remote              url required, JSON + HTTP
  │
  ├── Engine::AnthropicBase /v1/messages format, x-api-key auth, SSE streaming
  │     ├── Anthropic       Claude models, thinking blocks, tool_use
  │     ├── MiniMaxAnthropic MiniMax via legacy /anthropic shim endpoint
  │     ├── MoonshotAnthropic Moonshot Kimi via /anthropic shim endpoint
  │     ├── AKIAnthropic   AKI.IO via /anthropic shim endpoint, EU/Germany
  │     └── LMStudioAnthropic LM Studio Anthropic-compatible endpoint
  │
  ├── Engine::OpenAIBase    /chat/completions format, Bearer auth, SSE streaming
  │     │  Cloud providers (url has default, api_key from env)
  │     ├── OpenAI          gpt-5.6 family + gpt-6-astra flagship, embeddings, whisper transcription, structured output
  │     │     └── OpenAIResponses  /v1/responses API (reasoning models like gpt-5.5-pro); composes `Role::ResponsesCompatible` (`responses` tool/reasoning wire format — shared with Perplexity's Agent API) + `Role::ServerTools` (OpenAI hosted tools); no streaming
  │     ├── DeepSeek        deepseek-flash (V4.1) / v4-pro, structured output
  │     ├── Groq            ultra-fast inference, whisper transcription, structured output
  │     ├── XAI             xAI Grok (grok-4.7), 500K context, agentic tool calling, Imagine image generation
  │     ├── Mistral         EU-hosted, embeddings, Voxtral transcription, structured output
  │     ├── MiniMax         Shanghai (default), ~200K context, M3
  │     ├── Moonshot        Moonshot Kimi (kimi-k3), multimodal, 1M context
  │     ├── NousResearch    Hermes models, <tool_call> XML tool format
  │     ├── Cerebras        wafer-scale chips, fastest inference
  │     ├── OpenRouter      meta-provider, 300+ models, provider/model format
  │     ├── Replicate       thousands of open-source models, owner/model format
  │     ├── HuggingFace     Inference Providers, org/model format
  │     ├── AKIOpenAI       EU/Germany, GDPR-compliant
  │     ├── TSystems        T-Systems AIFS / LLM Hub, T-Cloud Germany + EU hyperscaler models
  │     ├── Scaleway        EU-hosted Generative APIs, drop-in OpenAI replacement
  │     ├── Hetzner         Hetzner Inference (DE, OpenAI-compatible, vision on multimodal models)
  │     │  Self-hosted (url required, no api_key)
  │     ├── OllamaOpenAI    Ollama /v1 endpoint, embeddings
  │     ├── vLLM            high-throughput inference, single-model server
  │     │     └── VLLMHook  vLLM + IBM vLLM-Hook plugin (attention/hidden-state/steering probes)
  │     ├── SGLang          SGLang OpenAI-compatible server, fast structured output, embeddings
  │     ├── LlamaCpp        llama.cpp server, embeddings
  │     └── LMStudioOpenAI  LM Studio's OpenAI-compatible endpoint
  │
  ├── Engine::TranscriptionBase  Transcription-only OpenAI-shape base (no chat/tools)
  │     └── Whisper         self-hosted speaches (ex faster-whisper-server) etc.
  │
  ├── Virtual               rule-driven in-process engine (no network, no key) for tests and hand use; OpenAI-shaped, composes OpenAICompatible directly, not OpenAIBase
  │     └── Mock            thin alias of Virtual
  │
  │  Non-OpenAI formats (own request/response handling)
  ├── Perplexity            Agent API (/v1/agent), Open-Responses envelope via Role::ResponsesCompatible; search-augmented, citations; client function tools, no `tool_choice` (k213)
  ├── Gemini                ?key= auth, functionDeclarations, thought parts, embedContent embeddings
  ├── Ollama                native /api/chat, NDJSON streaming, OpenAPI spec
  ├── AKI                   key-in-body auth, EU/Germany, /api/call/{model}
  └── LMStudio              LM Studio native API (non-OpenAI/non-Anthropic)
```

- **LMStudio family** — `LMStudio` (native), `LMStudioOpenAI` (OpenAI-compatible),
  `LMStudioAnthropic` (Anthropic-compatible). Pick whichever the server serves.
- **AKI family** — three faces of the same service, all on `LANGERTHA_AKI_API_KEY`:
  `AKI` (official native API, changes often), `AKIOpenAI` (more stable OpenAI-compatible,
  sometimes lacks features), `AKIAnthropic` (`/anthropic` shim, `x-api-key`). All provided;
  no endorsement. Unknown-model handling differs per face: `AKIOpenAI` rejects an unknown ID
  loudly; `AKI` (native) errors on a gated/unknown endpoint (e.g. `Client not authorized for
  endpoint <name>!`) rather than substituting; only the `AKIAnthropic` shim silently answers
  with a different model. Check `$response->model` / watch for errors when it matters which model
  replied.
- **Whisper / `->whisper`** — `Whisper` extends `TranscriptionBase` (transcription only, no
  chat/tools/embeddings). The `whisper` attribute on `OpenAI` returns a `TranscriptionBase`
  pre-configured with the parent's `api_key`/`url`.

### Roles — composition patterns

Dialect bases compose roles with the **`with map { 'Langertha::Role::'.$_ } qw(...)`**
pattern (not the simpler `with 'Langertha::Role::X'`). This is the `-excludes`
canon — the explicit list makes the *intentional* role set visible and resolves
collisions on `_build_*_wire_format` / `content_format` / `stream_format`
between overlapping roles. Dialect-specific subclasses override the colliding
defaults via `around engine_capabilities` (the ADR 0002 escape hatch) to
delete the inapplicable flag for their family. → **ADR 0015**.

### Roles (`lib/Langertha/Role/`)

- **Capabilities** — `engine_capabilities` registry + `supports($cap)`; flags derive from the
  composed role inventory (`%ROLE_TO_CAPS`), engines correct wire reality via
  `around engine_capabilities`. → **ADR 0002**.
- **Chat** — sync/async chat (`simple_chat`, `simple_chat_f`); `chat_f(messages, tools,
  tool_choice, response_format)` for single-turn structured calls (auto-rewrites per wire reality).
- **Tools** — MCP tool-calling loop (`chat_with_tools_f`, `mcp_servers`); thin tag-driven
  orchestration over the value objects. → **ADR 0001**.
- **HermesTools** — `<tool_call>` XML tag names + prompt template for the `hermes` wire format.
- **Streaming** — SSE / NDJSON streaming. **StreamUsage** (`stream_usage`) — the OpenAI-wire stream
  request asks for the token usage (`stream_options.include_usage`), per provider docs → **ADR 0038**.
  **Embedding**, **Transcription**, **ImageGeneration**.
- **HTTP** (sync + async; backend selection in **AsyncHTTP**, ADR 0027) · **JSON** (`$self->json`) · **OpenAICompatible** ·
  **AnthropicCompatible** (`/v1/messages` envelope, parallel to `OpenAICompatible`) ·
  **ResponsesCompatible** (Open-Responses `/v1/responses` + `/v1/agent` envelope, shared by
  `OpenAIResponses` + `Perplexity` via divergence hooks — ADR 0020) ·
  **OpenAPI** (spec validation; `openapi_spec_class` names the generated `Langertha::Spec::*` class an engine loads lazily, k433) · **ThinkTag** (`<think>` filtering) · **Langfuse** (observability).
- **Runtime::MetricsPoll** — async Prometheus `/metrics` scrape for self-hosted engines
  (vLLM, SGLang, llama.cpp). URL derived by stripping the trailing `/v1` from the engine's
  `url`; Ollama is intentionally not composed (its stats live at `/api/ps` in JSON).
  → **ADR 0014**.
- **ServerTools** — `server_tools` capability + per-engine default server-side tools, composed by
  `OpenAIResponses` (the `_server_tool_wire_check` hook carries provider divergence). → **ADR 0030**.
- **ImageInput** — `image_input` capability, model-scoped ("the model sees the image", not just
  "the wire carries it"); family defaults + allowlists per engine, gateways/self-hosted don't claim;
  never blocks; `tool_result_images` depends on it. → **ADR 0019** (k266, k344, k359, k361 Updates).
- **ToolResultImages** / **ToolResultPDF** — `tool_result_images` / `tool_result_pdf`: a tool's image /
  PDF reaches the model natively (else the k336 placeholder); `format_tool_results` reads the flags;
  composed by AnthropicBase, OpenAIResponses, Gemini (both), Perplexity (images only). → **ADR 0039**.
- **SystemPrompt**, **Temperature**, **ResponseSize**, **ContextSize**, **Seed**,
  **ResponseFormat** (`decode_loose_json`), **Models**, **ParallelToolUse**.
- **ReasoningEffort** (`reasoning_effort`) · **PromptCache** (`prompt_cache` / `prompt_cache_key`)
  — request-side controls serialized per-wire by value objects, keyed by per-concern
  `reasoning_wire_format` / `cache_wire_format` (separate from `tool_wire_format`). → **ADR 0009**.

- **RuntimeKnobs** (`knob_wire_format` `vllm` | `sglang` | `llamacpp`) — self-hosted prefix-cache knobs
  (`prefix_cache_salt`, `cache_prompt`, `n_cache_reuse`, `id_slot`, …) via `Langertha::Runtime::Knobs`;
  composed by vLLM, SGLang, LlamaCpp. → **ADR 0012**.
- **CachedContent** — Gemini explicit `cachedContent` resource lifecycle (create/get/list/update/delete).
- **StaticModels** — hardcoded model list for engines without a usable `/models` endpoint
  (Perplexity, NousResearch, MiniMax, MiniMaxAnthropic, Moonshot, MoonshotAnthropic, AKIAnthropic, Hetzner). **KeepAlive** — Ollama native
  `keep_alive` (model residency duration).
- **PluginHost** (Chat, Embedder, ImageGen, Engine::Remote) · **Runnable** (dependency-free
  `run_f` execution contract, generic) · **Warnings** (`langertha_carp`: warnings at the
  caller's line, optionally once per engine) · **ChatControls** (per-request controls, `gate_tool_choice`,
  `parallel_tool_calls_kwarg`) · **ContentBlocks** (content-part serialization, `normalize_content_blocks`, `inline_image_*`) — all three composed by `Role::Chat` (ADR 0044). **Langertha::Stream::Aggregate** is the engine-free module the stream reducers delegate to — infrastructure roles, not capabilities. (The Raid
  orchestration nodes that consumed Runnable moved to langertha-raider.)

### Core classes

- **Langertha::Response** — LLM response (stringifies to content). `tool_calls` is
  `ArrayRef[Langertha::ToolCall]` — single source of truth, native + synthetic. → **ADR 0003**.
- **Langertha::Tool / ToolCall / ToolResult / ToolChoice** — canonical tool wire-translation
  value objects, dispatched by `tool_wire_format`. Definitions, calls, result blocks, and
  selection policy each own their per-format serializers. → **ADR 0001**, `CONTEXT.md`.
- **Langertha::ServerTool / ServerToolCall** — provider-native server-side tools (web search,
  remote MCP, …) pinned to one `tool_wire_format` (Phase 1: `responses`), and the record of a
  call the provider ran (`Response.server_tool_calls`). → **ADR 0030**.
- **Langertha::Reasoning / PromptCache** — request-side control value objects (reasoning effort,
  prompt caching); per-format serializers dispatched by `reasoning_wire_format` /
  `cache_wire_format`. → **ADR 0009**.
- **Langertha::Moment** — the instant a provider reports (`Response.created`); a `Time::Moment`
  subclass that numifies to the Unix epoch and stringifies to the full ISO-8601 stamp.
  `from_wire` is the lenient inbound door (never dies; an unreadable stamp drops the field);
  the same door builds `RateLimit`'s `*_reset_at` instants and reads, at call time, the
  `CachedContent` stamps behind `age_seconds` / `is_expired` (the attributes stay strings; k432).
  Deliberately **not** Moose — the one documented exception, asserted in
  `t/91_response_created.t`. → **ADR 0017**.
- **Langertha::Stream / Stream::Chunk** — streaming iteration; `Stream::Chunk` carries
  `tool_calls`, aggregated by `Role::Chat::aggregate_tool_calls`.
- **Langertha::Content::Image** — provider-agnostic vision input.
- **Langertha::Result** — reserved-namespace stub; the result value object moved to
  `Langertha::Raider::Result` in langertha-raider, the stub stays for CPAN index continuity.
- **Langertha::RunContext** — dependency-free structured execution context (input/state/branch/
  merge) for runnable nodes; a generic core primitive, decoupled from Raider.

### Tool & structured-output flow

`tool_wire_format` (`openai` | `anthropic` | `gemini` | `ollama` | `responses` | `hermes`) keys
all tool wire-translation through the value objects; `chat_f` auto-rewrites between
tools / `tool_choice` / `response_format` when the wire reality demands it (e.g. Perplexity →
`response_format=json_schema` + synthetic ToolCall; first-party Anthropic → native
`output_config.format`; the `/anthropic` shims → synth tool + forced choice). Every case lands as
a `Langertha::ToolCall` on `Response.tool_calls`. The full
decision matrix, the per-provider wire payloads, and the resolved vocabulary (Result envelope,
Assistant echo) live in **`CONTEXT.md`** and **ADRs 0001–0003, 0005** — read those before changing
the seam, and reconcile any drift (open karr tickets #1, #2).

## Raider (autonomous agent) → sibling distribution langertha-raider

The autonomous agent (`Langertha::Raider`, `Raider::Result`), the Raid orchestration layer
(`Langertha::Raid`, `Raid::Loop/Parallel/Sequential`) no longer ship in core; raider talks MCP
through `Net::Async::MCP` directly (the planned `Langertha::Raider::MCP` wrapper was never
built — ADR 0026 update). They live in **langertha-raider**
(`requires 'Langertha'`, never the reverse — same pattern as langertha-holmgang/knarr/skeid).
`Langertha::RunContext` and `Langertha::Role::Runnable` (the run context + `run_f` contract those
nodes use) stay in core as dependency-free generic primitives. ADRs 0007/0008 record Raider
decisions and stay here as history.

Core keeps the seams they build on: `Role::Tools` / `chat_with_tools_f` (with a duck-typed
`mcp_servers` ArrayRef of any Net::Async::MCP-compatible client), `Role::PluginHost`,
`Langertha::Plugin`. `Langertha::Result` remains a reserved-namespace stub (its code moved to
`Langertha::Raider::Result`; `Langertha::MCP::Client` was never released, so it is simply gone). The lazy `use Langertha qw( Raider )` sugar in
`Langertha.pm` and the `->isa('Langertha::Raider')` check in `Plugin.pm` stay and light up once
langertha-raider is installed.

## Skills map

| Need | Skill |
|---|---|
| Engine creation, MCP, plugin pipeline (architecture); Raider usage (sibling dist langertha-raider) | `perl-ai-langertha` |
| Changing core: capability layers, wire-format tags, envelope roles, adding an engine | `langertha-internals` |
| Writing / reviewing tests: layers, fixtures, local HTTP daemon, live gating | `langertha-testing` |
| Moose patterns (attributes, roles, BUILD, immutability) | `getty-perl-moose` |
| Async (IO::Async, Future, Future::AsyncAwait lifecycle) | `perl-io-async-future` |
| dist.ini / `[@Author::GETTY]` bundle, POD conventions, next-version | `getty-perl-release-author-getty`, `perl-release-dist-ini` |
| Commit message conventions | `getty-git-commit-style` |
| Commit / push cadence, rebase vs merge, branch hygiene | `getty-git-usage` |
| ADR format + backfill method | `langertha-adr` |
| GitHub public issues (`gh`) guardrails | `langertha-github-issues` |
| karr board commands | `kanban-issues-karr-coordination` |
| Work across core and the siblings (holmgang, knarr, raider, skeid): ownership, cross-board cards, pins, release order | `langertha-coordination` |
