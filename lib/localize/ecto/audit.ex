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
  SELECT c.oid::bigint, n.nspname, c.collname, c.collversion, pg_collation_actual_version(c.oid)
  FROM pg_collation c
  JOIN pg_namespace n ON n.oid = c.collnamespace
  WHERE c.collversion IS NOT NULL
    AND pg_collation_actual_version(c.oid) IS NOT NULL
    AND c.collversion <> pg_collation_actual_version(c.oid)
  ORDER BY c.collname, n.nspname
  """

  # Index names are unique only within a schema, so each is qualified
  # with its schema and quoted as an identifier by PostgreSQL itself.
  @dependent_indexes_sql """
  SELECT DISTINCT format('%I.%I', n.nspname, cl.relname)
  FROM pg_depend d
  JOIN pg_class cl ON cl.oid = d.objid AND cl.relkind = 'i'
  JOIN pg_namespace n ON n.oid = cl.relnamespace
  WHERE d.refclassid = 'pg_collation'::regclass AND d.refobjid = $1
  ORDER BY 1
  """

  @database_collation_sql """
  SELECT datname, datcollate, datcollversion, pg_database_collation_actual_version(oid)
  FROM pg_database
  WHERE datname = current_database()
  """

  # PostgreSQL records no dependency on the database default collation,
  # so the indexes it orders are found from the collation of each index
  # column instead. A comparison inside an index expression or a partial
  # index predicate is not seen.
  @default_collation_indexes_sql """
  SELECT DISTINCT format('%I.%I', n.nspname, cl.relname)
  FROM pg_index i
  JOIN pg_class cl ON cl.oid = i.indexrelid
  JOIN pg_namespace n ON n.oid = cl.relnamespace
  WHERE 'default'::regcollation = ANY (i.indcollation::oid[])
    AND n.nspname NOT IN ('pg_catalog', 'information_schema')
    AND n.nspname NOT LIKE 'pg\\_toast%'
  ORDER BY 1
  """

  @typedoc """
  Version drift of the database default collation, or `nil` when the
  recorded version matches the collation library. The version values are
  the opaque strings PostgreSQL stores; `:indexes` are qualified with
  their schema and quoted as SQL identifiers.
  """
  @type database_collation_drift ::
          %{
            database: String.t(),
            collation: term(),
            stored_version: term(),
            actual_version: term(),
            indexes: [String.t()]
          }
          | nil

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
  The combined result of every audit, as returned by `report/1`. Each
  check's field holds its result, or `{:error, exception}` when the
  check could not run.
  """
  @type report :: %{
          collation_drift: [map()] | {:error, Exception.t()},
          database_collation_drift: database_collation_drift() | {:error, Exception.t()},
          unicode_versions: unicode_versions() | {:error, Exception.t()},
          inventory_drift: inventory_drift() | {:error, Exception.t()},
          timezone_audit: timezone_audit() | {:error, Exception.t()},
          ok?: boolean()
        }

  @doc """
  Returns the collations whose recorded version differs from the collation library's current version.

  ### Arguments

  * `repo` is a started `Ecto.Repo` module for a PostgreSQL database.

  ### Returns

  * `{:ok, drift}` where `drift` is a list of maps with `:schema` and `:name` (the collation's schema and name), `:stored_version`, `:actual_version` and `:indexes` (the indexes depending on the collation, which need reindexing, each qualified with its schema and quoted as an SQL identifier, as in `public.products_name_de`). An empty list means no drift, or

  * `{:error, exception}` when the repo is not running or the collations cannot be read.

  ### Examples

      Localize.Ecto.Audit.collation_drift(MyApp.Repo)
      #=> {:ok, []}

  """
  @spec collation_drift(module()) :: {:ok, [map()]} | {:error, Exception.t()}
  def collation_drift(repo) do
    with {:ok, %{rows: rows}} <- query(repo, @drifted_collations_sql, []) do
      rows
      |> Enum.reduce_while({:ok, []}, &add_collation_drift(repo, &1, &2))
      |> reverse_drift()
    end
  end

  @doc """
  Returns the database default collation's version drift, or `nil` when there is none.

  The database default collation orders every text column without an explicit collation, so drift here potentially affects every index on text columns.

  ### Arguments

  * `repo` is a started `Ecto.Repo` module for a PostgreSQL database.

  ### Returns

  * `{:ok, nil}` when the default collation version matches, or

  * `{:ok, drift}` where `drift` is a map with `:database`, `:collation`, `:stored_version`, `:actual_version` and `:indexes` — the indexes outside the system schemas with a column on the default collation, each qualified with its schema and quoted as an SQL identifier. A comparison inside an index expression or a partial index predicate also uses the default collation, but is not listed, or

  * `{:error, exception}` when the repo is not running or the database's collation cannot be read.

  ### Examples

      Localize.Ecto.Audit.database_collation_drift(MyApp.Repo)
      #=> {:ok, nil}

  """
  @spec database_collation_drift(module()) ::
          {:ok, database_collation_drift()} | {:error, Exception.t()}
  def database_collation_drift(repo) do
    case query(repo, @database_collation_sql, []) do
      {:ok, %{rows: [row]}} ->
        database_drift(repo, row)

      {:ok, result} ->
        {:error, RuntimeError.exception("unexpected pg_database result: #{inspect(result)}")}

      {:error, exception} ->
        {:error, exception}
    end
  end

  @doc """
  Returns the remediation statements for one entry of `collation_drift/1`, or for the result of `database_collation_drift/1`.

  Reindex first, then refresh the recorded version — refreshing first would hide the drift while the indexes are still stale.

  ### Arguments

  * `drift` is one map from `collation_drift/1`, or the map from `database_collation_drift/1`.

  ### Returns

  * A list of SQL statements.

  ### Examples

      iex> Localize.Ecto.Audit.remediation_sql(%{schema: "pg_catalog", name: "de-x-icu", indexes: ["public.idx_names"]})
      ["REINDEX INDEX public.idx_names", ~s[ALTER COLLATION "pg_catalog"."de-x-icu" REFRESH VERSION]]

      iex> Localize.Ecto.Audit.remediation_sql(%{database: "my_app", indexes: [~s[tenant_a."Names"]]})
      [~s[REINDEX INDEX tenant_a."Names"], ~s[ALTER DATABASE "my_app" REFRESH COLLATION VERSION]]

  """
  @spec remediation_sql(map()) :: [String.t()]
  def remediation_sql(drift)

  def remediation_sql(%{database: database, indexes: indexes}) do
    reindex_sql(indexes) ++
      ["ALTER DATABASE #{quote_identifier(database)} REFRESH COLLATION VERSION"]
  end

  def remediation_sql(%{schema: schema, name: name, indexes: indexes}) do
    reindex_sql(indexes) ++
      ["ALTER COLLATION #{quote_identifier(schema)}.#{quote_identifier(name)} REFRESH VERSION"]
  end

  @doc """
  Returns the Unicode-relevant versions of the server and the application.

  ### Arguments

  * `repo` is a started `Ecto.Repo` module for a PostgreSQL database.

  ### Returns

  * `{:ok, versions}` where `versions` is a map with `:server` (`:postgres`, `:unicode`, `:icu_unicode` — the latter two `nil` before PostgreSQL 17) and `:application` (`:cldr`, `:unicode`). When the server's ICU Unicode version and the application's CLDR-implied Unicode version differ, `:drift?` is `true` — collation results computed in Elixir by `Localize.Collation` may then order edge-case strings differently from the server, or

  * `{:error, exception}` when the repo is not running or the server version cannot be read.

  ### Examples

      Localize.Ecto.Audit.unicode_versions(MyApp.Repo)
      #=> {:ok,
      #     %{
      #       server: %{postgres: "18.6 (Homebrew)", unicode: "16.0", icu_unicode: "17.0"},
      #       application: %{cldr: "49.0.0", unicode: "18.0"},
      #       drift?: true
      #     }}

  """
  @spec unicode_versions(module()) :: {:ok, unicode_versions()} | {:error, Exception.t()}
  def unicode_versions(repo) do
    with {:ok, postgres_version} <- scalar(repo, "SELECT current_setting('server_version')") do
      cldr_version = Localize.version()
      application_unicode = Map.get(@cldr_unicode_versions, cldr_version.major)

      server_unicode = optional_scalar(repo, "SELECT unicode_version()")
      server_icu_unicode = optional_scalar(repo, "SELECT icu_unicode_version()")

      drift? =
        not is_nil(server_icu_unicode) and not is_nil(application_unicode) and
          server_icu_unicode != application_unicode

      {:ok,
       %{
         server: %{
           postgres: postgres_version,
           unicode: server_unicode,
           icu_unicode: server_icu_unicode
         },
         application: %{cldr: to_string(cldr_version), unicode: application_unicode},
         drift?: drift?
       }}
    end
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

  * A map with `:collation_drift`, `:database_collation_drift`, `:unicode_versions`, `:inventory_drift`, `:timezone_audit` and `:ok?`. Each check's field holds the value its function returns in an `{:ok, value}` tuple, or `{:error, exception}` when the check could not run, so one failed check does not hide the others. `:ok?` is `true` when the collation, database collation and time zone checks ran, no collation has drifted and every application time zone is known to the server. Inventory drift does not make `:ok?` false: it is harmless where the application runs a `Localize.Ecto.Collation.Inventory`, which this audit cannot see from a mix task. A gap between the server's ICU Unicode version and the application's is reported in `:unicode_versions` but does not make `:ok?` false: CLDR and ICU advance on separate schedules, and the gap only affects edge-case ordering.

  ### Examples

      Localize.Ecto.Audit.report(MyApp.Repo).ok?
      #=> true

  """
  @spec report(module()) :: report()
  def report(repo) do
    collation_drift = report_value(collation_drift(repo))
    database_drift = report_value(database_collation_drift(repo))
    timezone_audit = report_value(timezone_audit(repo))

    %{
      collation_drift: collation_drift,
      database_collation_drift: database_drift,
      unicode_versions: report_value(unicode_versions(repo)),
      inventory_drift: report_value(inventory_drift(repo)),
      timezone_audit: timezone_audit,
      ok?:
        match?([], collation_drift) and is_nil(database_drift) and
          match?(%{unknown_to_server: []}, timezone_audit)
    }
  end

  @doc """
  Compares the application's IANA time zone inventory with the server's.

  A zone name the server does not know fails at query time in `AT TIME ZONE`; a zone the application does not know cannot be validated by `Localize.Ecto.Type.TimeZone`. Small differences are normal — the server's tzdata and CLDR's zone inventory update on different schedules — but zones the application writes must exist on the server.

  ### Arguments

  * `repo` is a started `Ecto.Repo` module for a PostgreSQL database.

  ### Returns

  * `{:ok, audit}` where `audit` is a map with `:unknown_to_server` (canonical CLDR zones missing from `pg_timezone_names`, other than CLDR's `Etc/Unknown` placeholder) and `:unknown_to_application` (server zones absent from the CLDR inventory, excluding the `posix/`, `Etc/` and abbreviation-style entries PostgreSQL adds), or

  * `{:error, exception}` when the repo is not running or the server's time zones cannot be read.

  ### Examples

      Localize.Ecto.Audit.timezone_audit(MyApp.Repo)
      #=> {:ok, %{unknown_to_server: [], unknown_to_application: ["America/Ciudad_Juarez"]}}

  """
  @spec timezone_audit(module()) :: {:ok, timezone_audit()} | {:error, Exception.t()}
  def timezone_audit(repo) do
    with {:ok, %{rows: rows}} <- query(repo, "SELECT name FROM pg_timezone_names", []) do
      {:ok, compare_timezones(rows)}
    end
  end

  defp compare_timezones(rows) do
    server_zones =
      rows
      |> List.flatten()
      |> MapSet.new()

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

  # A check's value in the report, or its error, so the report shows
  # every check that ran even when one could not.
  defp report_value({:ok, value}) do
    value
  end

  defp report_value({:error, _exception} = error) do
    error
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

  defp add_collation_drift(repo, [oid, schema, name, stored, actual], {:ok, drift}) do
    case query(repo, @dependent_indexes_sql, [oid]) do
      {:ok, %{rows: index_rows}} ->
        entry = %{
          schema: schema,
          name: name,
          stored_version: stored,
          actual_version: actual,
          indexes: List.flatten(index_rows)
        }

        {:cont, {:ok, [entry | drift]}}

      {:error, _exception} = error ->
        {:halt, error}
    end
  end

  defp reverse_drift({:ok, drift}) do
    {:ok, Enum.reverse(drift)}
  end

  defp reverse_drift({:error, _exception} = error) do
    error
  end

  defp database_drift(_repo, [_database, _collation, stored, actual])
       when is_nil(stored) or is_nil(actual) or stored == actual do
    {:ok, nil}
  end

  defp database_drift(repo, [database, collation, stored, actual]) do
    with {:ok, %{rows: index_rows}} <- query(repo, @default_collation_indexes_sql, []) do
      {:ok,
       %{
         database: database,
         collation: collation,
         stored_version: stored,
         actual_version: actual,
         indexes: List.flatten(index_rows)
       }}
    end
  end

  # The indexes are already qualified and quoted by PostgreSQL.
  defp reindex_sql(indexes) do
    Enum.map(indexes, fn index -> "REINDEX INDEX #{index}" end)
  end

  # An SQL identifier, always quoted, with an embedded double quote
  # doubled as PostgreSQL requires.
  defp quote_identifier(identifier) do
    ~s["#{String.replace(identifier, ~s["], ~s[""])}"]
  end

  # repo.query/2 raises for a repo that is not running, so that is
  # checked first.
  defp query(repo, sql, parameters) do
    with :ok <- Inventory.ensure_running(repo) do
      repo.query(sql, parameters)
    end
  end

  defp scalar(repo, sql) do
    case query(repo, sql, []) do
      {:ok, %{rows: [[value]]}} ->
        {:ok, value}

      {:ok, result} ->
        {:error, RuntimeError.exception("unexpected result for #{sql}: #{inspect(result)}")}

      {:error, _exception} = error ->
        error
    end
  end

  # A function the server may not have (unicode_version/0 is new in
  # PostgreSQL 17) reads as nil.
  defp optional_scalar(repo, sql) do
    case scalar(repo, sql) do
      {:ok, value} -> value
      {:error, _not_supported} -> nil
    end
  end
end
