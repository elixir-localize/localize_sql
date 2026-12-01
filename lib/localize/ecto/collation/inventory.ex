defmodule Localize.Ecto.Collation.Inventory do
  @moduledoc """
  Reads the ICU collations a PostgreSQL server offers, so that
  `Localize.Ecto.Collation.collation_for/2` resolves against what the
  server has rather than the list bundled with this library.

  The bundled list is a snapshot of one server's `pg_collation` catalog.
  Which ICU collations a server offers depends on the ICU library it
  links, not on the PostgreSQL major, so the snapshot can be older than
  the server (a locale then resolves to a broader collation than it
  could) or newer (a resolved collation does not exist on the server,
  and the query fails). Reading the server's own catalog removes both.

  ### Starting the inventory

  The inventory is a process the host application owns: list it in the
  application's supervision tree after the repos it reads, since it
  queries them as it starts.

      children = [
        MyApp.Repo,
        {Localize.Ecto.Collation.Inventory, repo: MyApp.Repo}
      ]

  `localize_sql` has no application callback and starts no process of
  its own, so a host that does not list the inventory is unaffected:
  `Localize.Ecto.Collation.collation_for/2` keeps resolving against the
  bundled list, exactly as before.

  The inventory reads each repo once when it starts. A repo that is not
  running yet, or whose query fails, is retried every
  `:retry_interval` milliseconds, and until it loads the bundled list is
  used in its place. A collation created afterwards with
  `Localize.Ecto.Migration.create_collation/2` is not part of the
  inventory; select it by name with the `:collation` option of
  `Localize.Ecto.collate/2`.

  ### Collation version drift

  When it reads a repo, the inventory also checks whether any
  collation's recorded version differs from the collation library the
  server now links, as happens when an upgrade brings a newer ICU or C
  library. Indexes built with such a collation may miss rows or admit
  duplicates until they are rebuilt. PostgreSQL warns of this only in
  its server log and in a notice Ecto does not log, so the inventory
  logs a warning naming each collation and the `REINDEX` statements to
  run. `mix localize.ecto.audit` reports the same.

  ### Several repos

  `collation_for/2` resolves against a repo's own inventory when given
  its `:repo` option. Without one it resolves against the collation
  locales that every loaded repo offers, so the name it returns exists
  on each of them. With one repo that is simply that repo's inventory.

  ### Storage

  Each loaded inventory, and the resolutions made against it, are kept
  in `:persistent_term`, written once when a repo loads. Stopping the
  inventory removes the inventories, and resolution returns to the
  bundled list.

  The primary public API is `child_spec/1`, `locales/1` and
  `query_locales/1`.

  """

  use GenServer

  alias Localize.Ecto.Audit

  require Logger

  @default_retry_interval 5_000

  @default_key {__MODULE__, :default}

  # The column of pg_collation that holds an ICU collation's locale
  # moved twice: collcollate before PostgreSQL 15, colliculocale in 15
  # and 16, colllocale from 17.
  @locale_column_sql """
  SELECT CASE
    WHEN current_setting('server_version_num')::integer >= 170000 THEN 'colllocale'
    WHEN current_setting('server_version_num')::integer >= 150000 THEN 'colliculocale'
    ELSE 'collcollate'
  END
  """

  # The ICU collations initdb imports into pg_catalog, all named with an
  # -x-icu suffix, one query for each catalog column. Collations an
  # application creates live in its own schemas and are left out.
  @collations_sql Map.new(~w(colllocale colliculocale collcollate), fn column ->
                    {column,
                     """
                     SELECT #{column}
                     FROM pg_collation
                     WHERE collprovider = 'i'
                       AND collnamespace = 'pg_catalog'::regnamespace
                       AND collname LIKE '%-x-icu'
                     """}
                  end)

  @doc """
  Returns a child specification to start the inventory under a
  supervisor.

  ### Arguments

  * `options` is a keyword list of options.

  ### Options

  * `:repo` is the `Ecto.Repo` whose collations are read. Give either
    `:repo` or `:repos`.

  * `:repos` is a list of repos whose collations are read.

  * `:retry_interval` is the number of milliseconds to wait before
    reading a repo again after a failure. The default is `5000`.

  ### Returns

  * A child specification map.

  ### Examples

      iex> spec = Localize.Ecto.Collation.Inventory.child_spec(repo: MyApp.Repo)
      iex> spec.id
      Localize.Ecto.Collation.Inventory

  """
  @spec child_spec(Keyword.t()) :: Supervisor.child_spec()
  def child_spec(options) do
    super(options)
  end

  @doc """
  Starts the inventory process, linked to the caller.

  The process is registered under the name
  `Localize.Ecto.Collation.Inventory`, so one inventory runs on a node.
  It reads the repos after it starts, without blocking its caller.

  ### Arguments

  * `options` is a keyword list of options. See `child_spec/1`.

  ### Returns

  * `{:ok, pid}`, or

  * `{:error, reason}` if the options are not valid or an inventory is
    already running.

  ### Examples

      Localize.Ecto.Collation.Inventory.start_link(repo: MyApp.Repo)
      #=> {:ok, #PID<0.312.0>}

  """
  @spec start_link(Keyword.t()) :: GenServer.on_start()
  def start_link(options) do
    GenServer.start_link(__MODULE__, options, name: __MODULE__)
  end

  @doc """
  Returns the collation locales of a loaded inventory.

  ### Arguments

  * `repo` is the repo whose inventory is returned, or `:default` for
    the locales every loaded repo offers. The default is `:default`.

  ### Returns

  * `{:ok, locales}` where `locales` is a list of locale strings, or

  * `:error` if no inventory is loaded for `repo`.

  ### Examples

      iex> Localize.Ecto.Collation.Inventory.locales(MyApp.NotLoadedRepo)
      :error

  """
  @spec locales(Ecto.Repo.t() | :default) :: {:ok, [String.t()]} | :error
  def locales(repo \\ :default) do
    case lookup(repo) do
      {_generation, locales} -> {:ok, locales}
      nil -> :error
    end
  end

  # The loaded inventory for a repo, or for :default, with the
  # generation that keys its resolution cache, or nil.
  @doc false
  @spec lookup(Ecto.Repo.t() | :default) :: {reference(), [String.t()]} | nil
  def lookup(:default) do
    :persistent_term.get(@default_key, nil)
  end

  def lookup(repo) do
    :persistent_term.get(repo_key(repo), nil)
  end

  @impl GenServer
  def init(options) do
    case validate_options(options) do
      {:ok, repos, retry_interval} ->
        Process.flag(:trap_exit, true)
        state = %{repos: repos, loaded: %{}, retry_interval: retry_interval, failed: MapSet.new()}
        {:ok, state, {:continue, {:load, repos}}}

      {:error, exception} ->
        {:stop, exception}
    end
  end

  @impl GenServer
  def handle_continue({:load, repos}, state) do
    {:noreply, load_repos(repos, state)}
  end

  @impl GenServer
  def handle_info({:retry, repos}, state) do
    {:noreply, load_repos(repos, state)}
  end

  def handle_info(_message, state) do
    {:noreply, state}
  end

  @impl GenServer
  def terminate(_reason, state) do
    for repo <- Map.keys(state.loaded) do
      :persistent_term.erase(repo_key(repo))
    end

    :persistent_term.erase(@default_key)
    :ok
  end

  @doc """
  Queries a repo for the locales of the ICU collations its server
  offers.

  The locales are those `Localize.Ecto.Collation.collation_for/2`
  matches against: BCP 47 identifiers without the `-x-icu` suffix,
  leaving out the few that carry a `-u-` extension (such as
  `en-US-u-va-posix`), since resolution adds the collation keywords of
  the requested locale itself.

  ### Arguments

  * `repo` is a started `Ecto.Repo` for a PostgreSQL database.

  ### Returns

  * `{:ok, locales}` where `locales` is a list of locale strings, or

  * `{:error, exception}` if the repo is not running or the query
    fails.

  ### Examples

      iex> {:ok, locales} = Localize.Ecto.Collation.Inventory.query_locales(Localize.Ecto.TestRepo)
      iex> "de" in locales
      true

  """
  @spec query_locales(Ecto.Repo.t()) :: {:ok, [String.t()]} | {:error, Exception.t()}
  def query_locales(repo) do
    with :ok <- ensure_running(repo),
         {:ok, sql} <- collations_sql(repo),
         {:ok, %{rows: rows}} <- repo.query(sql, []) do
      {:ok, sorted_locales(plain_locales(rows))}
    end
  end

  defp validate_options(options) when is_list(options) do
    with {:ok, repos} <- option_repos(options),
         {:ok, retry_interval} <- option_retry_interval(options) do
      {:ok, repos, retry_interval}
    end
  end

  defp validate_options(options) do
    {:error,
     ArgumentError.exception("expected a keyword list of options, got: #{inspect(options)}")}
  end

  defp option_repos(options) do
    case {Keyword.get(options, :repo), Keyword.get(options, :repos)} do
      {repo, nil} when is_atom(repo) and not is_nil(repo) ->
        {:ok, [repo]}

      {nil, [_ | _] = repos} ->
        repos_list(repos)

      _other ->
        {:error,
         ArgumentError.exception("expected one of :repo or :repos, got: #{inspect(options)}")}
    end
  end

  defp repos_list(repos) do
    if Enum.all?(repos, &(is_atom(&1) and not is_nil(&1))) do
      {:ok, Enum.uniq(repos)}
    else
      {:error,
       ArgumentError.exception(
         "expected :repos to be a list of repo modules, got: #{inspect(repos)}"
       )}
    end
  end

  defp option_retry_interval(options) do
    case Keyword.get(options, :retry_interval, @default_retry_interval) do
      interval when is_integer(interval) and interval > 0 ->
        {:ok, interval}

      other ->
        {:error,
         ArgumentError.exception(
           "expected :retry_interval to be a positive integer, got: #{inspect(other)}"
         )}
    end
  end

  defp load_repos(repos, %{loaded: loaded_before} = state) do
    state = Enum.reduce(repos, state, &load_repo/2)

    case Enum.filter(repos, &MapSet.member?(state.failed, &1)) do
      [] -> :ok
      failed -> Process.send_after(self(), {:retry, failed}, state.retry_interval)
    end

    if map_size(state.loaded) > map_size(loaded_before) do
      publish_default(state)
    end

    state
  end

  defp load_repo(repo, state) do
    case query_locales(repo) do
      {:ok, locales} ->
        :persistent_term.put(repo_key(repo), {make_ref(), locales})
        log_collation_drift(repo)

        %{
          state
          | loaded: Map.put(state.loaded, repo, locales),
            failed: MapSet.delete(state.failed, repo)
        }

      {:error, exception} ->
        log_failure(repo, exception, state)
        %{state | failed: MapSet.put(state.failed, repo)}
    end
  end

  # A repo that keeps failing is logged once, not on every retry.
  defp log_failure(repo, exception, state) do
    if not MapSet.member?(state.failed, repo) do
      Logger.warning(
        "Localize.Ecto.Collation.Inventory could not read the collations of #{inspect(repo)}, " <>
          "using the bundled list until it can: #{Exception.message(exception)}"
      )
    end
  end

  # PostgreSQL warns of a collation version mismatch in its server log
  # and in a notice that Postgrex keeps in the query result and Ecto
  # never logs, so an application would otherwise not hear of it.
  defp log_collation_drift(repo) do
    case collation_drift(repo) do
      {:ok, []} ->
        :ok

      {:ok, drift} ->
        Logger.warning(collation_drift_message(repo, drift))

      {:error, exception} ->
        Logger.warning(
          "Localize.Ecto.Collation.Inventory could not check the collation versions of " <>
            "#{inspect(repo)}: #{Exception.message(exception)}"
        )
    end
  end

  defp collation_drift(repo) do
    with {:ok, drift} <- Audit.collation_drift(repo),
         {:ok, database_drift} <- Audit.database_collation_drift(repo) do
      {:ok, drift ++ List.wrap(database_drift)}
    end
  end

  defp collation_drift_message(repo, drift) do
    collations = Enum.map(drift, &drifted_collation/1)
    statements = Enum.flat_map(drift, &Audit.remediation_sql/1)

    "#{inspect(repo)} has #{collation_count(length(drift))} whose recorded version " <>
      "differs from the collation library its server now links: " <>
      Enum.join(collations, "; ") <>
      ". Indexes built with them may miss rows or admit duplicates until they are " <>
      "rebuilt. Run:\n" <>
      Enum.map_join(statements, "\n", &"  #{&1};")
  end

  defp collation_count(1) do
    "1 collation"
  end

  defp collation_count(count) do
    "#{count} collations"
  end

  defp drifted_collation(%{database: _database} = drift) do
    "the database default #{drift.collation}, recorded #{drift.stored_version}, " <>
      "actual #{drift.actual_version}"
  end

  defp drifted_collation(drift) do
    "#{drift.schema}.#{drift.name}, recorded #{drift.stored_version}, " <>
      "actual #{drift.actual_version}"
  end

  # The default inventory is the locales every loaded repo offers, in the
  # order of the first loaded repo, so a collation resolved without a
  # :repo option exists on each of them.
  defp publish_default(%{loaded: loaded} = state) when map_size(loaded) > 0 do
    [first | rest] = Enum.filter(state.repos, &Map.has_key?(loaded, &1))
    others = Enum.map(rest, &MapSet.new(Map.fetch!(loaded, &1)))

    locales =
      Enum.filter(Map.fetch!(loaded, first), fn locale ->
        Enum.all?(others, &MapSet.member?(&1, locale))
      end)

    :persistent_term.put(@default_key, {make_ref(), locales})
  end

  defp publish_default(_state) do
    :ok
  end

  defp repo_key(repo) do
    {__MODULE__, :repo, repo}
  end

  # Also used by Localize.Ecto.Audit, so a check on a repo that is not
  # running returns an error rather than raising from repo.query/2.
  @doc false
  @spec ensure_running(term()) :: :ok | {:error, Exception.t()}
  def ensure_running(repo) when is_atom(repo) and not is_nil(repo) do
    if repo_module?(repo) and running?(repo) do
      :ok
    else
      {:error, RuntimeError.exception("#{inspect(repo)} is not a running Ecto repo")}
    end
  end

  def ensure_running(repo) do
    {:error, ArgumentError.exception("expected an Ecto repo module, got: #{inspect(repo)}")}
  end

  defp repo_module?(repo) do
    Code.ensure_loaded?(repo) and function_exported?(repo, :get_dynamic_repo, 0) and
      function_exported?(repo, :query, 2)
  end

  defp running?(repo) do
    dynamic_repo = repo.get_dynamic_repo()
    running = Ecto.Repo.all_running()

    dynamic_repo in running or GenServer.whereis(dynamic_repo) in running
  end

  defp collations_sql(repo) do
    case repo.query(@locale_column_sql, []) do
      {:ok, %{rows: [[column]]}} when is_map_key(@collations_sql, column) ->
        {:ok, Map.fetch!(@collations_sql, column)}

      {:ok, result} ->
        {:error, ArgumentError.exception("unexpected pg_collation column: #{inspect(result)}")}

      {:error, exception} ->
        {:error, exception}
    end
  end

  # Sorted as the bundled list is, byte by byte: the language match
  # breaks a tie in distance by list order, so `de` must come before
  # `de-DE` for a requested `de` to resolve to `de-x-icu`. The server's
  # own ORDER BY would follow its default collation.
  defp sorted_locales(locales) do
    Enum.sort(locales)
  end

  # The locales are read as language tags: an entry whose tag has a -u-
  # extension, or that is not a valid tag, is left out. Parsing alone
  # validates the subtags; Localize.LanguageTag.new/1 would also load
  # each language's likely subtags, which takes seconds over the whole
  # catalog.
  defp plain_locales(rows) do
    for [locale] <- rows, plain_locale?(locale) do
      locale
    end
  end

  defp plain_locale?(locale) when is_binary(locale) do
    case Localize.LanguageTag.parse(locale) do
      {:ok, %Localize.LanguageTag{locale: u_extension}} -> map_size(u_extension) == 0
      {:error, _exception} -> false
    end
  end

  defp plain_locale?(_locale) do
    false
  end
end
