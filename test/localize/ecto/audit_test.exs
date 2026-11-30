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
      assert Audit.collation_drift(TestRepo) == []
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

      assert [entry] = Audit.collation_drift(TestRepo)
      assert entry.name == "audit_drift"
      assert entry.stored_version == "0.0"
      assert entry.actual_version != "0.0"
      assert "audit_words_idx" in entry.indexes

      assert Audit.remediation_sql(entry) == [
               ~s[REINDEX INDEX "audit_words_idx"],
               ~s[ALTER COLLATION "audit_drift" REFRESH VERSION]
             ]
    after
      TestRepo.query!("drop table if exists audit_words", [])
      TestRepo.query!("drop collation if exists audit_drift", [])
    end
  end

  describe "database_collation_drift/1" do
    test "reports no drift on a healthy database" do
      assert Audit.database_collation_drift(TestRepo) == nil
    end
  end

  describe "unicode_versions/1" do
    test "reports server and application versions" do
      versions = Audit.unicode_versions(TestRepo)

      assert is_binary(versions.server.postgres)
      assert is_binary(versions.application.cldr)
      assert is_boolean(versions.drift?)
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
      audit = Audit.timezone_audit(TestRepo)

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
      refute "Etc/Unknown" in Audit.timezone_audit(TestRepo).unknown_to_server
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
  end
end
