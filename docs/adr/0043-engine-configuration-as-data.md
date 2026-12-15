# ADR 0043 — Engine configuration as data: a per-class YAML layered over the built-in tables, merged at the consuming seams, with explicit merge operators

- Status: accepted
- Date: 2026-12-10
- Tags: config, capabilities, model-scoped, reasoning, manifest, errors, security, public-api
- Cross-links: ADR 0002, ADR 0006, ADR 0024, ADR 0025, ADR 0032, ADR 0033, ADR 0039, ADR 0041, ADR 0042
- Amends: ADR 0029 (sibling config schema reuses the v1 vocabulary; `verification` per model under `extensions.langertha`), ADR 0019 (user rules join layer 3), ADR 0023 (per-engine profile overlay over the process-global registry), ADR 0032 (hand configuration above learned facts, phases 8–9 Update)
- karr: k446 (error rules from k389 / k454; follow-ups k464, k467)

## Context

Much of what an engine knows about its provider has little to do with code, but it is compiled
into code anyway:

- about 90 model-scoped capability rules in 23 engines (`model_capability_corrections`, ADR
  0019, an ordered list where the later match wins);
- about 43 `Reasoning::Profile` rows (ADR 0023, one ordered table where the first match wins,
  process-global, resolved by `Profile->for_model`);
- default models (`default_*`, about six call sites), static model lists (`static_models`),
  response-size rules;
- the error-classification patterns of ADR 0042 (`default_rules`, first match wins, compiled
  once per error class).

Every provider change (a new model id, a renamed family, a new error code) therefore needs a
release, and the siblings' coupled releases with it. About half of the open board cards on
2026-12-09 were such drift. The maintainer's goal: a user can update this knowledge without a
release.

Facts from the code that shaped the decision (wire-worker groundwork, 2026-12-10):

- There is no `Langertha->engine` constructor yet (`resolve_engine_class` + `new_engine`).
- `Langertha::Manifest` validation (ADR 0029) rejects field names containing `key`, `env`,
  `path`, `file` or `class`.
- `api_key_env` strips only the `Langertha::Engine::` prefix; it is wrong for a
  `LangerthaX::Engine::*` class.
- 36 `_build_api_key` builders hard-code their base engine's ENV variable.
- The OTLP `provider_name` (ADR 0041) walks the class ancestry; a new engine built on a base
  would report the base.
- Engines override the table subs (`model_capability_corrections` and kin).
- Gemini's layer-2 `around engine_capabilities` runs after layer 3.
- There is no context-window table, and `Pricing` (ADR 0031) is not attached to engines.

## Decision

1. **A YAML file describes an engine class, never an instance.** It carries no secrets; a key
   in it is rejected, as ADR 0029 rejects one in a manifest. Keys come from ENV or the
   constructor.

2. **Five layers, the later one wins:** built-in tables in code < generated file < hand file <
   ENV < constructor.

3. **Where files are found.**
   - Hand file `${XDG_CONFIG_HOME:-~/.config}/langertha/engines/<name>.yaml`, generated file
     `${XDG_CONFIG_HOME:-~/.config}/langertha/generated/<name>.yaml`; `<name>` is the engine
     name lower-cased.
   - An explicit path comes from the constructor or `LANGERTHA_ENGINE_<NAME>_CONFIG`.
   - Nothing is ever read from the current directory.
   - A file that is group- or world-writable, or owned by another user, is refused.

4. **ENV schema `LANGERTHA_ENGINE_<NAME>_<PARAMETER>`**, `NAME` = the last segment of the class
   name, upper-cased (`LangerthaX::Engine::CustomXXXX` → `CUSTOMXXXX`). ENV names a file plus a
   few scalars. The existing `LANGERTHA_<NAME>_API_KEY` stays valid; the new name wins, and a
   carp fires when both are set and differ.

5. **Key isolation when the URL moves.** A configuration may change `url`. Then only
   `LANGERTHA_ENGINE_<NAME>_API_KEY` or a constructor key applies, never the base engine's
   variable.
   *Extended by the phase 7 Update: a URL from a file counts as moved too, and a config-only
   engine never reads a variable of its base, whatever its URL.*

6. **Merge operators, per key, between one layer and the merged layers below it.**
   - A bare key (`models:`) replaces the whole value below.
   - `+key` adds to it.
   - `-key` removes entries: by name, or a rule by its `match` string.
   - `+key` and `-key` may stand together in one file: remove first, then add.
   - A bare key together with `+` or `-` of the same name is rejected.
   - No special case for rule lists: a bare `capabilities:` replaces every built-in rule of
     the engine.
   - The POD shows `+key` as the normal case. `config show` prints the merged result. The
     validator tells the list item `- models` apart from the key `-models` with a clear
     message.

7. **Rules.**
   - A rule list is ordered; an entry is `- match: <pattern>` plus its values.
   - A pattern is an exact id or `/re/`; `i` is the only flag.
   - User rules take precedence in both table kinds. In the later-wins tables (capability
     corrections, response size) they are appended: built-in, generated, hand. In the
     first-wins tables (reasoning profiles, error rules) they are prepended: hand, generated,
     built-in.
   - *Changed the same day, see the 2026-12-10 Update: response sizes are a map
     (`defaults.response_size`), not a rule list, and there are no error rules in a
     configuration file.*

