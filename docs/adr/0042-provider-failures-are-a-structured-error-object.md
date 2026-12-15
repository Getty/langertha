# ADR 0042 — Provider failures are a structured `Langertha::Error` that stringifies to the old text, carries the whole sanitized response, and classifies by data rules

- Status: accepted
- Date: 2026-12-10
- Tags: errors, http, observability, public-api, siblings, security
- Cross-links: ADR 0022, ADR 0028, ADR 0029, ADR 0036, ADR 0041
- karr: k389 (from langertha-holmgang k16, k9; phase 2 k454; rule configuration k446; public `error_class` k466)

## Context

Until k389 every failed provider call ended in a plain string: `croak` or `die` with
`<engine class> request failed: <status line> - <body>` (and the variants `streaming request
failed`, `tool chat request failed`, `response carried an error`, `stream carried an error`),
plus the ` at FILE line N.` location Perl appends. The siblings that build on core
(langertha-holmgang, -raider, -knarr, -skeid) had nothing else to go on:

- They classified failures by regex over that text: holmgang's `Target` decides
  context-window-exceeded, no-vision and retry-on-429/5xx from it, and callers stripped the
  ` at FILE line N` suffix by regex before showing or storing it.
- There was no machine-readable signal. The provider's own error code (`insufficient_quota`,
  `context_length_exceeded`, `RESOURCE_EXHAUSTED`, …) existed only inside the body text.
- The body in the text is cut at `$Langertha::Role::HTTP::error_body_max_length` (500
  characters). A caller could raise it with `local` around `chat_f`, but only on the sync path:
  on the async path the text is built after the `await`, when the `local` has already ended.

Core has about 316 raising sites. About 245 of them are caller-usage croaks (a bad argument, a
missing capability, an unsupported combination); they are not provider failures. The provider
and HTTP failure text came from one choke point: `Role::HTTP::_request_failed_message` (with
`_body_error_text` for errors inside a 200 body) and its call sites.

The text is pinned: about 236 test assertions in core and holmgang's regexes match its wording.

## Decision

1. **One base class in core, `Langertha::Error`; siblings derive from it.** It is thrown for a
   non-2xx answer (chat, streaming, the tool loops, embedding, transcription, image
   generation, the `Langertha::Chat` wrapper) and for a failure the provider reports inside a
   `200` body or an open stream (an `error` object, an SSE `error` event, OpenRouter's
   `choices[0].error` or `finish_reason` `error`, an Ollama NDJSON `error` line). Caller-usage
   croaks stay plain croaks. The engine picks the class through an overridable `_error_class`
   on `Role::HTTP`; a sibling builds its own subclass rather than a parallel hierarchy.
   *(Since k466 the public way is the constructor argument `error_class`; `_error_class`
   returns it. See the Update (k466) below.)*

2. **It stringifies byte-identically to the old text, location included.** The object holds
   `message` (the old text without location) and `location`. `throw` replaces a former
   `croak` and computes the location the way Carp would at the caller; `throw_at(__FILE__,
   __LINE__)` replaces a former `die` and computes it the way `die` would on that line
   (`caller` is not enough there: a lone statement in a block can report the enclosing `if`
   line). A bare re-`die` gets the `...propagated at` line through `PROPAGATE`, on a copy.
   `TO_JSON` returns the string. The one visible change is `ref $@`: `Langertha::Error` (or a
   subclass) instead of the empty string. The same object reaches the
   `plugin_llm_call_failed` hook and the caller, so ADR 0028's "the caller's error propagates
   unchanged" holds.

3. **It carries everything the text had to shorten or leave out.** The `HTTP::Response` (status,
   every header, the untruncated body, bounded only by `response_max_bytes`), `status`, the
   provider's `code` / `type` / `param` / `provider_message` / `metadata`, `request_id`,
   `should_retry`, the `RateLimit` the engine recorded from the failed response before the
   error, `engine_class` (a class name, so a kept error does not keep the engine alive) and
   `model`. `message` keeps its 500-character cut; `body` is never cut.

