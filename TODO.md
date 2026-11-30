# TODO

Keeping `localize_sql` in step with the ICU a PostgreSQL server links, the PostgreSQL major, Localize's bundled CLDR and OTP's Unicode. The reasoning and the annual October–November review window are in [plans/collation-inventory.md](plans/collation-inventory.md).

## Blocked

* [ ] **Derive the Unicode version from Localize instead of a hand-maintained map** — Blocked on Localize exposing `unicode_version/0`, readable from the `[UCA version = ...]` line in `FractionalUCA.txt` at collation-table build time. Deletes `@cldr_unicode_versions` entirely.

* [ ] **Take locales apart as tags, never as text (rule 13)** — four sites split or build a locale string: `Localize.Ecto.Collation`'s `match_collation/2` splits `canonical_locale_id` to find the base locale and `cached_collation/1` keys its `:persistent_term` cache by that string (`lib/localize/ecto/collation.ex`); `Localize.Ecto.TextSearch.config_for/2` splits it for the language (`lib/localize/ecto/text_search.ex`); and the migration's `merge_tailoring/2` splits it and rebuilds a locale as `base <> "-u-" <> merged` (`lib/localize/ecto/migration.ex`). Read the subtags from the validated tag (`Localize.LanguageTag.requested_subtags/1` keeps a requested `und`), change keywords through `Localize.LanguageTag`'s functions, and key the cache by the tag's ids. Found by the localize session, 2026-11-29. Blocked on localize ~> 1.12: `requested_subtags/1` and `put_locale_keyword/3` are on localize main (1.12.0) only.

* [ ] **Check the generated migrations on localize 1.12** — localize 1.12 leaves a `-u-` value `true` out of `canonical_locale_id`, as TR35 asks, so the default ICU locale of `create_collation/2` becomes `'en-u-kn'` where it was `'en-u-kn-true'` (`test/localize/ecto/migration_test.exs` lines 40, 46 and 49 expect the old text). The collation names do not change: they come from `Localize.LanguageTag.U.encode/1`, which still gives `{"kn", "true"}`. Both forms mean the same to ICU. Found by the localize session, 2026-11-29. On 1.12 `pt` and `pt-BR` also resolve to `pt-x-icu` where 1.10 and 1.11 give `pt-BR-x-icu` (the same tailoring, but an index built with the old name no longer serves `ORDER BY`): say so in the CHANGELOG of the release that requires 1.12, and pin the test to `pt-x-icu` then. Checked against localize main `e9a00bdc` on 2026-11-30: every gate passes, and `migration_test.exs` now accepts both `-u-` forms (PostgreSQL stores the short one for either); pin it to the short form. Blocked on localize ~> 1.12.

## Deferred

* [ ] **Return tagged tuples from the audit checks** — `collation_drift/1`, `database_collation_drift/1`, `unicode_versions/1` and `timezone_audit/1` call `repo.query!` and match `%{rows: ...} =` on the result, so an unreachable server raises (rule 2); changing their returns breaks the public API, so it belongs in a major release. Deferred to the next major release; `query_collation_drift/1` and `query_database_collation_drift/1` (`@doc false`) already return tagged tuples. Found 2026-11-30.

## Done

* [x] **Surface `collversion` mismatches prominently** — the audit's `REINDEX` statements qualify each index with its schema, database default drift lists its indexes and statements, and the Inventory logs a warning for drift as it loads a repo. 2026-11-30, unreleased (2.1.0).

* [x] **Teach `Localize.Ecto.Audit` about inventory drift** — `inventory_drift/1`, in `report/1` and the mix task, compares the server's ICU collation locales with the bundled list as tags; it does not fail the task. 2026-11-30, unreleased (2.1.0).

* [x] **Follow first-listed tie-breaking in `collation_test.exs`** — the test asserts `pt` and `pt-BR` resolve to one Portuguese collation, `pt-x-icu` on localize main and `pt-BR-x-icu` on 1.10 and 1.11. 2026-11-30.

* [x] **Resolve to the root collation when no locale is close enough** — `match_collation/2` passes a distance of 49 to `best_match/3`, the same on localize 1.10 and 1.11, so another language or script gives `und-x-icu`. 2026-11-30, unreleased (2.1.0).

* [x] **Make the collation inventory a runtime fact** — `Localize.Ecto.Collation.Inventory`, a host-owned process, reads `pg_collation` and `collation_for/2` resolves against it, falling back to the bundled list. 2026-11-29, unreleased (2.1.0).

* [x] **Release on localize 1.10** — depends on `{:localize, "~> 1.10"}` from hex, which has `Localize.Message.parse/2`. 2026-11-26, v1.2.0.

* [x] **An Ecto type for an MF2 message** — `Localize.Message.Ecto.Type`, validated with `Localize.Message.parse/2` on cast and dump, loaded as written. From the Mishka CMS review, 2026-11-25.

* [x] **Release the corrected `@cldr_unicode_versions`** — CLDR 48 is Unicode 17.0 and CLDR 49 is 18.0, so the audit no longer reports spurious drift against ICU 77. 2026-08-11, v1.0.1.