8. **Own schema, shared vocabulary.** The engine part reuses ADR 0029's vocabulary and checks
   (`dialect`, `endpoints`, `auth`, `models`). The configuration is still its own strict
   schema with its own closed key set, not a manifest document.
   *As built (phase 7 Update): the `engine` section has the keys `dialect`, `base_url` and
   `auth`; it reuses the manifest's dialect vocabulary and URL check. There is no `endpoints`
   key.*

9. **Merging happens at the consuming seams, not by overriding the table subs.** The overlay
   applies where each table is read: the capability corrections, `Profile->for_model`, the
   response-size rules, the `default_*` call sites, `static_models` and the error rules.
   *Corrected by the phase 5 Update: the profile seam is the engine-side
   `reasoning_profile_for($model)`; `Profile->for_model` is unchanged and stays the built-in
   registry. The error rules are not configured at all (2026-12-10 Update).*

10. **Reasoning profiles from a configuration apply to that engine only** and fall through to
    the built-in registry. Profile objects stay refaddr-stable: the same id resolves to the
    same object.

11. **Config-only engines.** `Langertha->engine('Base', 'OwnName', %args)` builds a named,
    generated class from a base class plus a named configuration, with no `.pm` file.
    `OwnName` drives the ENV prefix, the file name, the manifest `provider_id` and the OTel
    provider name. Engines with logic of their own stay classes; configuration only overlays
    their data.
    *Landed in phase 7; the class is `Langertha::Engine::Configured::<OwnName>`, and the
    provider name is the file's `provider_name`, else the own name (phase 7 Update).*

12. **The update script `langertha config update <engine>`.**
    - It runs only on explicit call.
    - It writes the generated file only: never the hand file, never a secret.
    - Probe facts keep ADR 0032's semantics.

13. **Langertha ships no prices and no context windows**, only the format for them.

14. **What stays code.**
    - The exclusion coderefs (ADR 0024: Groq, Cerebras, SGLang).
    - Predicates such as `_is_hermes_model` (ADR 0033).
    - The `Reasoning::Profile` helper subs.
    - Gemini's layer-2 capability branches move into layer-3 rows before capability rules
      become configurable. Otherwise they run after the user's rules and shadow them.
      *Done in phase 4, together with Groq's no-model guard (phase 4 Update).*

15. **Verification is visible.** An engine without live verification (TSystems, Replicate,
    the NousResearch `hermes` wire) gets:
    - the class method `verification_level`: `live`, `documentation-derived` or `unverified`;
    - a POD section;
    - an entry under the manifest's `extensions`.

    It is not a new v1 field.

16. **Safety settings are part of the decision.**
    - YAML::PP's safe settings are set explicitly: cyclic references fatal, duplicate keys
      rejected.
    - Pattern length is capped.
    - `use re 'eval'` is never enabled.

### Delivery

```
0  this ADR
1  config classes, inert
2  api_key_env fix + the configuration role
3  default models and static model lists from file and ENV   (first user-visible effect)
4  capability and response-size rules                         (Gemini rows moved first)
5  profile overlay, with like:
6  error rules per engine                                      (after k454)
7  Langertha->engine, key isolation, OTel provider name
8  langertha config update
9  POD and verification markers
```

Phases 1–3 land first. The schema is closed from phase 1. Sections that belong to a later phase
(capabilities, response size, profiles, error rules, config-only engines) are parsed and
validated, but have no effect until their phase lands.

*State on 2026-12-10: phases 1–5 and 7 landed, phase 6 dropped, phases 8–9 open (see the
Updates below).*

## Rationale

- **Why data at all.** Model ids, families, allowlists and error wording change faster than
  releases. Half of the open board was drift of this kind. A user who meets a new model
  should not have to wait for, or pin, a release.
- **Why a class, not an instance, and why no secrets.** A file shared, copied or generated
  for an engine must be safe to show. Keys already have their home (ENV, constructor), and
  ADR 0029 draws the same line for manifests.
- **Why never the current directory, and the ownership check.** A configuration can change
  `url`, and so where the key is sent. A file in a foreign checkout, or one another user can
  write, would redirect the key without the owner doing anything.
- **Why key isolation.** The 36 hard-coded `_build_api_key` builders mean that an engine
  extending `OpenAI` with its own URL would otherwise send the OpenAI key to its own host.
- **Why explicit operators instead of implicit per-key merging** (the maintainer's idea, chosen
  over plain per-key merging). The file then says what happens. Whether `models:` adds to
  the built-in list or replaces it is visible in the key, not hidden in a per-key merge rule
  that a reader has to look up. Treating rule lists the same keeps one rule for every key.
- **Why user rules take precedence.** The user is correcting a built-in table that is
  documentation-derived and dated. The append/prepend split only follows each table's
  existing match direction (ADR 0019 later-wins, ADR 0023 / 0042 first-wins). It does not
  change either.
