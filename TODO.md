# TODO

Keeping `localize_sql` in step with the ICU a PostgreSQL server links, the PostgreSQL major, Localize's bundled CLDR and OTP's Unicode. The reasoning and the annual October–November review window are in [plans/collation-inventory.md](plans/collation-inventory.md).

## Blocked

* [ ] **Derive the Unicode version from Localize instead of a hand-maintained map** — Blocked on Localize exposing `unicode_version/0`, readable from the `[UCA version = ...]` line in `FractionalUCA.txt` at collation-table build time. Deletes `@cldr_unicode_versions` entirely. Localize main `e9a00bdc` still has none (2026-11-30): `Localize.Number.Lexer.Categories.unicode_version/0` is `@doc false` and gives the `unicode` library's version.

* [ ] **Depend on localize 1.12 from hex** — `mix.exs` takes localize from `../localize` while 1.12 is unreleased; the collation, text search and migration code needs its `requested_subtags/1` and `put_locale_keyword/3`. Replace the path with `{:localize, "~> 1.12"}` before release. Blocked on localize 1.12 on hex.

## Done

* [x] **Take locales apart as tags, never as text (rule 13)** — collation matching, the collation cache key, the text search language and the migration's tailoring merge read subtags and keywords from the tag. 2026-11-30, v2.1.0.

* [x] **Check the generated migrations on localize 1.12** — the migration tests are pinned to the short `-u-` form and `pt` to `pt-x-icu`, both in the CHANGELOG. 2026-11-30, v2.1.0.

* [x] **Return tagged tuples from the audit checks** — `collation_drift/1`, `database_collation_drift/1`, `unicode_versions/1` and `timezone_audit/1` return tagged tuples, and `report/1` carries each check's error. 2026-11-30, v2.1.0.

* [x] **Surface `collversion` mismatches prominently** — the audit's `REINDEX` statements qualify each index with its schema, database default drift lists its indexes and statements, and the Inventory logs a warning for drift as it loads a repo. 2026-11-30, unreleased (2.1.0).

* [x] **Teach `Localize.Ecto.Audit` about inventory drift** — `inventory_drift/1`, in `report/1` and the mix task, compares the server's ICU collation locales with the bundled list as tags; it does not fail the task. 2026-11-30, unreleased (2.1.0).

* [x] **Follow first-listed tie-breaking in `collation_test.exs`** — the test asserts `pt` and `pt-BR` resolve to one Portuguese collation, `pt-x-icu` on localize main and `pt-BR-x-icu` on 1.10 and 1.11. 2026-11-30.

* [x] **Resolve to the root collation when no locale is close enough** — `match_collation/2` passes a distance of 49 to `best_match/3`, the same on localize 1.10 and 1.11, so another language or script gives `und-x-icu`. 2026-11-30, unreleased (2.1.0).

* [x] **Make the collation inventory a runtime fact** — `Localize.Ecto.Collation.Inventory`, a host-owned process, reads `pg_collation` and `collation_for/2` resolves against it, falling back to the bundled list. 2026-11-29, unreleased (2.1.0).

* [x] **Release on localize 1.10** — depends on `{:localize, "~> 1.10"}` from hex, which has `Localize.Message.parse/2`. 2026-11-26, v1.2.0.

* [x] **An Ecto type for an MF2 message** — `Localize.Message.Ecto.Type`, validated with `Localize.Message.parse/2` on cast and dump, loaded as written. From the Mishka CMS review, 2026-11-25.

* [x] **Release the corrected `@cldr_unicode_versions`** — CLDR 48 is Unicode 17.0 and CLDR 49 is 18.0, so the audit no longer reports spurious drift against ICU 77. 2026-08-11, v1.0.1.
