# ADR 0043 — Engine configuration as data: a per-class YAML layered over the built-in tables, merged at the consuming seams, with explicit merge operators

- Status: accepted
- Date: 2026-12-10
- Tags: config, capabilities, model-scoped, reasoning, manifest, errors, security, public-api
- Cross-links: ADR 0002, ADR 0006, ADR 0024, ADR 0032, ADR 0033, ADR 0041, ADR 0042
- Amends: ADR 0029 (sibling config schema reuses the v1 vocabulary; `verification_level` under `extensions`), ADR 0019 (user rules join layer 3), ADR 0023 (per-engine profile overlay over the process-global registry)
- karr: k446 (error rules from k389 / k454)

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

8. **Own schema, shared vocabulary.** The engine part reuses ADR 0029's vocabulary and checks
   (`dialect`, `endpoints`, `auth`, `models`). The configuration is still its own strict
   schema with its own closed key set, not a manifest document.

9. **Merging happens at the consuming seams, not by overriding the table subs.** The overlay
   applies where each table is read: the capability corrections, `Profile->for_model`, the
   response-size rules, the `default_*` call sites, `static_models` and the error rules.

10. **Reasoning profiles from a configuration apply to that engine only** and fall through to
    the built-in registry. Profile objects stay refaddr-stable: the same id resolves to the
    same object.

11. **Config-only engines.** `Langertha->engine('Base', 'OwnName', %args)` builds a named,
    generated class from a base class plus a named configuration, with no `.pm` file.
    `OwnName` drives the ENV prefix, the file name, the manifest `provider_id` and the OTel
    provider name. Engines with logic of their own stay classes; configuration only overlays
    their data.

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
  rule compiler), and merging there reaches every engine.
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
  config-only engine is its `OwnName`.
- **ADR 0019.** Layer 3 is no longer only the engine's `model_capability_corrections`: user
  rules join it at the consuming seam and win. A bare `capabilities:` removes the built-in
  rows. Gemini's layer-2 model branches become layer-3 rows.
- **ADR 0023.** `for_model` stays the single resolver, but with an engine-scoped overlay ahead
  of the process-global registry.
- **ADR 0002.** The layer order is unchanged; its data source widens.
- **ADR 0032.** A probe stays explicit. A user rule is layer-3 data, so for a model the probe
  reported, the learned layer still overrides it. Whether probe facts written to the
  generated file count as layer-3 rows (a hand rule overrides them) or as learned facts (they
  override a hand rule) is open; the card says only "probe facts keep ADR 0032 semantics".
- **ADR 0041.** The provider name of a config-only engine is `OwnName`, not the ancestor's.
- **ADR 0042.** Error rules become per-engine data. The per-class compile cache needs the
  configured rules in place before the first error, or a way to clear it.
- **ENV and file names collide by last class segment.** `Langertha::Engine::OpenAI` and a
  `LangerthaX::Engine::OpenAI` read the same `LANGERTHA_ENGINE_OPENAI_*` and the same
  `openai.yaml` (a consequence of Decision 4, not addressed on the card).
- A configuration is local user state: a bug report about an engine's behavior now needs
  `config show` output to be reproducible.

## Future work

- Phases 4–9 of k446. Phase 6 also carries the maintainer's 2026-12-10 decision to gate ADR
  0042's GPU prose retry rule (cuda / out of memory) to status 500/502/503/504. That decision
  is an Update to ADR 0042, not this ADR.
