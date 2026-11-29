# TODO

Keeping `localize_sql` in step with the ICU a PostgreSQL server links, the
PostgreSQL major, Localize's bundled CLDR and OTP's Unicode. The reasoning and
the annual October–November review window are in
[plans/collation-inventory.md](plans/collation-inventory.md).

## Open

* [ ] **Take locales apart as tags, never as text (rule 13)** — four sites split or build a locale string: `Localize.Ecto.Collation`'s `match_collation/2` splits `canonical_locale_id` to find the base locale and `cached_collation/1` keys its `:persistent_term` cache by that string (`lib/localize/ecto/collation.ex`); `Localize.Ecto.TextSearch.config_for/2` splits it for the language (`lib/localize/ecto/text_search.ex`); and the migration's `merge_tailoring/2` splits it and rebuilds a locale as `base <> "-u-" <> merged` (`lib/localize/ecto/migration.ex`). Read the subtags from the validated tag (`Localize.LanguageTag.requested_subtags/1` keeps a requested `und`), change keywords through `Localize.LanguageTag`'s functions, and key the cache by the tag's ids. Found by the localize session, 2026-11-29.

* [ ] **Check the generated migrations on localize 1.12** — localize 1.12 leaves a `-u-` value `true` out of `canonical_locale_id`, as TR35 asks, so the default ICU locale of `create_collation/2` becomes `'en-u-kn'` where it was `'en-u-kn-true'` (`test/localize/ecto/migration_test.exs` lines 40, 46 and 49 expect the old text). The collation names do not change: they come from `Localize.LanguageTag.U.encode/1`, which still gives `{"kn", "true"}`. Both forms mean the same to ICU. Found by the localize session, 2026-11-29.

* [ ] **Release the corrected `@cldr_unicode_versions`** — the map in `lib/localize/ecto/audit.ex` was wrong for `48` and `49` (now `"17.0"` and `"18.0"`), and the docs are fixed to match. Until the package is released, an installed `mix localize.ecto.audit` still prints `Unicode 16.0` and raises a spurious drift warning against an ICU 77 server.

* [ ] **Make the collation inventory a runtime fact** — query `pg_collation` once per repo, cache it, and use it as the `:available` set for `Localize.Ecto.Collation.collation_for/2`, falling back to the bundled list only where no repo exists. The one real API change: `collation_for/2` is pure today and needs a repo passed or configured.

* [ ] **Teach `Localize.Ecto.Audit` about inventory drift** — report collation locales the server offers that the bundled list lacks (a missed opportunity) and any the list has that the server lacks (a latent runtime error).

* [ ] **Surface `collversion` mismatches prominently** — the only failure here with data-integrity consequences; PostgreSQL records it, the audit should make it loud and name `REINDEX`.

## Blocked

* [ ] **Release on localize 1.10** — `mix.exs` points at `../localize` for `Localize.Message.parse/2`, which `Localize.Message.Ecto.Type` needs; replace it with `{:localize, "~> 1.10"}` and do not push before. Blocked on localize ~> 1.10.

* [ ] **Derive the Unicode version from Localize instead of a hand-maintained map** — Blocked on Localize exposing `unicode_version/0`, readable from the `[UCA version = ...]` line in `FractionalUCA.txt` at collation-table build time. Deletes `@cldr_unicode_versions` entirely.

## Done

* [x] **An Ecto type for an MF2 message** — `Localize.Message.Ecto.Type`, validated with `Localize.Message.parse/2` on cast and dump, loaded as written. From the Mishka CMS review, 2026-11-25.