- **Why a closed `match` syntax.** Exact id or `/re/` covers every row in today's tables
  (inference from the tables' shape). Allowing only the `i` flag, a length cap and no
  `re 'eval'` keep a configuration from running code or blowing up the regex engine.
- **Why own schema, not the manifest.** Manifest validation forbids exactly the field names a
  local configuration needs (`*_key`, `*_env`, `*_path`, `*_file`, `*_class`). A manifest is
  also a remote document read under ADR 0007's trust rules. A configuration is a local file
  its owner wrote (the threat-model difference is my inference; the field-name clash is the
  groundwork's fact).
- **Why merge at the seams.** Engines override the table subs. A role composed on
  `Engine::Remote` cannot wrap a subclass's override. Each table has exactly one reader
  (`_apply_model_capability_corrections`, `for_model`, the response-size reader, the error
  rule compiler), and merging there reaches every engine. (As built, the profile seam is an
  engine method and the error rules stay code; see the Updates.)
- **Why per-engine profiles.** Today's registry is process-global. A profile added for one
  gateway must not reclassify the same id on another engine. Falling through keeps the
  built-in knowledge for every id the configuration does not name. Refaddr stability: the
  tests compare resolved profiles by identity (for example `t/48_reasoning_profile_moonshot.t`).
  That callers rely on it too is my inference.
- **Why `OwnName` names everything.** A gateway names itself (ADR 0041). A config-only engine
  that reported its base would send traces, manifests and ENV lookups to the wrong provider.
- **Why no prices and no context windows.** Prices are not attached to engines and change
  more often than anything else. Context windows have no table in core. Shipping either
  would add a fresh drift source (inference from the card's goal, not a stated reason).
- **Why some things stay code.** Exclusions are coderefs over request facts. `_is_hermes_model`
  decides a wire format, not a flag. Neither is a lookup table, and making them data would
  mean inventing an expression language.
- **Why `extensions` and not a v1 field.** ADR 0029's structure is closed, so a strict v1
  client rejects a document with an unknown top-level or model field. `extensions` is the
  inert place v1 already allows.

### Alternatives considered

- **Keep the tables in code and release faster.** Rejected by the goal: a user still waits on
  a release. Every release also drags the siblings' coupled releases, and a user on a pinned
  version gets nothing (inference).
- **A separate data distribution on CPAN.** Still a release per change, only a smaller one. It
  adds version skew between a data row and the code that understands its keys, and it gives
  the user no place for their own config-only engines (inference).
- **Extend Manifest v1 itself (schema v2).** The manifest is a cross-distribution public
  contract for published remote documents. Local-only fields and rule lists would force a
  version bump that strict v1 clients reject, for data no remote reader needs (partly the
  card's `extensions` reasoning, partly inference).
- **Runtime fetch of a hosted catalogue** (as opencode does with models.dev, or LiteLLM's
  price JSON). Rejected for now, by inference:
  - Network I/O at engine construction, and a third party deciding data that can move
    `url`, and with it the key.
  - Non-reproducible runs.
  - Prices shipped implicitly, against Decision 13.
  - The explicit `langertha config update` is the owner-triggered form of the same idea.

## Consequences

- **ADR 0029.** The manifest schema is unchanged. The configuration is a sibling schema that
  reuses its vocabulary. The Builder writes a `verification_level` entry into `extensions`;
  until now `extensions` was data core only carried. The manifest `provider_id` of a
  config-only engine is its `OwnName`. *As built: the file's `provider_name`, else the own
  name lower-cased (phase 7 Update; ADR 0029 k446 Update).*
- **ADR 0019.** Layer 3 is no longer only the engine's `model_capability_corrections`: user
  rules join it at the consuming seam and win. A bare `capabilities:` removes the built-in
  rows. Gemini's layer-2 model branches become layer-3 rows.
- **ADR 0023.** `for_model` stays the single resolver, but with an engine-scoped overlay ahead
  of the process-global registry. *As built (phase 5 Update): the overlay is a second,
  engine-scoped resolver, `reasoning_profile_for`, in front of an unchanged `for_model`.*
- **ADR 0002.** The layer order is unchanged; its data source widens.
- **ADR 0032.** A probe stays explicit. A user rule is layer-3 data, so for a model the probe
  reported, the learned layer still overrides it. Whether probe facts written to the
  generated file count as layer-3 rows (a hand rule overrides them) or as learned facts (they
  override a hand rule) is open; the card says only "probe facts keep ADR 0032 semantics".
- **ADR 0041.** The provider name of a config-only engine is `OwnName`, not the ancestor's.
  *As built: the file's `provider_name`, else the own name lower-cased, read in front of the
  provider table (phase 7 Update; ADR 0041 k446 Update).*
- **ADR 0042.** Error rules become per-engine data. The per-class compile cache needs the
  configured rules in place before the first error, or a way to clear it. *Withdrawn on
  2026-12-10: classification stays code (2026-12-10 Update; ADR 0042 k460 Update).*
- **ENV and file names collide by last class segment.** `Langertha::Engine::OpenAI` and a
  `LangerthaX::Engine::OpenAI` read the same `LANGERTHA_ENGINE_OPENAI_*` and the same
  `openai.yaml` (a consequence of Decision 4, not addressed on the card).
- A configuration is local user state: a bug report about an engine's behavior now needs
  `config show` output to be reproducible.

## Future work

- Phases 4–9 of k446. Phase 6 also carries the maintainer's 2026-12-10 decision to gate ADR
  0042's GPU prose retry rule (cuda / out of memory) to status 500/502/503/504. That decision
  is an Update to ADR 0042, not this ADR. *Phases 4 and 5 landed; phase 6 was dropped; the
  GPU gate landed on its own (k460, ADR 0042 Update). Phase 7 landed (phase 7 Update). Open:
  phases 8–9, the probe-fact question above (phase 8), k464 and k467.*

## Update (k446 phases 4–5 — capability rules and reasoning profiles take effect at their seams)

Phase 4 (`f4bb222`) and phase 5 (`b825727`), both 2026-12-10.

**Capability rules (phase 4).**

- **One seam.** The files' `capabilities` rules merge in
  `Role::Capabilities::_apply_model_capability_corrections`, through
  `Role::Configured::configured_rules` and `Config::Engine::fold_rules`. Later wins: the
  engine's own `model_capability_corrections`, then the generated file, then the hand file.
  `-capabilities` names a built-in rule by its exact id, or as `/pattern/flags` for a `qr//`
  (`Config::Engine::match_string`).
- **Gemini and Groq moved first (Decision 14).** An audit of the 24 `around
  engine_capabilities` sites found two that depend on the model. Gemini's per-generation
  branches and Groq's no-model guard moved from layer 2 into layer-3 rows:
  - Gemini: a catch-all row clears `cached_content`. The `gemini-2.5` row grants
    `thinking_budget` and `cached_content` and clears `reasoning_effort`. A new `gemini-3` row
    grants `cached_content`.
  - Groq: the guard and its `around` are gone. With no model, `_capability_model` reads the
    model as `''`, and only the catch-all row matches it.

  A no-config sweep (35 engines × about 780 ids, with and without a model; capabilities and
  response sizes) was byte-identical before and after. One answer changed on purpose: Groq's
  `image_input` now also follows a model that comes from configuration (`defaults.model`,
  `LANGERTHA_ENGINE_GROQ_MODEL`).
- **The user-rule gate.** A file rule can clear any flag. It can claim a flag only if the
  wire can carry it:
  - a composed role (layer 1) or a row of the engine's own table grants the flag;
  - the engine's layer-2 `around` chain lets it pass;
  - for `tool_result_images` / `tool_result_pdf`, the current `tool_wire_format` has a native
    form (`ToolResult->carries_native`, ADR 0039).

  A blocked claim is ignored and warns once per configuration, rule and flag, naming the file
  and the rule. It never croaks at request time. Layer 2 is checked by running the `around`
  chain once with every known flag set (`%LAYER2_PROBE`, a dynamic flag keyed by the engine's
  refaddr, so a wrapper that calls `$orig` without `@_` cannot recurse). The probe runs only
  when a file rule claims a flag. The gate is the implementer's choice (wire-worker, phase 4),
  kept through review. Its reason: a flag means "the wire accepts the field" (ADR 0002), and a
  rule corrects knowledge about a model; it cannot build a field no role sends.
- **A `-capabilities` or `-reasoning_profiles` entry that removes nothing warns once,**
  listing the names it could have used. Rules for a table the engine does not have warn once
  when the engine is built.
- **The learned layer stays on top.** ADR 0032's learned facts still run after the table,
  file rules included. For a model the probe reported, a learned fact overrides a hand rule.

**Reasoning profiles (phase 5).**

- **The seam is an engine method, not `Profile->for_model`** (corrects Decision 9).
  `Role::Configured::reasoning_profile_for($model)` asks `Config::Engine::reasoning_profile_for`.
  - With no `reasoning_profiles` section in any file, it returns `Profile->for_model($model)`,
    the same object.
  - With one, the first matching rule wins, in this order: hand-file rules, generated-file
    rules, then the built-in rows the files left. The new `Profile->registry` returns those
    rows, in `for_model` order, as the same objects. An id that nothing matches gets the
    provider default, `for_model('')`.

  `for_model` itself is unchanged and does not see engine files. Code that calls it directly
  gets the built-in answer: a `Langertha::Reasoning` built without a `profile`,
  `BudgetPolicy->for_model`, the `like:` lookup, and langertha-knarr's
  `Knarr::Reasoning::budget_policy`. The reason: a process-global resolver cannot know which
  engine is asking, and Decision 10 makes profiles per engine.
- **Call sites routed through it:**
  - `Role::ReasoningEffort`: it passes the profile to `Langertha::Reasoning`, to
    `normalize_off_switch` and to the "thinking switch dropped" warning;
  - the per-request model check of `Role::Chat` (ADR 0019 k352), which compares profiles by
    refaddr;
  - `Engine::OpenAI`'s temperature gate (ADR 0025; `OpenAIResponses` inherits it);
  - the native `Engine::Ollama`.
- **Rule form.** `like: <id>` starts from the built-in profile that id resolves to. The id must
  hit a built-in row, not the provider default. The rule's fields are then set over that base.
  Without `like:`, the rule needs `control` and `wire_format`. Fields are data only: profile
  method names and `model_match` are refused as keys.
- **Checked when the file is loaded.** The resolved profile is built on trial, then
  `Config::Engine::profile_problems` checks that the serializers can send it:
  - an effort profile needs a level other than `none` in `levels` and in every
    `levels_by_wire` list, and takes no budget fields;
  - `is_gemini3` needs a Gemini level;
  - a budget profile needs `wire_format: gemini` and takes no levels;
  - `budget_min` must not exceed `budget_max`, and `off_value` must be 0.

  A contradiction makes `new` croak, naming the file and the rule. Every built-in row passes.
- **A profile never changes capabilities**, just as built-in rows don't. Where the engine's
  table clears `reasoning_effort` (or `thinking_budget`) for a model, a `capabilities` rule is
  needed as well.
- **`Langertha::Reasoning` takes an optional `profile` attribute.** Unset, the profile
  resolves through `for_model` as before. The `BUILD` croaks keep their old text for built-in
  profiles; for a profile from a file they name its source.
- **Refaddr stability (Decision 10).** Each rule's profile is built once per configuration
  object, so an id resolves to the same object for as long as that configuration is cached.
  `Langertha::Config->clear_cache` gives engines built afterwards new objects.
- An engine without a reasoning control (no `Role::ReasoningEffort`, and not the native
  Ollama engine) warns once at construction when a file has `reasoning_profiles` rules.
- A no-config sweep (37 chat engines × 401 ids × 12 request variants, plus the profile fields
  and `is_reasoning_model`) was byte-identical before and after.

## Update (k446 — the maintainer's 2026-12-10 decisions: defaults key by key, no `errors`, `response_size` map, Windows, `image_input` claimable)

The maintainer answered Q45–Q49 on 2026-12-10, before any release. The answers landed in
`2a7cb6a`.

1. **`defaults` and `engine` merge key by key, in the bare form too (Q45a).** A bare
   `defaults:` changes only the keys it names; every other key keeps the value of the layer
   below (the generated file, then the engine code). That makes it the same as `+defaults:`,
   and writing both in one file is refused because it says the same thing twice.
   `-defaults: [key]` removes a key, so the engine's own value applies. A bare `defaults:` may
   stand with `-defaults:` in one file (the removal runs first). Decision 6's "a bare key
   replaces the whole value below" still holds for the list and map sections; `defaults` and
   `engine` are the exception.

2. **There is no `errors` section (Q45b, Q48).** `errors`, `+errors` and `-errors` are refused
   at load, and the message points to `classification_rules` on your own `Langertha::Error`
   subclass. Error classification stays code, and phase 6 is dropped. The reasons given in the
   session:
   - error rules have no name, so `-errors` could not remove one;
   - they change rarely;
   - it saves a phase.

   This withdraws the error-rule halves of Decisions 7 and 9. `Langertha::Config->clear_cache`
   no longer clears the error rule cache. The GPU-rule gate that was planned for phase 6
   landed separately (ADR 0042, k460 Update).

3. **`defaults.response_size` is a number or a map, and it replaces the `response_sizes` rule
   list (Q45c, Q49).** `response_sizes`, `+response_sizes` and `-response_sizes` are refused,
   and the message shows the new form. A number is the size for every model. A map's keys are
   an exact id, a `/pattern/` or `/pattern/i`, or `default`. A model actually called
   `default` is written `/^default$/`. The size is taken from the first of these that gives
   one:
   1. the constructor's `response_size` (a per-request `max_tokens` wins as well);
   2. the exact id;
   3. the longest matching pattern, measured by the text between the slashes (slashes and
      flags do not count). If two equally long patterns match, the lexically smaller key wins
      and one warning names both keys and their files. This is never a croak at request time:
      whether two patterns overlap cannot be decided when the file is read;
   4. `default`;
   5. the engine's built-in per-model sizes (`model_response_size_defaults`, ADR 0019 k225
      Update);
   6. `default_response_size`.

   So a file's size beats the per-model sizes in code. The maps merge key by key across the
   files, hand over generated. A plain number sets only `default`. `-defaults: [response_size]`
   drops the whole map of the files below.

   There is no `*` key: a bare `*` starts an alias in YAML, and the loader refuses aliases. A
   quoted `"*"` is refused with a pointer to `default`. `/.+/` works as an ordinary pattern.

   This replaces Decision 7's description of response size as a later-wins rule list: it is a
   map now, resolved by specificity.

4. **On Windows, files load without the ownership and permission checks (Q45d).** The
   maintainer did not want it strict there. On `MSWin32`, Perl's `stat` cannot see the ACL, so
   neither the owner, the mode nor the device/inode re-check is applied. `%APPDATA%\langertha`
   is the configuration directory when neither `XDG_CONFIG_HOME` nor `HOME` gives one. Cygwin
   and MSYS perls report POSIX owners and are checked as on Unix. This has not been run on
   real Windows: `t/97_config_windows.t` simulates the platform through
   `Langertha::Config::_on_windows`.

   Decision 3's refusal therefore holds on POSIX perls only. There, a root-owned file is
   accepted, and a process running as root accepts only root-owned files. That rule dates from
   phase 1; it is recorded here because Decision 3 did not state it.

5. **`image_input` can be claimed by a user rule on vLLM, SGLang, HuggingFace, Replicate,
   NousResearch and AKIAnthropic (Q46).** Their unconditional layer-2 `delete` became a
   catch-all layer-3 row, `qr/\A/ => { image_input => 0 }`. That is seven classes, because
   VLLMHook inherits vLLM's row. The answers without a configuration are unchanged. Before
   this change, the phase-4 gate refused such a claim ("the engine clears it for its whole
   endpoint"). AKIAnthropic keeps its layer-2 `tool_result_images` clear.

   The consequence: a bare `capabilities:` drops the catch-all row with every other built-in
   rule, so these engines then claim `image_input` for every model. The same holds for every
   engine whose no-claim is a catch-all row (the probing self-hosted engines and gateways
   among them). `+capabilities` keeps the row. See ADR 0019's k446 Update.

6. **No runtime warning for a bare `capabilities:` or `reasoning_profiles:` (Q47).** The POD
   of `Role::Configured` and `Config::Engine` says what the bare form removes and recommends
   `+key`.

**Phases.** Phases 1–5 have landed, phase 6 is dropped, and phases 7–9 are open:
- 7: `Langertha->engine`, key isolation for a URL that comes from a file, the OTel provider
  name;
- 8: the update script;
- 9: POD and verification markers.

These sections are still parsed and validated but have no effect: `extends`, `provider_name`,
`verification`, `engine` (with `base_url`), `models` and `learned`. Decision 5's key isolation
applies today to a URL from `LANGERTHA_ENGINE_<NAME>_URL`. A file cannot move the URL yet.
*Superseded by the phase 7 Update: `engine.base_url` and `engine.dialect` take effect for every
engine, and `extends` and `provider_name` for a config-only engine; a URL from a file falls
under the same key rule as one from ENV.*

**Known gap (k464).** Only `maint/test` isolates the developer's configuration: it points
`XDG_CONFIG_HOME` at an empty directory and refuses to run while `LANGERTHA_ENGINE_*` is set.
A plain `prove` or `dzil test` (and with it `dzil release`) reads the real
`~/.config/langertha` and the `LANGERTHA_ENGINE_*` variables. With a file in place, a test can
fail or pass for the wrong reason.

## Update (k446 phase 7 — config-only engines, key isolation for them and for a URL from a file, `engine.base_url` / `engine.dialect` take effect)

2026-12-10. Landed with this text (not yet committed when written).

**`Langertha->engine($base, $own_name, %args)`.**

- The form is the maintainer's (Decision 11): a base class plus an own name, then the
  constructor arguments. It is not a one-argument lookup of a name in a file. The reason
  follows from Decisions 1 and 11: a file describes a class, and the base is code, so the
  caller's code names the base and the file only overlays data. A call without an own name
  croaks and points to `new_engine`.
- `Langertha::Config->own_engine_class` makes the class `Langertha::Engine::Configured::<OwnName>`
  once per process: a `Moose::Meta::Class->create` that extends the resolved base, immutable,
  with no `.pm` file. `%INC` is set, so `resolve_engine_class` and `new_engine` accept the
  class name in that process. It is not in `available_engine_classes` (nothing is installed).
- The same name with the same base returns the same class. `Langertha::Config->clear_cache`
  does not remove it: a class lives as long as the process. Own names must therefore not come
  from request data; each new name is a class that is never freed (inference from the
  mechanism).
- **Naming rules.** An ASCII letter, then letters and digits, at most 64 characters (the name
  becomes part of a package name, an environment variable and a file name). It croaks for:
  - the name of an installed engine, or of an engine already loaded under
    `Langertha::Engine::` / `LangerthaX::Engine::`, compared case-insensitively;
  - a case variant of an own name already used in the process (the variants would share the
    file and the variables);
  - the same name on another base;
  - a config-only engine as the base;
  - a base that does not compose `Role::Configured` (every shipped engine does, `Virtual` and
    `Mock` included);
  - a package of that name that exists already and was not made here.

**The own name decides everything the class reads, never the base.**

- The ENV prefix (`LANGERTHA_ENGINE_<OWNNAME>_*`) and the file name (`engines/<ownname>.yaml`,
  `generated/<ownname>.yaml`) follow from Decision 4, since the own name is the class's last
  segment.
- **Only the own file is read.** The base's file never applies to the config-only engine, and
  the own file never applies to the base. Reason (inference): the config-only engine is another
  provider, and the base's file describes the base's models and URL.
- **Provider name.** `Role::Configured::configured_provider_name` returns the file's
  `provider_name`, else the own name lower-cased. `Trace::OTLP->provider_name` reads it in front
  of the provider table, and `Manifest::Builder` takes it as `provider_id` (ADR 0041 and ADR
  0029, k446 Updates). It is `undef` for an engine with a class of its own, so a
  `provider_name` in a shipped engine's file stays inert and no shipped value changes.

**Key isolation, stronger than Decision 5.**

- A config-only engine reads only `LANGERTHA_ENGINE_<OWNNAME>_API_KEY` or a constructor
  `api_key`. It never reads a variable of its base (`LANGERTHA_OPENAI_API_KEY`, the shared
  `LANGERTHA_AKI_API_KEY`, `LANGERTHA_ENGINE_OPENAI_API_KEY`, …), whatever its URL, the base's
  own built-in URL included. Reason (inference): a config-only engine is by construction a
  different provider, so the base's key is never meant for it, and a rule that does not depend
  on the URL cannot be undone by a file losing its `base_url`.
- It is enforced in the one place every key builder already passes since phase 2:
  `api_key_from_env` drops the base's variable when `config_only_base` is set. The generated
  class's `api_key_env` returns the own variable (`undef` where the base reads none, so
  `api_key_required` answers as for the base), and an `around _build_api_key` makes the
  missing-key croak name the own variable.
- Fixed, non-secret placeholders of a base stay (LM Studio's `lmstudio`, Whisper's `whisper`).
  `->whisper` on an OpenAI-based config-only engine carries the own key and URL.
- Pinned by `t/15_config_own_engine_keys.t`: every shipped base, with the built-in URL, a URL
  from a file and one from the constructor, with every base variable set as a sentinel; built
  requests only, no network.

**`engine.base_url` takes effect, for shipped engines' files too.**

- The file's URL applies in `BUILDARGS` below `LANGERTHA_ENGINE_<NAME>_URL` and the constructor.
  This is new attack surface on shipped engines, taken deliberately for one consistent rule
  (a file setting the URL means the same thing on every engine).
- A URL moved by a file is treated as one moved by ENV: if it differs from the built-in URL
  after canonicalization, the legacy `LANGERTHA_<NAME>_API_KEY` is not sent (a required key
  croaks naming the variable to set, an optional one is dropped with a warning).
- `LANGERTHA_ENGINE_<NAME>_API_KEY` **is** sent to a URL from a file, by design. The protection
  is Decision 3's owner and mode check on the file: a process running as the same user could
  edit the shell profile, and with it the variables, anyway.
- `http://` is accepted (self-hosted engines need it). Userinfo, a query and a fragment are
  refused when the file is loaded (the manifest's URL check, ADR 0029).

**`engine.dialect`, `engine.auth`, `extends`.**

- `engine.dialect` is checked when the engine is built, against
  `Manifest::Builder->dialect_for_engine` (ADR 0029's vocabulary). A mismatch, or a dialect on
  an engine without a manifest dialect, makes `new` croak naming the file: a file written for
  another wire is a mistake to report, not a request to send.
- `engine.auth` stays inert.
- `extends` must name the base for a config-only engine, else `new` croaks. It is compared by
  name only (the value itself, or with `Langertha::Engine::` / `LangerthaX::Engine::` in front,
  must equal the base class); a string from a file must never cause a module load. The review found that the first implementation
  resolved the name through `resolve_engine_class`, which loads the module, and that was fixed
  before the commit. On an engine with a class of its own, `extends` is informational (the class
  says what it extends).

**Deliberately not changed (k467).** A hand-written subclass of a shipped engine with its own
default URL (`LangerthaX::Engine::Foo` extending `OpenAI`) still sends the base's legacy key
(`LANGERTHA_OPENAI_API_KEY`) to its own host: its URL comes from code, not from ENV or a file,
so the moved-URL rule does not see it. This is released behavior. A path that warns first and
isolates later is proposed on k467 and waits for the maintainer.

**Siblings.** They resolve engines by class name. `Langertha::Engine::Configured::<OwnName>`
exists only after `Langertha->engine` has run in the same process (langertha-raider k218,
langertha-knarr k96).

**Phases.** 1–5 and 7 have landed, 6 is dropped, 8 (the update script) and 9 (POD and
verification markers) are open. Still parsed and validated without effect: `verification`,
`engine.auth`, `models`, `learned`, and `extends` / `provider_name` in the file of an engine
with a class of its own.

## Update (k446 phases 8–9 — the update script, hand configuration above learned facts, verification markers)

The rule comes from the 0.600 ticket campaign's coordinator brief (2026-12-15): **hand-written
user configuration is never overridden by generated or probed data.** The maintainer's own
earlier decision (2026-12-09) covers only "generated below hand"; ranking a probe run on the
instance below the hand file's rules and facts is the coordinator's and the k446 worker's
reading of that brief, not a maintainer decision — re-open it here if the maintainer wants the
probe on top again. That settles the question the Consequences left open for ADR 0032 — and settles it the
other way from the phase 4–5 Update's bullet "The learned layer stays on top".

1. **Precedence in `engine_capabilities`, earliest to latest (the later wins):** the built-in
   table and the generated file's `capabilities` rules (layer 3), the generated file's
   `learned` facts, facts learned on the instance (`probe_model_capabilities_f`, `import`),
   the hand file's `capabilities` rules, the hand file's `learned` facts. The layer-1 and
   layer-2 wire gates still sit under all of them, as in phase 4. `Config::Engine` layers carry
   their origin (`generated` | `hand`) for this. *This reverses the phase 4–5 bullet "For a
   model the probe reported, a learned fact overrides a hand rule"; `t/15_config_capabilities.t`
   tests 50–51 were inverted to match, `t/15_config_learned_precedence.t` pins the order.*

2. **`langertha config update <engine>` (decision 12, built).** `bin/langertha` →
   `Langertha::Config::Update`. It runs only on explicit call and writes only
   `generated/<name>.yaml`: `models` from the provider's model list (`list_models`, fetched
   fresh) and, on an engine with a model-metadata probe (ADR 0032), `learned` facts per model.
   Never the hand file, never a secret. A config-only engine needs `--base`; the command does
   not derive it from the hand file's `extends` (worker's choice). A provider error, a failed
   probe or an id the schema refuses leaves the old file in place.
   `Langertha::Config->ignore_generated` (rw, clears the cache) lets the command build the
   engine without the old generated file, so a generated file the engine would refuse (old
   schema, hand edit) does not block its own replacement; the hand file is still read and a
   broken hand file still stops the update (worker's choice, new public attribute).

3. **`verification_level` (decision 15, built)** on `Role::Configured`: `live`,
   `documentation-derived` or `unverified`, read from the files only (hand over generated),
   else a built-in level per engine: TSystems `documentation-derived`, NousResearch
   `documentation-derived` for Hermes models (`_is_hermes_model`, ADR 0033) and `live`
   otherwise, Replicate and config-only engines `unverified`, every other engine `live`.
   A `VERIFICATION` POD section on TSystems, Replicate and NousResearch.
   `Manifest::Builder` writes `extensions.langertha.verification` **per published model**
   (not a single `verification_level` entry as the Consequences said for ADR 0029).

**Phases.** 1–5 and 7–9 have landed; 6 is dropped. `learned` and `verification` take effect
now. Still parsed and validated without effect: `engine.auth`, `models` (written by the update
script, read by nothing yet), and `extends` / `provider_name` in the file of an engine with a
class of its own.

**Amends ADR 0032:** a learned fact (probe or file) no longer overrides a hand-written rule
(see ADR 0032's k446 Update).

## Update (k483 — whether a URL moved is one rule, readable before construction)

Phase 7's key isolation (the legacy `LANGERTHA_<NAME>_API_KEY` is not sent once the URL moved
away from the built-in one through ENV or a file) was a private check, `_url_is_foreign`, on an
instance. Siblings that build engines (raider, knarr) need the same answer before they construct
one, and raider had re-implemented it (`url_moved_by_langertha`), with its own drift.

1. **One resolver, one comparison.** `BUILDARGS` and the new class method share one resolver
   (the ENV url, then the file's `engine.base_url`); `_url_is_foreign` and the class method share
   one check (the url came from ENV or a file and differs from the built-in url after
   canonicalization).
2. **`url_is_moved` (`Role::Configured`, public).** `Class->url_is_moved(%ctor_args)` (or a
   hashref) answers what `new(%ctor_args)` would do with the ENV and files as they are now;
   `$engine->url_is_moved` answers for the url the instance was built with. A `url` in the
   arguments is the caller's choice and never counts as moved; a `config_file` in them is the
   file that is read. A refused or invalid file croaks there as it does in `new`: deliberately
   not hidden, unlike `verification_level` and `configured_provider_name`, which read a refused
   file as no file (worker's choice; a reader that answers "not moved" on a file `new` refuses
   would send the legacy key to the URL that file names). Config-only engines are asked through
   their class (`Langertha::Config->own_engine_class`); only their own variable and file count.
3. **`builtin_url` on the class** returns the url string (the default or builder called with the
   class name), not the code reference Moose hands out for a lazy default without an instance;
   `undef` for an engine whose url is always given.

The method name and the argument shape are the k483 worker's choice; the arguments hash is the
one raider already passes (`url`, `config_file`). Siblings must not re-implement the rule
(ADR 0028's k483 Update).

## Update (k485 audit, k490–k494, k497 — a key goes only to a host the user named)

The k485 audit asked whether core ever sends a credential to a host something other than the
caller's own code chose (trigger: raider k237). Redirects, the model probe, MCP, the image
prefetch, provider-returned URLs and the bundled OpenAPI specs are safe (path table on k485).
The rule the fixes follow is the coordinator's choice for 0.600 after Getty's line in raider
k237, not a separate maintainer decision recorded here: **an API key goes only to a host the
user explicitly named; a URL that comes from somewhere else gets no key.**

1. **Derived engines (k490, k497).** `AKI->openai` / `AKI->anthropic` send the face to aki.io.
   The AKI key goes along only when the AKI engine still talks to its built-in host and the
   face's own url (its `LANGERTHA_ENGINE_AKIOPENAI_URL` / `_AKIANTHROPIC_URL` or file) is not
   moved, or to a url the caller passes for the face, since the caller named that host. An AKI
   url moved by ENV or file, or given to the constructor and not the built-in host, keeps its
   key away from aki.io (`_face_api_key`). A caller `api_key` for the face replaces the AKI
   key. Otherwise the face reads its own variables. Engines that pass the parent's
   url on (`Ollama->openai`, `LMStudio->openai` / `anthropic`, `OpenAI->whisper`) were already
   safe.
2. **No fallback host (k491).** A defined but false url (`''`, `'0'`) croaks when an engine with
   an OpenAPI spec builds a request; the spec's server is used only when the url is undefined
   (no shipped engine: `Engine::Remote` requires a url).
3. **The environment url is checked (k493)** like a file's `engine.base_url` (http/https with a
   host; no userinfo, query or fragment), at the one resolver, so `new` and
   `Class->url_is_moved` croak at the caller's line naming the variable. A constructor url is
   still not checked. `Langertha::Config::Engine->url_problem` is the public door to that check
   (worker's choice over calling the private `_check_url` from another class).
4. **The generated file does not set where an engine talks (k494).** `engine` (every form),
   `extends` and `provider_name` are refused in `generated/<name>.yaml` like any invalid file;
   the writer (`Langertha::Config::Update`) validates as generated too, and `ignore_generated`
   still lets `langertha config update` replace such a file. `defaults`, `static_models`,
   `capabilities`, `reasoning_profiles` and `verification` stay allowed there, below the hand
   file as decided above (worker's choice over a strict "only what the writer writes" list,
   which would contradict that layering).
5. **HuggingFace Hub listing (k492).** `list_models` sends the engine's key to `hub_url` only
   when the url is the built-in router url or the caller passed `hub_url`; otherwise the public
   listing goes without `Authorization`.

Data-derived urls passed to the constructor (a manifest's `base_url`) are the caller's choice
by this ADR's rules; `Manifest::Builder` documents that such callers pass `api_key` explicitly
(k495). Still open: k467 (a hand-written subclass with its own url inherits the base's legacy
key) waits for the maintainer.
