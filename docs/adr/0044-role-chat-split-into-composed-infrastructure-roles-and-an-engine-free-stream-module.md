# ADR 0044 — `Role::Chat` is split into infrastructure roles it composes itself, plus an engine-free stream module

- Status: accepted
- Date: 2026-12-10
- Tags: roles, composition, chat, streaming, warnings, content-parts, cross-dist, refactor
- Cross-links: ADR 0016, ADR 0028, ADR 0015, ADR 0002, ADR 0001, ADR 0003, ADR 0010, ADR 0005, ADR 0021, ADR 0024, ADR 0025, ADR 0027
- karr: k447 (step 2; skeid side k440, skeid k155; parked k476)

## Context

`Role::Chat` is composed by every chat engine and had grown to about 2100 lines in ten clusters.
On 2026-12-09 the maintainer decided to take it apart in three steps for 0.600 (k447): step 1
makes the privates other files call public (ADR 0028, k447 step-1 Update), step 2 extracts the
cheap clusters (controls and warnings, stream aggregation, the dialect helpers), step 3 takes
`Role::Langfuse` out of `Role::Chat`. The expensive clusters (image prefetch, async streaming,
`chat_f` and the exclusions, a type for conversation elements) are a later round with an ADR of
their own.

Step 1 left `Role::Chat` at 2274 lines (the new `=method` POD included) and left one question
open in ADR 0028: where the public helpers live after step 2. ADR 0016 gives the test for two
kinds of role, wire envelopes and capabilities. The clusters step 2 moves are neither: they are
plumbing every chat engine needs, whatever its wire.

## Decision

### 1. Three infrastructure roles, composed by `Role::Chat` itself

| Role | Holds | Needs |
|---|---|---|
| `Role::Warnings` | `langertha_carp` and its once-per-engine seen-set `_warned_drops` (ADR 0025) | nothing |
| `Role::ChatControls` | the canonical per-request controls (`%CANONICAL_CONTROLS`, `_extract_controls`, the control-name guard), `gate_tool_choice`, `parallel_tool_calls_kwarg` | `requires 'supports'`; composes `Role::Warnings` |
| `Role::ContentBlocks` | content-part serialization: `normalize_content_blocks` and its per-wire helpers, the `_content_inline_images_only` default (0), the `inline_image_fetch_timeout` / `inline_image_max_bytes` / `inline_image_url_filter` attributes | `requires 'content_format'` |

`Role::Chat` composes all three in its one `with` line, next to `ThinkTag`, `Langfuse` and
`AsyncHTTP`. No engine names them. Every chat engine keeps the same public methods and the same
constructor arguments; only the package that defines a method changes.

None of the three is a capability: none is in `%ROLE_TO_CAPS`, and each is listed with its
reason in the non-capability allowlist of `t/78_capability_registry.t` (ADR 0016's axis test,
ADR 0002). `t/93_chat_public_helpers.t` pins which role defines each public helper, that it is
documented there with `=method`, and that `Role::Chat` composes all three.

### 2. Stream reduction is a plain module, `Langertha::Stream::Aggregate`

Not a role: a plain package of class methods that needs no engine and keeps no state.

- `tool_calls`, `thinking`, `usage` reduce the `Stream::Chunk`s of a finished stream.
  `Role::Chat`'s `aggregate_tool_calls` / `aggregate_thinking` / `aggregate_usage` stay where
  they are and delegate.
- `openai_tool_call_deltas(\%state, $fragments, $finish_reason)` assembles Chat-Completions
  `delta.tool_calls` fragments (the k221 contract of ADR 0003). `Role::OpenAICompatible`'s
  `parse_stream_chunk` delegates to it. The finished calls are read by
  `ToolCall->extract('openai', …)`, the same door `chat_response` uses, so the inbound door stays
  one (ADRs 0001, 0003, 0010).
- Per-stream state is the caller's HashRef and must be one: anything else croaks at the
  caller's line, because fragments kept in a throwaway hash would never come back.
- It does not look for errors. Any non-empty `finish_reason`, `error` included, delivers the
  pending calls; checking the payload first is the caller's job, as `parse_stream_chunk` does.

`aggregate_response` stays on `Role::Chat`. It builds a Moose `Langertha::Response`, reads the
engine's `rate_limit`, and goes through the `aggregate_*` methods, which a subclass can
override (none in `lib/` does today). That is engine-bound work.

The module is public for sibling distributions. Its first consumer is langertha-skeid, whose
Ollama stream protocol loaded `Engine::OpenAIBase` only to assemble tool-call deltas (core
k440, skeid k155).

### 3. The `@CARP_NOT` rule for moved helpers

A helper moved out of `Role::Chat` that plain-`carp`s or `croak`s on `Role::Chat`'s behalf lists
`Langertha::Role::Chat` in its package's `@CARP_NOT`. `ChatControls` (its control-name guard
warns for `chat_messages`) and `ContentBlocks` (a part the wire cannot carry croaks for
`chat_messages`) do. `langertha_carp` needs nothing: it marks every `Langertha::` frame
internal and reports the first frame outside them.

### 4. Deliberately not done

- **The `can('langertha_carp')` guards in `Role::Tools` and `Role::ReasoningEffort` stay.**
  Making those roles compose `Role::Warnings` would change behavior for classes that use them
  without `Role::Chat` (core and raider test engines, `ReasoningEffort`-only classes): the
  once-per-engine dedup would start to apply, and `ReasoningEffort` falls back to a plain
  `carp` today. Parked on k476, which also holds the two unguarded `Role::Tools` call sites.
