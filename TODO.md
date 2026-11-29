# TODO

Keeping `localize_sql` in step with the ICU a PostgreSQL server links, the PostgreSQL major, Localize's bundled CLDR and OTP's Unicode. The reasoning and the annual October–November review window are in [plans/collation-inventory.md](plans/collation-inventory.md).

## Open

* [ ] **Resolve to the root collation when no locale is close enough** — on localize 1.11, which `~> 1.10` already admits, `best_match/3` without a distance returns the first supported locale at score 80 when nothing is within 49, so `collation_for("en-Shaw")` gives `af-x-icu`; `Localize.Ecto.Collation.match_collation/2` must pass `Localize.LanguageTag.default_distance()` and keep its `und` fallback. `default_distance/0` is 80 on 1.10 and 49 on 1.11, so whether to raise the floor to `~> 1.11` for one result is the user's call. Found against localize main, 2026-11-29.

* [ ] **Follow first-listed tie-breaking in `collation_test.exs`** — since localize 1.11, `best_match/3` takes the first of equally close locales, so `collation_for("pt-BR")` is `pt-x-icu` (the same ICU tailoring as `pt-BR`, and the bundled and runtime lists are byte-sorted, `pt` first); update the test's expectation. Found against localize main, 2026-11-29.

* [ ] **Take locales apart as tags, never as text (rule 13)** — four sites split or build a locale string: `Localize.Ecto.Collation`'s `match_collation/2` splits `canonical_locale_id` to find the base locale and `cached_collation/1` keys its `:persistent_term` cache by that string (`lib/localize/ecto/collation.ex`); `Localize.Ecto.TextSearch.config_for/2` splits it for the language (`lib/localize/ecto/text_search.ex`); and the migration's `merge_tailoring/2` splits it and rebuilds a locale as `base <> "-u-" <> merged` (`lib/localize/ecto/migration.ex`). Read the subtags from the validated tag (`Localize.LanguageTag.requested_subtags/1` keeps a requested `und`), change keywords through `Localize.LanguageTag`'s functions, and key the cache by the tag's ids. Found by the localize session, 2026-11-29.

* [ ] **Check the generated migrations on localize 1.12** — localize 1.12 leaves a `-u-` value `true` out of `canonical_locale_id`, as TR35 asks, so the default ICU locale of `create_collation/2` becomes `'en-u-kn'` where it was `'en-u-kn-true'` (`test/localize/ecto/migration_test.exs` lines 40, 46 and 49 expect the old text). The collation names do not change: they come from `Localize.LanguageTag.U.encode/1`, which still gives `{"kn", "true"}`. Both forms mean the same to ICU. Found by the localize session, 2026-11-29.

* [ ] **Teach `Localize.Ecto.Audit` about inventory drift** — report collation locales the server offers that the bundled list lacks (a missed opportunity) and any the list has that the server lacks (a latent runtime error).

* [ ] **Surface `collversion` mismatches prominently** — the only failure here with data-integrity consequences; PostgreSQL records it, the audit should make it loud and name `REINDEX`.

## Blocked

* [ ] **Derive the Unicode version from Localize instead of a hand-maintained map** — Blocked on Localize exposing `unicode_version/0`, readable from the `[UCA version = ...]` line in `FractionalUCA.txt` at collation-table build time. Deletes `@cldr_unicode_versions` entirely.

## Done

* [x] **Make the collation inventory a runtime fact** — `Localize.Ecto.Collation.Inventory`, a host-owned process, reads `pg_collation` and `collation_for/2` resolves against it, falling back to the bundled list. 2026-11-29, unreleased (2.1.0).

* [x] **Release on localize 1.10** — depends on `{:localize, "~> 1.10"}` from hex, which has `Localize.Message.parse/2`. 2026-11-26, v1.2.0.

* [x] **An Ecto type for an MF2 message** — `Localize.Message.Ecto.Type`, validated with `Localize.Message.parse/2` on cast and dump, loaded as written. From the Mishka CMS review, 2026-11-25.

* [x] **Release the corrected `@cldr_unicode_versions`** — CLDR 48 is Unicode 17.0 and CLDR 49 is 18.0, so the audit no longer reports spurious drift against ICU 77. 2026-08-11, v1.0.1.
