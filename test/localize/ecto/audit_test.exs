defmodule Localize.Ecto.AuditTest do
  # Reads server-global catalog state, so not async with the DDL in
  # the integration suite.
  use ExUnit.Case, async: false

  alias Localize.Ecto.Audit
  alias Localize.Ecto.Collation
  alias Localize.Ecto.Collation.Inventory
  alias Localize.Ecto.TestRepo

  doctest Localize.Ecto.Audit

  describe "collation_drift/1" do
    test "reports no drift on a healthy database" do
      # A freshly created database records current collation versions,
      # so drift only appears after an ICU upgrade — the healthy path
      # is what CI can assert.
      assert Audit.collation_drift(TestRepo) == {:ok, []}
    end

    test "returns an error for a repo that is not running" do
      assert {:error, %RuntimeError{}} = Audit.collation_drift(Localize.Ecto.NotARepo)
    end

    test "returns an error for a value that is not a repo" do
      assert {:error, %ArgumentError{}} = Audit.collation_drift("MyApp.Repo")
    end

    test "detects an artificially drifted collation with its indexes" do
      TestRepo.query!(
        "create collation audit_drift (provider = icu, locale = 'de')",
        []
      )

      TestRepo.query!("create table audit_words (word text collate \"audit_drift\")", [])
      TestRepo.query!("create index audit_words_idx on audit_words (word)", [])

      # Backdate the recorded version to simulate an ICU upgrade.
      TestRepo.query!(
        "update pg_collation set collversion = '0.0' where collname = 'audit_drift'",
        []
      )

      assert {:ok, [entry]} = Audit.collation_drift(TestRepo)
      assert entry.schema == "public"
      assert entry.name == "audit_drift"
      assert entry.stored_version == "0.0"
      assert entry.actual_version != "0.0"
      assert entry.indexes == ["public.audit_words_idx"]

      assert Audit.remediation_sql(entry) == [
               "REINDEX INDEX public.audit_words_idx",
               ~s[ALTER COLLATION "public"."audit_drift" REFRESH VERSION]
             ]
    after
      TestRepo.query!("drop table if exists audit_words", [])
      TestRepo.query!("drop collation if exists audit_drift", [])
    end

    test "qualifies each index with its schema, so same-named indexes stay apart" do
      TestRepo.query!("create schema audit_tenant", [])

      TestRepo.query!(
        "create collation audit_tenant.audit_drift (provider = icu, locale = 'de')",
        []
      )

      for schema <- ["public", "audit_tenant"] do
        TestRepo.query!("create table #{schema}.audit_words (word text)", [])

        TestRepo.query!(
          ~s[create index "Audit Words" on #{schema}.audit_words ] <>
            ~s[(word collate audit_tenant.audit_drift)],
          []
        )
      end

      TestRepo.query!(
        "update pg_collation set collversion = '0.0' where collname = 'audit_drift'",
        []
      )

      assert {:ok, [entry]} = Audit.collation_drift(TestRepo)
      assert entry.schema == "audit_tenant"
      assert entry.indexes == [~s[audit_tenant."Audit Words"], ~s[public."Audit Words"]]

      assert Audit.remediation_sql(entry) == [
               ~s[REINDEX INDEX audit_tenant."Audit Words"],
               ~s[REINDEX INDEX public."Audit Words"],
               ~s[ALTER COLLATION "audit_tenant"."audit_drift" REFRESH VERSION]
             ]

      # The statements run as given.
      for sql <- Audit.remediation_sql(entry) do
        TestRepo.query!(sql, [])
      end

      assert Audit.collation_drift(TestRepo) == {:ok, []}
    after
      TestRepo.query!("drop table if exists public.audit_words", [])
      TestRepo.query!("drop schema if exists audit_tenant cascade", [])
    end
  end

  describe "database_collation_drift/1" do
    test "reports no drift on a healthy database" do
      assert Audit.database_collation_drift(TestRepo) == {:ok, nil}
    end

    test "returns an error for a repo that is not running" do
      assert {:error, %RuntimeError{}} = Audit.database_collation_drift(Localize.Ecto.NotARepo)
    end
  end

  describe "unicode_versions/1" do
    test "reports server and application versions" do
      {:ok, versions} = Audit.unicode_versions(TestRepo)

      assert is_binary(versions.server.postgres)
      assert is_binary(versions.application.cldr)
      assert is_boolean(versions.drift?)
    end

    test "takes the application's Unicode version from Localize's collation data" do
      {:ok, versions} = Audit.unicode_versions(TestRepo)

      assert versions.application.unicode == Localize.Collation.unicode_version()
    end

    # PostgreSQL writes "18.0" where Localize writes "18.0.0"; the two are
    # one version, so drift? compares the parts without trailing zeros.
    test "drift? ignores trailing zero parts" do
      {:ok, versions} = Audit.unicode_versions(TestRepo)
      server = versions.server.icu_unicode

      if is_nil(server) do
        refute versions.drift?
      else
        [major, minor | _] = String.split(versions.application.unicode, ".")
        same? = server in ["#{major}.#{minor}", versions.application.unicode]
        assert versions.drift? == not same?
      end
    end

    test "returns an error for a repo that is not running" do
      assert {:error, %RuntimeError{}} = Audit.unicode_versions(Localize.Ecto.NotARepo)
    end
  end

  describe "inventory_drift/1" do
    test "the server has every bundled collation locale" do
      # The bundled list is kept at the oldest supported ICU inventory.
      assert {:ok, %{missing_from_server: []}} = Audit.inventory_drift(TestRepo)
    end

    test "reports the server's collation locales the bundled list lacks" do
      {:ok, server_locales} = Inventory.query_locales(TestRepo)
      {:ok, drift} = Audit.inventory_drift(TestRepo)

      # With nothing missing from the server, the server's list is the
      # bundled list and these.
      assert drift.missing_from_server == []
      assert drift.missing_from_bundled == Enum.sort(drift.missing_from_bundled)

      assert length(drift.missing_from_bundled) ==
               length(server_locales) - length(Collation.known_collations())
    end

    test "reports whether an inventory has loaded the repo" do
      assert {:ok, %{inventory_loaded?: false}} = Audit.inventory_drift(TestRepo)

      pid = start_supervised!({Inventory, repo: TestRepo})
      :sys.get_state(pid)

      assert {:ok, %{inventory_loaded?: true}} = Audit.inventory_drift(TestRepo)
    end

    test "returns an error for a repo that is not running" do
      assert {:error, %RuntimeError{}} = Audit.inventory_drift(Localize.Ecto.NotARepo)
    end
  end

  describe "timezone_audit/1" do
    test "the application zone inventory is known to the server" do
      {:ok, audit} = Audit.timezone_audit(TestRepo)

      # Both inventories track IANA; dozens of drift entries can
      # appear when the server's tzdata lags CLDR (CI containers
      # often trail by a release), but wholesale divergence means a
      # broken inventory on one side. Bound the drift at 10% of the
      # application inventory.
      application_zones = length(Localize.DateTime.Timezone.known_timezones())
      assert length(audit.unknown_to_server) < div(application_zones, 10)
      assert is_list(audit.unknown_to_application)
    end

    # CLDR's placeholder zone is no IANA zone, so no server has it.
    test "never reports CLDR's Etc/Unknown placeholder" do
      {:ok, audit} = Audit.timezone_audit(TestRepo)
      refute "Etc/Unknown" in audit.unknown_to_server
    end

    test "returns an error for a repo that is not running" do
      assert {:error, %RuntimeError{}} = Audit.timezone_audit(Localize.Ecto.NotARepo)
    end
  end

  describe "report/1" do
    test "combines the audits" do
      report = Audit.report(TestRepo)

      assert Map.has_key?(report, :collation_drift)
      assert Map.has_key?(report, :unicode_versions)
      assert %{missing_from_server: []} = report.inventory_drift
      assert is_boolean(report.ok?)
    end

    # A Unicode gap between the server's ICU and the application's CLDR
    # is a warning, not a failure: ok? depends on collation drift and
    # unknown time zones alone, whatever the two Unicode versions are.
    test "ok? does not depend on a Unicode version gap" do
      report = Audit.report(TestRepo)

      assert report.ok? ==
               (report.collation_drift == [] and is_nil(report.database_collation_drift) and
                  report.timezone_audit.unknown_to_server == [])
    end

    test "carries each check's error, and is not ok, for a repo that is not running" do
      report = Audit.report(Localize.Ecto.NotARepo)

      for check <- [
            :collation_drift,
            :database_collation_drift,
            :unicode_versions,
            :inventory_drift,
            :timezone_audit
          ] do
        assert {:error, %RuntimeError{}} = Map.fetch!(report, check)
      end

      refute report.ok?
    end
  end
end