- **`_extract_controls` stays private.** Only `Role::Chat` and a test call it; its `=method`
  POD became a comment.
- **`content_format` stays in `Role::Chat`.** `Engine::AnthropicBase` and `Engine::Perplexity`
  exclude it from `Role::Chat` (the `-excludes` canon, ADR 0015) so their envelope role
  supplies it. Moving it would move the exclusion target. `ContentBlocks` only `requires` it.
- **Image prefetch (`_prefetch_inline_images_f`), async streaming, `chat_f` and the
  exclusions stay in `Role::Chat`.** They are the post-0.600 round; `chat_f` and the
  exclusions are bound to `Role::Chat` by ADRs 0005, 0021 and 0024.

### 5. What `Role::Chat` keeps

1754 lines after step 2 (2274 → 2013 → 1998 → 1754 over the three cuts): the entry points,
the capability exclusions and model-scoped wire decisions, `chat_f` with the ADR 0005 matrix,
async streaming, image prefetch, `aggregate_response`, and `content_format`.

## Rationale

**Composed by `Role::Chat`, not by each engine.** Three reasons:

- No engine file changes. None of the three cuts touches a file under `lib/Langertha/Engine/`.
- Method conflicts are still found in one place. Moose composes the roles of one `with`
  together, so a name clash between two of them becomes a requirement that fails when a chat
  engine without its own method of that name is built, the same for every engine. (A sub that
  `Role::Chat` itself defines silently wins over a composed role's, as a class's does, so a
  moved method must not be left behind in `Role::Chat` too; `t/93` checks the defining
  package for the public helpers.) Engine overrides keep working: the four
  inline-only engines (`OllamaOpenAI`, `Cerebras`, `Moonshot`, `LMStudio`) define
  `_content_inline_images_only` as a plain sub in the class, and a class method wins over a
  role's.
- It is a pure move, so it can be proven by comparison. Each cut compared HEAD against the
  tree and found them identical after line numbers were normalized: 24 request/warning cases
  for cut 1, 21 stream cases for cut 2, and 98 request bodies and croaks for cut 3 (plus the
  installed `_content_inline_images_only` package and value on all 37 chat engines).

(The first and third reasons can be checked in the commits and the card's progress notes; the
second is my inference of why one `with` in `Role::Chat` was chosen over one per engine.)

**Roles for the three, a module for stream reduction.** The three roles hold attributes
(`_warned_drops`, `inline_image_*`) or call engine methods (`supports`, `content_format`), so
they need an instance and are roles. Stream reduction reads only chunks and returns value
objects, so it needs no engine. As a plain module it is loadable on its own: about 126 modules
against about 417 for `Engine::OpenAIBase` (reviewer's measurement; the counts differ by one or
two with the environment). That is what k440 asked for.

**Infrastructure is a third kind of role, not a capability.** A capability role advertises a
flag through `does($role)` (ADR 0002). These three are present on every chat engine, so a flag
for them would carry no information, the same reason `Role::Langfuse` and `Role::PluginHost`
are on the allowlist. ADR 0016's envelope trigger does not apply either: they carry no wire
envelope.

**The `@CARP_NOT` rule keeps the reported line.** Without it, a croak raised in
`ContentBlocks` for `chat_messages` names a line inside `Role/Chat.pm`; the cut-3 comparison
counted 17 croaks that would move there. Listing `Role::Chat` makes Carp skip it, so the
message still names the caller's line, as it did before the move. `t/78_content_blocks_role.t`
fails with the `@CARP_NOT` line removed.

## Consequences

- Engine authors and wrappers call the same methods as before step 2. The public names of
  ADR 0028 are unchanged and callable on every chat engine; their defining package is what
  moved.
- POD links to the `inline_image_*` attributes point at `Role::ContentBlocks`
  (`Content::Image`, `Role::HTTP`). The `lib/Langertha.pm` catalogue lists the three roles and
  `Langertha::Stream::Aggregate`.
- A new helper split out of `Role::Chat` later follows the same shape: an infrastructure role
  composed by `Role::Chat`, with `requires` for what it reads from the engine, an allowlist
  entry in `t/78`, and `@CARP_NOT` if it warns or dies on `Role::Chat`'s behalf.
- Older ADRs that name a moved method under `Role::Chat` (0025's `langertha_carp`, 0027's
  `inline_image_fetch_timeout`, 0040's `%CANONICAL_CONTROLS`) carry a pointer here.

## Future work

- **Step 3 (k447, not done).** Take `Role::Langfuse` out of `Role::Chat` and compose it on the
  engines. This makes no engine lighter: `Role::HTTP` loads LWP at file scope first. The gain
  is a `Role::Chat` that loads without LWP (`Role::Langfuse` loads it at file scope today).
  The `langfuse_*` constructor arguments must stay on every engine.
- **k476** — whether `Role::Tools` and `Role::ReasoningEffort` compose `Role::Warnings` or keep
  the `can` guards; two unguarded `Role::Tools` call sites die on a class without `Role::Chat`.
- **skeid k155** — skeid switches its Ollama stream to `openai_tool_call_deltas`; k440 closes
  after that.
- The post-0.600 round (image prefetch and async streaming as roles; `chat_f` and the
  exclusions; a conversation-element type) gets an ADR of its own.