4. **The stored response is a sanitized copy.** Its request, and the request of every earlier
   response of a redirect chain, is reduced to method + URL, without userinfo and without
   credential query parameters (Gemini's `?key=` and its kin); no headers, no content. The
   model is read from the request body before the request is dropped. The caller's own
   response object is not touched.

5. **The provider's error is read by one reader, per wire family, not by a new wire tag.**
   `read_provider_error` takes the decoded body (or the error object alone, or a bare string)
   and reads the code from where each family puts it: OpenAI and its compatibles `error.code`,
   Anthropic `error.type` and `error.details.error_code`, Gemini `error.status` (its
   `error.code` is only the HTTP number), Mistral the top-level four-digit `code`, OpenRouter
   `error.code` plus `error.metadata`, Ollama native a bare `error` string.

6. **Two hints on top: `kind` and `is_retryable`, decided separately.** `kind` is one of ten
   values: `rate_limit`, `quota`, `overloaded`, `auth`, `not_found`, `context_exceeded`,
   `no_vision`, `content_filter`, `transport`, `unknown`; `unknown` whenever no rule is sure.
   `transport` is never derived; the builder of an error without an HTTP answer passes it.
   `is_retryable` has its own rule list: the provider's own advice first (Anthropic
   `x-should-retry`), then a kind that cannot succeed as sent (a used-up quota, a prompt over
   the window, no vision, auth, not found, a content filter), then provider codes, then the
   HTTP status; nothing matching means not retryable. Core does not retry and does not back
   off; callers do, from `is_retryable` and `retry_after`.

7. **The request id and `x-should-retry` live on the error, not on `Langertha::RateLimit`.**

8. **The classification rules are plain data.** `default_rules` returns two ordered lists
   (`kind`, `retryable`), first match wins; a rule matches on strings and numbers only, no code
   references. `compile_rules` validates the structure (unknown keys, an unknown kind, a pattern
   that does not compile all croak, naming the rule) and compiles it once per class;
   `classification_rules` is the override point. Order within the `kind` list: provider codes
   first, prose second, the HTTP status last. Prose is matched only against the provider's
   own message field, never the raw body, word-anchored, and the context / vision prose only on
   the client-error statuses the providers answer with (plus one llama.cpp `500` wording).

## Rationale

- **Why an object at all.** A caller that needs to decide (retry, shrink the prompt, drop the
  image, stop and tell the user) needs the provider's code and the status, not a sentence to
  parse. The siblings each reimplemented the parsing, and the 500-character cut and the
  sync-only `local` made the body unreliable to get at. Since all provider failure text already
  came from one choke point, the object could be introduced there without touching the ~245
  caller-usage croaks.
- **Why byte-identical text.** The maintainer made "error information stays maximally
  available" the condition, and 0.600 may break compatibility only behind a one-version
  deprecation warning; ~236 assertions and holmgang's regexes read the text. An object that
  stringifies to the same bytes, location included, keeps every `=~`, `eq`, `print` and
  re-throw working; a caller opts into the structure by checking `isa`. Computing the
  location the way `croak` or `die` did at that site (rather than one
  convention for all) is what makes the bytes match.
- **Why the whole response, unshortened.** holmgang must still be able to look at the failure
  itself, including what Langertha does not classify. The full body and every header are the
  raw material for any later rule; a curated subset would drop exactly the field the next
  provider adds.
- **Why sanitize.** The first review showed `Data::Dumper($@)` printing the API key and the
  whole prompt, because `HTTP::Response->request` holds both. An exception travels further
  than a response: into logs, dumps, failed Futures, collected error lists, traces. Method and
  URL are enough to say which call failed; ADR 0036 already strips the same credentials from a
  redirect chain on the wire. Copying rather than editing the response leaves the caller's own
  objects as they were.
- **Why one reader and not a per-engine wire tag** (the implementer's choice, kept
  through the first review). The families put their code in fields that do not collide: no body is both
  Anthropic-shaped and Gemini-shaped, so one reader can try each place and be right. A
  `tool_wire_format`-style tag would add a builder to every engine for no gain. A wire tag
  becomes necessary when two families put *different* meanings in the *same* field (for
  example one provider's `error.status` holding free text the reader would take for a Gemini
  code), or when a gateway relays a nested upstream error that the reader cannot tell from
  its own.
