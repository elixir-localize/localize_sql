defmodule Localize.Ecto.Collation do
  @moduledoc """
  Resolves a locale to the name of a PostgreSQL ICU collation.

  PostgreSQL's `initdb` imports the full set of ICU collations into
  `pg_catalog`, naming each one after its BCP 47 locale identifier with
  an `-x-icu` suffix — for example `de-DE-x-icu`, `zh-Hant-TW-x-icu`
  and the root collation `und-x-icu`.

  This module maps a `t:Localize.LanguageTag.t/0` (or any locale
  identifier accepted by `Localize.validate_locale/1`) onto the best
  matching collation using the [CLDR Language Matching](https://www.unicode.org/reports/tr35/tr35.html#LanguageMatching)
  algorithm implemented by `Localize.LanguageTag.best_match/3`. The
  requested locale is matched against the set of collation locales
  PostgreSQL derives from ICU. A collation locale in another language or
  another script is no match, so a locale with no collation of its own
  language and script resolves to the root collation `und-x-icu`
  rather than to another language's ordering. That set is read from the server when the
  application runs a `Localize.Ecto.Collation.Inventory`, and is
  otherwise the snapshot bundled with this library.

  Because CLDR collation tailorings are defined per language (and
  script) rather than per territory, a match to a broader locale — for
  example `de-DE` matching the `de` collation locale — selects an
  identical collator.

  The same names serve SQLite. `Localize.Ecto.SQLite3` resolves through
  this module too, and the `localize_icu` extension registers exactly
  these names, so a locale produces the same collation on either
  database. The list matched against is PostgreSQL's because that is
  what keeps the two in step — SQLite itself will build any collation
  ICU can open.

  The primary public API is `collation_for/2` and `collation_for!/2`.
  The query macros resolve through `resolve_or_root/1`, which never
  raises: a query is built on the request path, so a locale that is
  not valid resolves to the root collation `und-x-icu`.

  ### Caching

  Matching a locale against several hundred collation locales takes a
  few milliseconds, which is significant when a query is built, so two
  things are kept in `:persistent_term`. Neither is a process, and
  neither grows with the locales callers ask for:

  * The collation list prepared for matching, once for the bundled list
    and once each time a `Localize.Ecto.Collation.Inventory` loads a
    repo.

  * The collation a requested locale resolves to, before its `-u-`
    keywords are attached, kept only when the locale's likely subtags
    are those of a locale in the collation list. A collation locale is
    reached by at most a few requested forms (`zh-TW` and
    `zh-Hant-TW`), so the cache is bounded by the size of the list. Any
    other locale is matched each time it is resolved.

  Setting `config :localize_sql, :cache_collation_resolutions, false`
  turns off the second cache.

  """

  alias Localize.Ecto.Collation.Inventory
  alias Localize.LanguageTag

  @external_resource Path.join(__DIR__, "../../../priv/localize_sql/pg_icu_collations.txt")

  @known_collations @external_resource
                    |> File.read!()
                    |> String.split("\n", trim: true)

  # The BCP 47 -u- keywords that select a different ICU collator:
  # collation type (co), alternate handling (ka), backwards second
  # level (kb), case level (kc), case first (kf), numeric/natural
  # sort (kn), reordering (kr), strength (ks) and variable top (kv).
  # All of them are carried into the resolved collation name so that
  # creation and query-time resolution stay symmetric.
  @collation_keywords ~w(co ka kb kc kf kn kr ks kv)

  # The largest language-matching distance accepted as the same
  # collation: just below CLDR's script distance of 50, as ICU's
  # LocaleMatcher takes it, so a collation locale in another script or
  # another language is no match and the root collation is used. Given
  # explicitly, because without a distance best_match/3 falls back to
  # the first locale listed (af).
  @match_distance 49

  # The ICU root collation, the resolution of a locale with no collation
  # of its own language and script, and of a locale that is not valid
  # when the query macros resolve it.
  @root_collation "und-x-icu"

  @doc """
  Returns the PostgreSQL ICU collation name for the given locale.

  Resolutions against the default collation locales are cached, so
  repeated calls for the same locale are inexpensive.

  ### Arguments

  * `locale` is a `t:Localize.LanguageTag.t/0`, or any locale identifier
    accepted by `Localize.validate_locale/1`. The default is
    `Localize.get_locale/0`.

  * `options` is a keyword list of options.

  ### Options

  * `:available` is a list of BCP 47 locale strings (without the
    `-x-icu` suffix) to match against. When given, it is used in place
    of any inventory.

  * `:repo` is a repo whose loaded `Localize.Ecto.Collation.Inventory`
    is matched against. Without it, the locales every loaded repo
    offers are matched against. When no inventory is loaded for the
    repo, or none is running, the list bundled with this library is
    used, generated from PostgreSQL's `pg_collation` catalog.

  ### Returns

  * `{:ok, collation_name}` where `collation_name` is a string such as
    `"de-x-icu"`, or

  * `{:error, exception}` if `locale` is not a valid locale.

  ### Examples

      iex> Localize.Ecto.Collation.collation_for("de-DE")
      {:ok, "de-x-icu"}

      iex> Localize.Ecto.Collation.collation_for("zh-TW")
      {:ok, "zh-Hant-x-icu"}

      iex> Localize.Ecto.Collation.collation_for("xx")
      {:error, %Localize.InvalidLocaleError{locale_id: "xx"}}

  """
  @spec collation_for(Localize.locale() | String.t(), Keyword.t()) ::
          {:ok, String.t()} | {:error, Exception.t()}
  def collation_for(locale \\ Localize.get_locale(), options \\ []) do
    with {:ok, language_tag} <- Localize.validate_locale(locale) do
      case Keyword.fetch(options, :available) do
        {:ok, available} -> {:ok, match_collation(language_tag, available)}
        :error -> cached_collation(language_tag, inventory(options))
      end
    end
  end

  @doc """
  Returns the PostgreSQL ICU collation name for the given locale or
  raises.

  ### Arguments

  * `locale` is a `t:Localize.LanguageTag.t/0`, or any locale identifier
    accepted by `Localize.validate_locale/1`. The default is
    `Localize.get_locale/0`.

  * `options` is a keyword list of options. See `collation_for/2`.

  ### Returns

  * A collation name string such as `"de-x-icu"`, or

  * raises if `locale` is not a valid locale.

  ### Examples

      iex> Localize.Ecto.Collation.collation_for!("sv")
      "sv-x-icu"

      iex> Localize.Ecto.Collation.collation_for!(:"en-GB")
      "en-GB-x-icu"

  """
  @spec collation_for!(Localize.locale() | String.t(), Keyword.t()) :: String.t()
  def collation_for!(locale \\ Localize.get_locale(), options \\ []) do
    case collation_for(locale, options) do
      {:ok, collation} -> collation
      {:error, exception} -> raise exception
    end
  end

  @doc """
  Resolves the argument of `Localize.Ecto.collate/2` to a collation
  name.

  This is the runtime companion of the `Localize.Ecto.collate/1,2`
  macros and is not usually called directly.

  ### Arguments

  * `locale_or_options` is a locale accepted by `collation_for!/2`, or
    a keyword list.

  ### Options

  * `:collation` is a collation name used verbatim, bypassing locale
    resolution — for example a collation created with
    `Localize.Ecto.Migration.create_collation/2` under a custom name.

  * Any other options are passed to `collation_for!/2`.

  ### Returns

  * A collation name string, or

  * raises if the locale is not valid.

  ### Examples

      iex> Localize.Ecto.Collation.resolve!("sv")
      "sv-x-icu"

      iex> Localize.Ecto.Collation.resolve!(collation: "german_phonebook")
      "german_phonebook"

  """
  @spec resolve!(Localize.locale() | String.t() | Keyword.t()) :: String.t()
  def resolve!(locale_or_options \\ Localize.get_locale())

  def resolve!(options) when is_list(options) do
    case Keyword.pop(options, :collation) do
      {nil, options} -> collation_for!(Localize.get_locale(), options)
      {collation, _options} -> collation
    end
  end

  def resolve!(locale) do
    collation_for!(locale)
  end

  @doc """
  Resolves the argument of the query macros to a collation name,
  falling back to the root collation rather than raising.

  This is what `Localize.Ecto.collate/1,2` and the case-mapping macros
  call when a query is built. A query is built on the request path,
  often from a locale the request supplied, so a locale that is not
  valid resolves to the root collation `und-x-icu`, as does a
  `:collation` option that is not a non-empty string.

  ### Arguments

  * `locale_or_options` is a locale accepted by `collation_for/2`, or
    a keyword list. The default is `Localize.get_locale/0`.

  ### Options

  * `:collation` is a collation name used verbatim, bypassing locale
    resolution.

  * Any other options are passed to `collation_for/2`.

  ### Returns

  * A collation name string, `"und-x-icu"` when the locale is not
    valid.

  ### Examples

      iex> Localize.Ecto.Collation.resolve_or_root("sv")
      "sv-x-icu"

      iex> Localize.Ecto.Collation.resolve_or_root("xx-INVALID!")
      "und-x-icu"

      iex> Localize.Ecto.Collation.resolve_or_root(collation: "german_phonebook")
      "german_phonebook"

  """
  @doc since: "2.1.0"
  @spec resolve_or_root(Localize.locale() | String.t() | Keyword.t()) :: String.t()
  def resolve_or_root(locale_or_options \\ Localize.get_locale())

  def resolve_or_root([]) do
    collation_or_root(Localize.get_locale(), [])
  end

  # A list whose first element is a keyword pair is options; anything
  # else, however malformed, is treated as a locale and refused by
  # validation. List.keytake/3 skips elements that are not tuples.
  def resolve_or_root([{key, _value} | _rest] = options) when is_atom(key) do
    case List.keytake(options, :collation, 0) do
      {{:collation, nil}, options} -> collation_or_root(Localize.get_locale(), options)
      {{:collation, collation}, _options} -> named_collation_or_root(collation)
      nil -> collation_or_root(Localize.get_locale(), options)
    end
  end

  def resolve_or_root(locale) do
    collation_or_root(locale, [])
  end

  @doc """
  Returns the list of locales for which a PostgreSQL ICU collation is
  known to exist.

  The list contains BCP 47 locale strings without the `-x-icu` suffix,
  as recorded in the `colllocale` column of `pg_collation`.

  ### Returns

  * A list of locale strings.

  ### Examples

      iex> "de-DE" in Localize.Ecto.Collation.known_collations()
      true

      iex> "und" in Localize.Ecto.Collation.known_collations()
      true

  """
  @spec known_collations() :: [String.t()]
  def known_collations do
    @known_collations
  end

  # The loaded inventory for the :repo option, or the default one, else
  # the bundled list. Each comes with the generation its resolutions are
  # cached under: an inventory loaded again gets a new one.
  defp inventory(options) do
    repo = Keyword.get(options, :repo, :default)
    Inventory.lookup(repo) || {:bundled, @known_collations}
  end

  defp collation_or_root(locale, options) do
    case collation_for(locale, options) do
      {:ok, collation} -> collation
      {:error, _exception} -> @root_collation
    end
  end

  defp named_collation_or_root(collation) when is_binary(collation) and collation != "" do
    collation
  end

  defp named_collation_or_root(_collation) do
    @root_collation
  end

  # Resolutions against an inventory or the bundled list. The list is
  # prepared for matching once per generation, and a resolution is
  # cached only for a locale whose likely subtags are those of a
  # collation locale, keyed by its subtags as requested (a requested
  # "und" is the root, though its fields name English), so the cache is
  # bounded by the list rather than by the locales callers ask for. The
  # collation keywords are attached afterwards and are not part of the
  # key.
  defp cached_collation(%LanguageTag{} = language_tag, {generation, available}) do
    with {:ok, subtags} <- LanguageTag.requested_subtags(language_tag) do
      prepared = prepared_collations(generation, available)
      base = cached_base(language_tag, subtags, generation, prepared)
      {:ok, collation_name(base, collation_keywords(language_tag))}
    end
  end

  defp cached_base(language_tag, subtags, generation, prepared) do
    if cacheable?(language_tag, subtags, prepared) do
      key = {__MODULE__, generation, subtags}
      cached = :persistent_term.get(key, nil)

      if is_nil(cached) do
        base = prepared_base(language_tag, prepared)
        :persistent_term.put(key, base)
        base
      else
        cached
      end
    else
      prepared_base(language_tag, prepared)
    end
  end

  # A locale with variants is never cached: no collation locale has one.
  defp cacheable?(%LanguageTag{} = language_tag, {_language, _script, _territory, []}, prepared) do
    likely_subtags = {language_tag.language, language_tag.script, language_tag.territory}
    cache_resolutions?() and MapSet.member?(prepared.cacheable, likely_subtags)
  end

  defp cacheable?(_language_tag, _subtags, _prepared) do
    false
  end

  defp cache_resolutions? do
    Application.get_env(:localize_sql, :cache_collation_resolutions, true) != false
  end

  defp prepared_collations(generation, available) do
    key = {__MODULE__, :prepared, generation}
    cached = :persistent_term.get(key, nil)

    if is_nil(cached) do
      prepared = prepare_collations(available)
      :persistent_term.put(key, prepared)
      prepared
    else
      cached
    end
  end

  # Each collation locale as a language tag, which best_match/3 compares
  # without parsing it again, with the name it stands for and the likely
  # subtags a cacheable request must have. A locale that is not a valid
  # tag is matched as given.
  defp prepare_collations(available) do
    pairs = Enum.map(available, &prepare_collation/1)

    cacheable =
      for {%LanguageTag{} = language_tag, _locale} <- pairs, into: MapSet.new() do
        {language_tag.language, language_tag.script, language_tag.territory}
      end

    %{
      supported: Enum.map(pairs, fn {supported, _locale} -> supported end),
      names: Map.new(pairs),
      cacheable: cacheable
    }
  end

  defp prepare_collation(locale) do
    case LanguageTag.new(locale) do
      {:ok, language_tag} -> {language_tag, locale}
      {:error, _exception} -> {locale, locale}
    end
  end

  defp prepared_base(language_tag, prepared) do
    case LanguageTag.best_match(language_tag, prepared.supported, @match_distance) do
      {:ok, matched, _distance} -> Map.get(prepared.names, matched, "und")
      {:error, _exception} -> "und"
    end
  end

  # Language matching reads the tag's subtags and treats a requested
  # root as the root alone, so a requested "und-u-ks-level2" still
  # matches the root collation; the collation-relevant keywords are
  # attached to the collation name afterwards.
  defp match_collation(%LanguageTag{} = language_tag, available) do
    base =
      case LanguageTag.best_match(language_tag, available, @match_distance) do
        {:ok, locale, _distance} when is_binary(locale) -> locale
        {:ok, _locale, _distance} -> "und"
        {:error, _exception} -> "und"
      end

    collation_name(base, collation_keywords(language_tag))
  end

  # The PostgreSQL collation name, built as text: the collation locale
  # as PostgreSQL spells it in pg_collation, the collation keywords and
  # the -x-icu suffix. It is a PostgreSQL identifier, not a Localize
  # locale, and existing databases depend on its exact spelling (the
  # collations and indexes created under it), so the user kept it as
  # text on 2026-12-02 as a rule 13 exception for this site.
  defp collation_name(base, []) do
    base <> "-x-icu"
  end

  defp collation_name(base, keywords) do
    pairs = Enum.map_join(keywords, "-", fn {key, value} -> "#{key}-#{value}" end)
    base <> "-u-" <> pairs <> "-x-icu"
  end

  # The collation-affecting -u- keywords of the locale in their
  # canonical short encoding (:phonebook encodes as "phonebk"),
  # sorted as `Localize.LanguageTag.U.encode/1` produces them. The
  # default collation type (`co-standard`) is dropped — it selects
  # the same collator as the bare locale. PostgreSQL only preloads
  # collations for plain locales, so names carrying any keyword must
  # be created in a migration with
  # `Localize.Ecto.Migration.create_collation/2`.
  defp collation_keywords(%LanguageTag{locale: %Localize.LanguageTag.U{} = u_extension}) do
    u_extension
    |> Localize.LanguageTag.U.encode()
    |> Enum.filter(fn {key, _value} -> key in @collation_keywords end)
    |> Enum.reject(fn {key, value} -> key == "co" and value == "standard" end)
  end

  defp collation_keywords(%LanguageTag{}) do
    []
  end
end
