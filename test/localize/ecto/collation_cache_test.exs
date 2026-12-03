defmodule Localize.Ecto.CollationCacheTest do
  # Counts the resolution entries Localize.Ecto.Collation keeps in
  # :persistent_term, so it runs after the asynchronous suites, which
  # resolve locales of their own.
  use ExUnit.Case, async: false

  alias Localize.Ecto.Collation

  # Valid locales whose likely subtags are those of no collation locale:
  # an unlisted script, or a variant. A caller can supply any number of
  # these, so none may be kept.
  @uncacheable_locales [
    "en-Shaw",
    "en-Dsrt",
    "de-Cyrl",
    "fr-Arab",
    "ru-Latn",
    "de-1901",
    "de-1996",
    "sl-rozaj",
    "ca-ES-valencia",
    "en-GB-oxendict"
  ]

  # Locales that reach a collation locale, cached or not, compared with
  # matching against the plain list, which is never cached.
  @parity_locales [
    "de-DE",
    "de-AT",
    "en",
    "en-AU",
    "en-FR",
    "en-150",
    "zh-TW",
    "zh-HK",
    "zh-CN",
    "sr-RS",
    "sr-Latn-RS",
    "pt-BR",
    "pt-PT",
    "es-MX",
    "es-419",
    "nb",
    "no",
    "nn",
    "und",
    "und-US",
    "en-Shaw",
    "ca-ES-valencia",
    "ja-JP",
    "ko",
    "fil",
    "yue-Hant-HK"
  ]

  setup do
    on_exit(fn -> Application.delete_env(:localize_sql, :cache_collation_resolutions) end)
  end

  defp resolution_entries do
    Enum.count(:persistent_term.get(), fn
      {{Collation, _generation, subtags}, _base} when is_tuple(subtags) -> true
      _other -> false
    end)
  end

  test "a locale whose likely subtags are no collation locale's is not cached" do
    before = resolution_entries()

    for locale <- @uncacheable_locales do
      assert {:ok, _collation} = Collation.collation_for(locale)
    end

    assert resolution_entries() == before
  end

  test "collation keywords add no entries" do
    assert Collation.collation_for("da") == {:ok, "da-x-icu"}
    before = resolution_entries()

    for locale <- [
          "da-u-kn-true",
          "da-u-ks-level2",
          "da-u-co-search",
          "da-u-kf-upper",
          "da-u-kr-grek-latn",
          "da-u-ka-shifted"
        ] do
      assert {:ok, collation} = Collation.collation_for(locale)
      assert String.ends_with?(collation, "-x-icu")
    end

    assert resolution_entries() == before
  end

  test "a collation locale is cached once" do
    assert Collation.collation_for("lv-LV") == {:ok, "lv-x-icu"}
    after_first = resolution_entries()
    assert Collation.collation_for("lv-LV") == {:ok, "lv-x-icu"}
    assert resolution_entries() == after_first
  end

  test "resolutions match matching against the plain list" do
    available = Collation.known_collations()

    for locale <- @parity_locales do
      assert Collation.collation_for(locale) ==
               Collation.collation_for(locale, available: available),
             locale
    end
  end

  test "the resolution cache can be turned off" do
    Application.put_env(:localize_sql, :cache_collation_resolutions, false)
    before = resolution_entries()

    assert Collation.collation_for("mt-MT") == {:ok, "mt-x-icu"}
    assert resolution_entries() == before
  end
end