- **Why `quota` apart from `rate_limit`, and `is_retryable` apart from `kind`.** A billing or
  spend-cap `429` (OpenAI `insufficient_quota`, Anthropic `enforced_spend_limit_reached`)
  keeps failing until someone pays; retrying it as a rate limit loops forever. Keeping the two
  questions separate also gives `unknown` a clear retry answer (from status or provider
  advice) without pretending to know the kind.
- **Why not on `RateLimit`.** ADR 0022 makes `RateLimit` the record of the provider's
  rate-limit facts for the latest response. A request id and a retry recommendation are facts
  about this failure, not about the limit.
- **Why data rules.** Provider wording moves faster than releases. As plain ordered data the
  rules can be loaded from user configuration (k446) without a release, merged ahead of the
  built-in ones, and validated before use. Codes before prose before status puts the most
  reliable signal first. *(The configuration half was dropped on 2026-12-10: see the k460
  Update. The rules stay data inside code, and a subclass changes them; an engine is told to
throw the subclass through `error_class`, see the Update (k466).)*
- **Why prose is fenced in.** A body can echo the user's input; matching prose against it
  would classify a prompt that mentions "maximum context length" as `context_exceeded`.
  Restricting prose to the provider's message field, anchoring it on words and gating it on
  the client-error statuses narrows that. **The residual risk is accepted**: a provider that
  quotes user text inside its own message, on a 400, can still trigger a wrong `kind`. `kind`
  is a hint, and the code, status and body remain on the object.

### What is not machine-readable

All provider facts are documentation-derived (llm-advisor, 2026-12-09), not live-verified.

- `no_vision` has no machine-readable signal on any provider; it is a prose guess on llama.cpp
  and vLLM only. OpenAI's `invalid_image*` codes mean a bad image, not a model without vision,
  and classify as `unknown`.
- `context_exceeded` is machine-readable only on OpenAI (`context_length_exceeded`), Mistral
  (`3059`) and llama.cpp (`exceed_context_size_error`); elsewhere it is prose (Anthropic,
  Gemini, vLLM, SGLang). Ollama truncates silently and never signals it.
- Uncovered 403s, most 400s of Groq, Cerebras, DeepSeek, xAI, LM Studio and Perplexity, and
  OpenAI Chat SSE errors stay `unknown`.

### Alternatives considered

- **Keep strings and add a parallel `last_error` accessor on the engine.** Rejected: engine
  state is shared across concurrent `_f` calls, so the accessor would describe whichever call
  failed last, and the information would not travel with the exception into a Future or a
  plugin hook.
- **One exception class per kind** (`Langertha::Error::Quota`, …). Rejected: `kind` is a
  hint that can be `unknown` and that user rules can change; a class is a fixed identity. One
  class with a `kind` attribute keeps "unknown" honest and leaves subclassing to the siblings,
  for their own needs.
- **Classification in holmgang only.** Rejected: raider, knarr and skeid need the same
  answers, and only core knows which wire family a body came from; each sibling would
  reimplement the reader.

## Consequences

- `ref $@` is now `Langertha::Error` for provider failures. Code that tested `ref $@` to tell
  a Langertha failure from a foreign exception object must check `isa('Langertha::Error')`.
- `Plugin::OTel` keeps the `error.type` it had: a `Langertha::Error` is not reported under its
  class name but as the provider code, the status or `_OTHER`, as before (ADR 0041).
- `$Langertha::Role::HTTP::error_body_max_length` still cuts `message` and still works only on
  the sync path; callers that want the body read `body`.
- Rule changes are data changes: a new provider code or wording is a rule, not code. Because
  compiled rules are cached per class, a rule source loaded at runtime (k446) has to be in
  place before the first error of that class, or clear the cache. *(No runtime rule source
  remains after the k460 Update; `clear_rule_cache` is still there for a subclass that
  changes its rules.)*
- Pinned in `t/92_error_object.t`, `t/44_error_object_choke_points.t`,
  `t/44_error_provider_families.t` and `t/44_error_no_secrets.t`; the choke-point strings were
  checked byte-identical before and after.

## Future work

