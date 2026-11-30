defmodule Localize.Ecto.Audit do
  @moduledoc """
  Audits the PostgreSQL server's collation and Unicode state against the running application.

  Collations are compiled into indexes: when a PostgreSQL upgrade (or an OS upgrade underneath it) links a newer ICU library whose collation data changed, every index built with an affected collation is silently inconsistent with new comparisons until it is reindexed. PostgreSQL records the collation version each collation was created with and warns on first use after a change; this module surfaces the drift proactively and generates the remediation statements.

  The primary public API is `report/1` — used by the `mix localize.ecto.audit` task — with `collation_drift/1`, `database_collation_drift/1`, `remediation_sql/1`, `unicode_versions/1`, `inventory_drift/1` and `timezone_audit/1` as the individual checks.

  All functions take a started `Ecto.Repo` for a PostgreSQL database.

  """

  alias Localize.Ecto.Collation
  alias Localize.Ecto.Collation.Inventory
  alias Localize.LanguageTag

  # The Unicode version each recent CLDR release is built on, used to
  # compare the application's collation expectations (Localize bundles
  # CLDR root collation data) with the server's ICU Unicode version.
  #
  # Read these from the `[UCA version = ...]` header of `common/uca/
  # FractionalUCA.txt` at the corresponding CLDR release tag — that is
  # the file Localize builds its collation table from. Do not use
  # `common/dtd/ldmlSupplemental.dtd`, whose `unicodeVersion` attribute
  # has been left at 16.0.0 since CLDR 46 (CLDR-17225).
  @cldr_unicode_versions %{
    43 => "15.0",
    44 => "15.1",
    45 => "15.1",
    46 => "16.0",
    47 => "16.0",
    48 => "17.0",
    49 => "18.0"
  }

  # CLDR's placeholder for a zone it cannot name. It is in Localize's
  # inventory but is no IANA zone, so no server has it, and the time zone
  # audit leaves it out.
  @placeholder_zones ["Etc/Unknown"]

  @drifted_collations_sql """
  SELECT c.oid::bigint, c.collname, c.collversion, pg_collation_actual_version(c.oid)
  FROM pg_collation c
  WHERE c.collversion IS NOT NULL
    AND pg_collation_actual_version(c.oid) IS NOT NULL
    AND c.collversion <> pg_collation_actual_version(c.oid)
  ORDER BY c.collname
  """

  @dependent_indexes_sql """
  SELECT DISTINCT cl.relname
  FROM pg_depend d
  JOIN pg_class cl ON cl.oid = d.objid AND cl.relkind = 'i'
  WHERE d.refclassid = 'pg_collation'::regclass AND d.refobjid = $1
  ORDER BY cl.relname
  """

  @database_collation_sql """
  SELECT datcollate, datcollversion, pg_database_collation_actual_version(oid)
  FROM pg_database
  WHERE datname = current_database()
  """

  @typedoc """
  Version drift of the database default collation, or `nil` when the
  recorded version matches the collation library. The version values are
  the opaque strings PostgreSQL stores.
  """
  @type database_collation_drift ::
          %{collation: term(), stored_version: term(), actual_version: term()} | nil

  @typedoc """
  The server and application collation Unicode versions, and whether
  they have drifted apart. The individual versions are read from the
  server or derived from bundled data and are left as opaque terms.
  """
  @type unicode_versions :: %{
          server: %{postgres: term(), unicode: term(), icu_unicode: term()},
          application: %{cldr: String.t(), unicode: term()},
          drift?: boolean()
        }

  @typedoc """
  IANA time zones known to one of the server and the application but not
  the other.
  """
  @type timezone_audit :: %{
          unknown_to_server: [String.t()],
          unknown_to_application: [String.t()]
        }

  @typedoc """
  ICU collation locales the server offers that the bundled list lacks,
  and those the bundled list has that the server lacks, and whether a
  `Localize.Ecto.Collation.Inventory` has loaded the repo's own list.
  """
  @type inventory_drift :: %{
          missing_from_bundled: [String.t()],
          missing_from_server: [String.t()],
          inventory_loaded?: boolean()
        }

  @typedoc """
  The combined result of every audit, as returned by `report/1`.
  """
  @type report :: %{
          collation_drift: [map()],
          database_collation_drift: database_collation_drift(),
          unicode_versions: unicode_versions(),
          inventory_drift: inventory_drift() | {:error, Exception.t()},
          timezone_audit: timezone_audit(),
          ok?: boolean()
        }

  @doc """
  Returns the collations whose recorded version differs from the collation library's current version.

  ### Arguments

  * `repo` is a started `Ecto.Repo` module for a PostgreSQL database.

  ### Returns

  * A list of maps with `:name`, `:stored_version`, `:actual_version` and `:indexes` (the names of indexes depending on the collation, which need reindexing). An empty list means no drift.

  ### Examples

      Localize.Ecto.Audit.collation_drift(MyApp.Repo)
      #=> []

  """
  @spec collation_drift(module()) :: [map()]
  def collation_drift(repo) do
    %{rows: rows} = repo.query!(@drifted_collations_sql, [])

    for [oid, name, stored, actual] <- rows do
      %{rows: index_rows} = repo.query!(@dependent_indexes_sql, [oid])

      %{
        name: name,
        stored_version: stored,
        actual_version: actual,
        indexes: List.flatten(index_rows)
      }
    end
  end

  @doc """
  Returns the database default collation's version drift, or `nil` when there is none.

  The database default collation orders every text column without an explicit collation, so drift here potentially affects every index on text columns.

  ### Arguments

  * `repo` is a started `Ecto.Repo` module for a PostgreSQL database.

  ### Returns

  * `nil` when the default collation version matches, or a map with `:collation`, `:stored_version` and `:actual_version`.

  ### Examples

      Localize.Ecto.Audit.database_collation_drift(MyApp.Repo)
      #=> nil

  """
  @spec database_collation_drift(module()) :: database_collation_drift()
  def database_collation_drift(repo) do
    case repo.query!(@database_collation_sql, []) do
      %{rows: [[_collation, stored, actual]]}
      when is_nil(stored) or is_nil(actual) or stored == actual ->
        nil

      %{rows: [[collation, stored, actual]]} ->
        %{collation: collation, stored_version: stored, actual_version: actual}
    end
  end

  @doc """
  Returns the remediation statements for one entry of `collation_drift/1`.

  Reindex first, then refresh the recorded version — refreshing first would hide the drift while the indexes are still stale.

  ### Arguments

  * `drift` is one map from `collation_drift/1`.

  ### Returns

  * A list of SQL statements.

  ### Examples

      iex> Localize.Ecto.Audit.remediation_sql(%{name: "de-x-icu", indexes: ["idx_names"], stored_version: "153.14", actual_version: "153.120"})
      [~s[REINDEX INDEX "idx_names"], ~s[ALTER COLLATION "de-x-icu" REFRESH VERSION]]

  """
  @spec remediation_sql(map()) :: [String.t()]
  def remediation_sql(drift)

  def remediation_sql(%{name: name, indexes: indexes}) do
    reindexes = Enum.map(indexes, fn index -> ~s[REINDEX INDEX "#{index}"] end)
    reindexes ++ [~s[ALTER COLLATION "#{name}" REFRESH VERSION]]
  end

  @doc """
  Returns the Unicode-relevant versions of the server and the application.

  ### Arguments

  * `repo` is a started `Ecto.Repo` module for a PostgreSQL database.

  ### Returns

  * A map with `:server` (`:postgres`, `:unicode`, `:icu_unicode` — the latter two `nil` before PostgreSQL 17) and `:application` (`:cldr`, `:unicode`). When the server's ICU Unicode version and the application's CLDR-implied Unicode version differ, `:drift?` is `true` — collation results computed in Elixir by `Localize.Collation` may then order edge-case strings differently from the server.

  ### Examples

      Localize.Ecto.Audit.unicode_versions(MyApp.Repo)
      #=> %{
      #     server: %{postgres: "18.6 (Homebrew)", unicode: "16.0", icu_unicode: "17.0"},
      #     application: %{cldr: "49.0.0", unicode: "18.0"},
      #     drift?: true
      #   }

  """
  @spec unicode_versions(module()) :: unicode_versions()
  def unicode_versions(repo) do
    %{rows: [[postgres_version]]} = repo.query!("SELECT current_setting('server_version')", [])

    cldr_version = Localize.version()
    application_unicode = Map.get(@cldr_unicode_versions, cldr_version.major)

    server_unicode = optional_scalar(repo, "SELECT unicode_version()")
    server_icu_unicode = optional_scalar(repo, "SELECT icu_unicode_version()")

    drift? =
      not is_nil(server_icu_unicode) and not is_nil(application_unicode) and
        server_icu_unicode != application_unicode

    %{
      server: %{
        postgres: postgres_version,
        unicode: server_unicode,
        icu_unicode: server_icu_unicode
      },
      application: %{cldr: to_string(cldr_version), unicode: application_unicode},
      drift?: drift?
    }
  end

  @doc """
  Compares the ICU collation locales the server offers with the list
  bundled with this library.

  `Localize.Ecto.Collation.collation_for/2` resolves against the
  bundled list unless a `Localize.Ecto.Collation.Inventory` has loaded
  the repo's own. A locale the server offers that the bundled list
  lacks is a missed opportunity: it resolves to a broader collation. A
  locale the bundled list has that the server lacks is a latent error:
  a query that resolves to it fails because the collation does not
  exist. A loaded inventory removes both. Locales are compared as
  language tags.

  ### Arguments

  * `repo` is a started `Ecto.Repo` module for a PostgreSQL database.

  ### Returns

  * `{:ok, drift}` where `drift` is a map with `:missing_from_bundled`
    and `:missing_from_server`, each a sorted list of locale strings
    without the `-x-icu` suffix, and `:inventory_loaded?`, `true` when
    a `Localize.Ecto.Collation.Inventory` in this node has loaded the
    repo's collations, or

  * `{:error, exception}` when the repo is not running or its
    collations cannot be read.

  ### Examples

      Localize.Ecto.Audit.inventory_drift(MyApp.Repo)
      #=> {:ok,
      #     %{
      #       missing_from_bundled: ["ba", "ba-RU", "bua", "bua-RU", "en-EE", ...],
      #       missing_from_server: [],
      #       inventory_loaded?: false
      #     }}

  """
  @spec inventory_drift(module()) :: {:ok, inventory_drift()} | {:error, Exception.t()}
  def inventory_drift(repo) do
    with {:ok, server_locales} <- Inventory.query_locales(repo),
         {:ok, server} <- canonical_locales(server_locales),
         {:ok, bundled} <- canonical_locales(Collation.known_collations()) do
      {:ok,
       %{
         missing_from_bundled: missing_locales(server, bundled),
         missing_from_server: missing_locales(bundled, server),
         inventory_loaded?: match?({:ok, _locales}, Inventory.locales(repo))
       }}
    end
  end

  @doc """
  Runs every audit and returns the combined result.

  ### Arguments

  * `repo` is a started `Ecto.Repo` module for a PostgreSQL database.

  ### Returns

  * A map with `:collation_drift`, `:database_collation_drift`, `:unicode_versions`, `:inventory_drift`, `:timezone_audit` and `:ok?` — `true` when no collation has drifted and every application time zone is known to the server. Inventory drift does not make `:ok?` false: it is harmless where the application runs a `Localize.Ecto.Collation.Inventory`, which this audit cannot see from a mix task. A gap between the server's ICU Unicode version and the application's is reported in `:unicode_versions` but does not make `:ok?` false: CLDR and ICU advance on separate schedules, and the gap only affects edge-case ordering.

  ### Examples

      Localize.Ecto.Audit.report(MyApp.Repo).ok?
      #=> true

  """
  @spec report(module()) :: report()
  def report(repo) do
    collation_drift = collation_drift(repo)
    database_drift = database_collation_drift(repo)
    unicode_versions = unicode_versions(repo)
    inventory_drift = report_inventory_drift(repo)
    timezone_audit = timezone_audit(repo)

    %{
      collation_drift: collation_drift,
      database_collation_drift: database_drift,
      unicode_versions: unicode_versions,
      inventory_drift: inventory_drift,
      timezone_audit: timezone_audit,
      ok?:
        collation_drift == [] and is_nil(database_drift) and
          timezone_audit.unknown_to_server == []
    }
  end

  @doc """
  Compares the application's IANA time zone inventory with the server's.

  A zone name the server does not know fails at query time in `AT TIME ZONE`; a zone the application does not know cannot be validated by `Localize.Ecto.Type.TimeZone`. Small differences are normal — the server's tzdata and CLDR's zone inventory update on different schedules — but zones the application writes must exist on the server.

  ### Arguments

  * `repo` is a started `Ecto.Repo` module for a PostgreSQL database.

  ### Returns

  * A map with `:unknown_to_server` (canonical CLDR zones missing from `pg_timezone_names`, other than CLDR's `Etc/Unknown` placeholder) and `:unknown_to_application` (server zones absent from the CLDR inventory, excluding the `posix/`, `Etc/` and abbreviation-style entries PostgreSQL adds).

  ### Examples

      Localize.Ecto.Audit.timezone_audit(MyApp.Repo).unknown_to_server
      #=> []

  """
  @spec timezone_audit(module()) :: timezone_audit()
  def timezone_audit(repo) do
    %{rows: rows} = repo.query!("SELECT name FROM pg_timezone_names", [])
    server_zones = rows |> List.flatten() |> MapSet.new()

    application_zones =
      MapSet.new(Localize.DateTime.Timezone.known_timezones() -- @placeholder_zones)

    unknown_to_server =
      application_zones
      |> MapSet.difference(server_zones)
      |> Enum.sort()

    unknown_to_application =
      server_zones
      |> MapSet.difference(application_zones)
      |> Enum.reject(fn name ->
        String.starts_with?(name, ["posix/", "Etc/", "SystemV/", "right/"]) or
          not String.contains?(name, "/")
      end)
      |> Enum.sort()

    %{unknown_to_server: unknown_to_server, unknown_to_application: unknown_to_application}
  end

  defp report_inventory_drift(repo) do
    case inventory_drift(repo) do
      {:ok, drift} -> drift
      {:error, _exception} = error -> error
    end
  end

  # The locales keyed by the canonical id of their language tag, so the
  # two lists are compared as tags rather than as text.
  defp canonical_locales(locales) do
    Enum.reduce_while(locales, {:ok, %{}}, &put_canonical_locale/2)
  end

  defp put_canonical_locale(locale, {:ok, canonical_locales}) do
    case canonical_locale_id(locale) do
      {:ok, canonical_locale_id} ->
        {:cont, {:ok, Map.put(canonical_locales, canonical_locale_id, locale)}}

      {:error, _exception} = error ->
        {:halt, error}
    end
  end

  # LanguageTag.parse/1 validates the subtags without the likely-subtag
  # lookup LanguageTag.new/1 makes, which is slow for a list of hundreds.
  defp canonical_locale_id(locale) do
    with {:ok, language_tag} <- LanguageTag.parse(locale),
         canonical_locale_id when is_binary(canonical_locale_id) <-
           LanguageTag.to_string(language_tag) do
      {:ok, canonical_locale_id}
    end
  end

  # The locales of `canonical_locales` whose tag is not in `other`.
  defp missing_locales(canonical_locales, other) do
    canonical_locales
    |> Map.drop(Map.keys(other))
    |> Map.values()
    |> Enum.sort()
  end

  defp optional_scalar(repo, sql) do
    case repo.query(sql, []) do
      {:ok, %{rows: [[value]]}} -> value
      {:error, _not_supported} -> nil
    end
  end
end