- **k454 (phase 2, required before 0.600) — done, see the Update (k454) below.** As planned
  at phase 1: transport failures (connect, timeout, stall, `connect_address`, the sync LWP
  synthetic 500) as `kind` `transport` without a response; the mid-stream failure of
  `chat_stream_realtime_f`, which at phase 1 reached the caller wrapped in a
  `Future::Exception` so `isa('Langertha::Error')` was false; the remaining provider-reported
  croaks inside a 200 body (embedding / image "no vector / no image (error: …)", AKI "API
  error").
- **k446:** the rule lists move into the engine configuration (ADR 0029's manifest vocabulary,
  extended by ordered rule lists; user rules before the built-in ones). That card owns the ADR
  amending 0029. **— dropped by the maintainer on 2026-12-10, see the Update (k460) below and
  ADR 0043.**

## Update (k454 — every `_f` failure is the error object alone; transport and in-body failures are covered)

Phase 1 left three paths outside the object: a request that got no HTTP answer, an error that
arrives in the middle of a stream, and a `200` that is no usable answer. Phase 2 closes them,
with one interface change that phase 1 had not foreseen.

1. **Every engine `_f` method fails its Future with the `Langertha::Error` alone.** Not
   `($error, $category, @details)`: `->get`, `await` and `->failure` hand over the object
   itself, never a `Future::Exception` around it. This holds for chat, streaming (the
   mid-stream failure of `chat_stream_realtime_f` included), the tool loops, embedding,
   transcription, image generation, the model probe and `Langertha::Chat`.
2. **The category moves onto the object.** The Net::Async::HTTP failure category (`timeout`,
   `stall_timeout`, `connect`, `connect_address`, `http`, …) that used to be the second failure
   value is the new `Langertha::Error->category` attribute; an error inside an open stream
   carries `http`. The sync backend (ADR 0027) is to set the same names where LWP's internal
   response says unambiguously which failure it was; otherwise `category` is `undef`.
3. **The `http => $response, $request` failure details are dropped.** The request held the API
   key and the whole prompt, which phase 1 removed from the error (Decision 4); passing it on
   beside the error would undo that. The sanitized response is on the error.
4. **`async_request_f` keeps its contract.** The public raw transport hook (ADR 0028) still fails
   with the raw text plus the category; it is not an engine call and builds no error.
5. **Transport failures are kind `transport` on both backends.** Refused connection, DNS, TLS,
   timeout, stall, a connection dropped in the middle of the body and a `connect_address`
   refusal (ADR 0037) give an error with `status` `undef` and no response, provider code or
   rate limit (the engine's `RateLimit` is from an earlier answer). LWP's synthetic `500`
   (`Client-Warning: Internal response`, no `Client-Peer`) is such a failure and no longer reads
   as a provider `500`. `is_retryable` is decided from the cause: a timeout, a stall, a refused
   or reset or dropped connection and a temporary DNS failure are retryable; a TLS failure, a
   `connect_address` refusal, a name that does not resolve, a body that cannot be read and
   anything unrecognised are not.
6. **Refusals Langertha makes about an answer it did get are kind `transport`, not
   retryable.** A redirect `Langertha::HTTP::Redirect` refuses to follow (ADR 0036) keeps the
   3xx status and response it got. A body refused over `response_max_bytes` or by the bounded
   decoder is `transport` as well; that is the implementer's choice, and `unknown` would be
   equally defensible (the server did answer; Langertha declined to read it). Both are not
   retryable: the same request meets the same policy or the same size again.
7. **A `200` that is no usable answer throws the object.** A body that is not JSON, no
   `choices` / `candidates`, no vector, no image, AKI's "API error", the model probe, and the
   `CachedContent` and `CallResult` paths. A provider error inside such a body is read by the
   one reader of Decision 5.
8. **Left plain on purpose.** The `/metrics` scrape (`Role::Runtime::MetricsPoll`, ADR 0014):
   monitoring, not a provider call, and not part of a chat's failure path. Langfuse delivery,
   the `Content::Image` fetch of an image URL, the caller's own exception (a `chunk_callback`
   that dies comes back as it is) and the ~245 caller-usage croaks.
9. **Error texts stay byte-identical.** Before/after captures differ only in line numbers that
   moved with the statements. The await sites rethrow, so a croak's `at FILE line N.` still
   names the line the caller awaits on.

### Why the object alone, and not the category in the failure list

Future (0.52, `Future/PP.pm`) makes the two impossible together. `->get` and `await` (which
calls `get`) rethrow a failure of more than one element as a new `Future::Exception` built
from the whole list; only a single-element failure is rethrown as it is. And `Future->fail`
unpacks only an object whose class is exactly `Future::Exception`. So "the caller catches the
object via `->get` / `await`" and "the category is the second failure value" cannot both hold.
Phase 1 had the second, and the first is what the object exists for: a caller who has to
reach through `Future::Exception->message` to find it does not have it. The category is a fact
about the failure, so it belongs on the failure's record, like the request id (Decision 7).

Rejected: a Future subclass that overrides `result` / `AWAIT_GET` to rethrow the first element
while keeping the list, wrapped around every public `_f` method. The reviewer rejected it as
too costly and fragile: Future::AsyncAwait builds the Future an `async sub` returns from the
awaited one, so every async boundary would need the subclass again, and the category would
still be lost as soon as a caller awaits inside an `async sub` of its own.

### Consequences

- **A break for callers that read `($err, $category, @details) = $f->failure`.** They read
  `$err->category` for a `Langertha::Error`. langertha-knarr does (its timeout-to-504
  mapping; knarr board card k95; coupled release with core 0.600). langertha-raider and
  langertha-holmgang read only the first element and are not affected.
- This narrows ADR 0028's k407 rule for `plugin_llm_call_failed`: the caller's error still
  propagates unchanged and is the same object the hook sees, but the failed Future no longer
  carries a category and details beside it.
- `ref $@` and `isa('Langertha::Error')` now hold on the `_f` paths as on the sync ones;
  Decision 3's "the `HTTP::Response`" is absent for kind `transport` without an answer.
- **Known, recorded, not fixed:** LWP does not notice a body shorter than its
  `Content-Length`. On the sync backend a truncated body gives "not valid JSON", and a
  truncated stream resolves as a success. This predates k454.
- Pinned in `t/44_error_transport.t`, `t/44_error_stream_failure.t`, `t/44_error_in_body.t`
  and the extended `t/44_error_no_secrets.t`.

## Update (k460 — methods work on `$@` itself; the GPU rule is gated to server failures; the rules stay code)

Landed in `a332a21`, 2026-12-10, before any release.

1. **Every method can be called on `$@` itself.** Before this change,
   `$@->kind eq 'rate_limit' && $@->is_retryable` broke. On a fresh error, `$@->kind` even died
   with `Can't use string ("") as a HASH ref`. The mechanism: Moose's inlined readers work on
   `$_[0]` without copying it, so in `$@->kind` the invocant *is* `$@` for the whole lazy build.
   Any `eval` under the builder (the JSON decode behind `_provider`, the `qr//` compile of
   `compile_rules` on a cold cache, `_request_model`) resets `$@`, and the reader's final store
   then writes into an empty string. The fix localizes `$@` in two places:
   - **in the lazy builders** `_build_kind`, `_build_is_retryable` and `_build__provider`.
     They run hooks a subclass may override (`classification_rules`, `default_rules`,
     `read_provider_error`), so the builder protects itself and does not rely on the hooks.
     An exception a hook throws still reaches the caller, because `die` sets `$@` after the
     scope is left (perl 5.14 and later);
   - **around each internal `eval`**: `_request_model`, `_decoded_body`, and the pattern
     compile in `compile_rules`; also `RateLimit::_parse_retry_after` around
     `HTTP::Date::str2time`, which evals internally, so `$@->rate_limit->retry_after` keeps
     `$@`. Building an error while `$@` holds a caught failure also leaves that `$@` alone.

   The SYNOPSIS form `say $@->kind` is correct again. Pinned by `t/92_error_dollar_at.t`:
   every public method and overload is called on `$@` once and twice per expression, from a
   cold rule cache, for errors from `eval`/`die`, `simple_chat` and `simple_chat_f->get`. A
   meta-introspection guard fails on any public method the test does not cover.

2. **The GPU prose rule fires only on a server failure.** The rule (`cuda`, `out of memory`,
   `device lost`, `hipError`, `rocm error`; not retryable; from langertha-holmgang) used to
   match on any status. The maintainer gated it to status 500, 502, 503 and 504, because on
   other statuses the same words mean something else. The rule's `status` list is
   `[200, 500, 502, 503, 504]`. The `200` is the implementer's reading, kept through review:
   a GPU failure reported inside a `200` body or an open stream, without a three-digit
   provider code, is a server failure too.

   The status the rule matches on is the private `_rule_status`:
   - `classification_status` is `status`, unless that is `200` or `undef`; then the provider's
     own three-digit code counts (OpenRouter's `error.code`, Gemini's numeric `error.code`,
     llama.cpp / vLLM). Without one, it is `200` inside a body and stays `undef` inside a
     stream;
   - `_rule_status` reports `200` where `classification_status` is `undef` for an error whose
     `what` is `stream`. Otherwise it equals `classification_status`. `classification_status`
     itself is unchanged and still `undef` in that case (pinned by
     `t/44_error_provider_families.t`);
   - a transport error (`status` `undef`, not a stream) is never matched.

   So a `429` with "out of memory" stays `rate_limit` and retryable. A `400` with "CUDA"
   follows the status rules. A stream that fails with a provider code of `503` matches. Pinned
   by `t/44_error_gpu_status_gate.t`.

3. **Classification rules are code only; a subclass is how you change them.** ADR 0043 gives
   the engine configuration no `errors` section (the maintainer's answers Q45b and Q48), and
   phase 6 of k446 (per-engine error rules) is dropped. The rules stay the plain data of
   `default_rules`, compiled once per class. To classify differently, subclass
   `Langertha::Error` and override `classification_rules` or `default_rules`; the engine picks
   the class through `_error_class` (Decision 1). *(That hook was private and undocumented, so
   there was no public way yet; see the Update (k466) below.)* The POD of `default_rules` says that the
   configuration file has no section for them. This withdraws the configuration half of
   Decision 8's rationale and the k446 Future-work bullet. The rules are still data, so the
   matching stays validated and free of code references, but they ship with a release.

## Update (k466 — `error_class` is the public way to make an engine throw a subclass)

2026-12-10, landed in `d58e548`, before any release.

The k460 Update made "subclass `Langertha::Error`" the only way to change the classification,
and `Config::Engine` told users so when it refused an `errors` section. But the only way to
make an engine throw that subclass was the private, undocumented, untested `_error_class`
hook of Decision 1. The advice had no public mechanism behind it. Found while writing
`Langertha::Manual::Errors` (k459).

1. **`error_class` is a public constructor argument on `Role::HTTP`.** A `Str`, default
   `Langertha::Error`. `_error_class` stays the one internal accessor that every builder calls
   (the HTTP non-2xx, transport, in-body, stream and parse paths, and the model probe in
   `Role::Capabilities`); it now returns the attribute. An engine subclass that overrides
   `_error_class`, as before the attribute existed, still wins. *Why:* every builder already
   went through `_error_class`, so the attribute only had to feed that one method. No call
   site changed. Keeping the override working costs nothing. A sibling search found no caller
   of `_error_class` in raider, holmgang, knarr or skeid, so the compatibility is a precaution
   (the implementer's finding, k466 card).

2. **Constructor only, and the class must already be loaded.** No engine-file key and no
   environment variable (ADR 0043: no `errors` section, and the ENV layer reads only named
   parameters such as `MODEL`, `URL`, `API_KEY`). A class name is refused unless the class is
   loaded. The check looks up the symbol table without creating it, so nothing is ever loaded
   by name. *Why:* a configuration file must never choose code, and a class name that gets
   loaded is code chosen by whoever wrote the name. A constructor argument is not always the
   caller's own literal either. The siblings forward configuration-derived hashes into engine
   constructors (raider's engine args, holmgang's `--option`). With "loaded only", the worst
   such a hash can do is pick another `Langertha::Error` subclass the program has already
   loaded. It cannot pull in a module.

3. **Checked at construction, rules included.** When `error_class` is passed (the default is
   not checked), the trigger refuses, each with its own message and croaking at the line that
   called `new` (`Langertha::Config->croak_at_caller`): a value that is not a class name, a
   class that is not loaded, a class that is not a `Langertha::Error` subclass, and a class
   whose rules do not compile. The rules are compiled by `_compiled_rules` on the **class**,
   once per class, and the result is cached for every later error. *Why:* a broken rule should
   stop the constructor, with the rule's own error, rather than surface at the first failed
   call, possibly in production, inside a Future. The consequence is a contract on subclasses:
   `classification_rules` and `default_rules` run without an error instance, so they cannot
   depend on one error's data. That was already true of the per-class cache of Decision 8; it
   is now enforced at construction. *(That this only states an existing constraint is my
   inference from the cache.)*

4. **It follows the engine.** Clones (`clone_object`, which the per-request model probe uses),
   config-only engines (`Langertha->engine('Base','OwnName',…)`), engines with roles applied
   at runtime, and the engines an engine builds from itself: `OpenAI->whisper`,
   `Ollama->openai`, `LMStudio->openai` / `->anthropic`, `AKI->openai` / `->anthropic`. An
   explicit `error_class` passed to such a builder wins. `t/92_error_class.t` finds every
   literal `Langertha::Engine::X->new(` inside a sub of `lib/Langertha/Engine/*.pm` (POD
   stripped), asserts that the list equals its cases, and checks that each carries the
   attribute. *Why:* a derived engine that drops the attribute would quietly throw the base
   class. The review found exactly that on `AKI->anthropic`. Finding the builders by
   enumeration means a new one fails the test instead of being forgotten.

5. **Unchanged.**
   - A failure without an HTTP answer is still kind `transport`, with `is_retryable` decided
     from its cause (k454 Update 5). The subclass is thrown there too, but its rules are not
     asked.
   - The text stays byte-identical (Decision 2). A subclass changes `kind` and `is_retryable`,
     not the string, unless it overrides `as_string` itself.
   - What stays plain stays plain (k454 Update 8): the `/metrics` scrape, Langfuse delivery,
     the `Content::Image` fetch, the caller's own exception and the caller-usage croaks.
     `error_class` does not reach them.
   - There is still no configuration path for the rules (k460 Update 3). The `Config::Engine`
     refusal of an `errors` section now names `error_class` as the way.

Pinned by `t/92_error_class.t`: the subclass is thrown, with the base class's text, on every
failure path and on both transports, through `Langertha::Chat`, `Langertha::Embedder`, the
failure hook and the OTel span. The refusals, their messages and their caller location are
tested, and so are the `_error_class` override and the derived engines. `t/97_config_engine.t`
pins the refusal message.

## Update (k455 — a body shorter than its `Content-Length` fails as `transport` on the sync backend too)

The k454 Update recorded as known and not fixed that LWP does not notice a body shorter than
its `Content-Length`. That is now fixed for the `_f` methods on the sync backend
(`Request::SyncHTTP`, ADR 0027):

1. **Plain and streaming.** When a response that came off the network (it carries LWP's
   `Client-Peer`) has fewer body bytes than its `Content-Length` says, the request fails with
   `Connection closed while awaiting body`, the text `Net::Async::HTTP` uses, plus the byte
   count. It is kind `transport`, category `http`, no status, retryable, as on
   `Net::Async::HTTP`. A cut-off answer no longer reads as "not valid JSON", and a cut-off
   stream sends no `undef` end signal, so it no longer resolves as complete.
2. **The headers still count.** On the streaming path the response's headers are handed on
   before the failure, so the rate limit of a cut-off answer is recorded as on
   `Net::Async::HTTP` (ADR 0022, "recorded before the croak").
3. **Not compared:** a chunked body (its framing counts, not `Content-Length`), answers that
   carry no body (`HEAD`, 1xx, 204, 304), a body LWP already marked (`X-Died` /
   `Client-Aborted`, which `Content::Image` reads for its size guard), and a response that did
   not come off the network (an injected client or a replayed response without `Client-Peer`).
   gzip is not exempt: LWP keeps the body encoded, so `Content-Length` matches the bytes.
4. **Still open (k502):** the plain synchronous methods (`simple_chat` and the others calling
   `user_agent->request` directly) and a cut-off chunked body on a plain `_f` request.

Pinned in `t/44_error_transport.t` (both backends, plain and streaming parity) and
`t/45_sync_http_real_lwp.t` (SyncHTTP against real LWP).
