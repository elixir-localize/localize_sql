defmodule Localize.Ecto.Collation.InventoryTest do
  # The inventory is one named process with node-wide state, read by
  # every resolution, so these tests run alone.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Localize.Ecto.Collation
  alias Localize.Ecto.Collation.Inventory
  alias Localize.Ecto.TestRepo

  doctest Localize.Ecto.Collation.Inventory

  # Locales the server offers that the bundled snapshot lacks; empty
  # when the server's ICU is no newer than the snapshot's.
  defp newer_locales do
    {:ok, server_locales} = Inventory.query_locales(TestRepo)
    server_locales -- Collation.known_collations()
  end

  defp start_inventory(options) do
    pid = start_supervised!({Inventory, options})
    # Waits until the inventory has read its repos.
    :sys.get_state(pid)
    pid
  end

  describe "query_locales/1" do
    test "returns the server's ICU collation locales" do
      assert {:ok, locales} = Inventory.query_locales(TestRepo)
      assert "de" in locales
      assert "zh-Hant-TW" in locales
      assert "und" in locales
    end

    test "sorts the locales as the bundled list is sorted" do
      {:ok, locales} = Inventory.query_locales(TestRepo)
      assert locales == Enum.sort(locales)
    end

    test "leaves out the locales that carry a -u- extension" do
      {:ok, locales} = Inventory.query_locales(TestRepo)

      for locale <- locales do
        assert {:ok, %Localize.LanguageTag{locale: u_extension}} =
                 Localize.LanguageTag.parse(locale)

        assert map_size(u_extension) == 0
      end
    end

    test "returns an error for a repo that is not running" do
      assert {:error, %RuntimeError{}} = Inventory.query_locales(Localize.Ecto.NotARepo)
    end

    test "returns an error for a value that is not a repo" do
      assert {:error, %ArgumentError{}} = Inventory.query_locales("TestRepo")
      assert {:error, %ArgumentError{}} = Inventory.query_locales(nil)
    end
  end

  describe "start_link/1" do
    test "refuses options without a repo" do
      assert {:error, {%ArgumentError{}, _child}} = start_supervised({Inventory, []})
      assert {:error, {%ArgumentError{}, _child}} = start_supervised({Inventory, repos: []})
      assert {:error, {%ArgumentError{}, _child}} = start_supervised({Inventory, repo: "Repo"})
    end

    test "refuses both :repo and :repos" do
      assert {:error, {%ArgumentError{}, _child}} =
               start_supervised({Inventory, repo: TestRepo, repos: [TestRepo]})
    end

    test "refuses a retry interval that is not a positive integer" do
      assert {:error, {%ArgumentError{}, _child}} =
               start_supervised({Inventory, repo: TestRepo, retry_interval: 0})
    end
  end

  describe "a host-owned inventory" do
    test "loads the repo's collations" do
      start_inventory(repo: TestRepo)

      assert Inventory.locales(TestRepo) == Inventory.query_locales(TestRepo)
      assert Inventory.locales() == Inventory.query_locales(TestRepo)
    end

    test "resolves against the server's collations" do
      start_inventory(repo: TestRepo)
      {:ok, server_locales} = Inventory.query_locales(TestRepo)

      for locale <- ["de-DE", "zh-TW", "sr-Latn", "und", "en-GB", "pt" | newer_locales()] do
        assert Collation.collation_for(locale) ==
                 Collation.collation_for(locale, available: server_locales)

        assert Collation.collation_for(locale, repo: TestRepo) ==
                 Collation.collation_for(locale, available: server_locales)
      end
    end

    test "resolves a locale the bundled list lacks to its own collation" do
      case newer_locales() do
        [] ->
          :ok

        [locale | _rest] ->
          refute Collation.collation_for(locale) == {:ok, locale <> "-x-icu"}
          start_inventory(repo: TestRepo)
          assert Collation.collation_for(locale) == {:ok, locale <> "-x-icu"}
      end
    end

    test "keeps the collation keywords of the requested locale" do
      start_inventory(repo: TestRepo)

      assert Collation.collation_for("de-u-co-phonebk") == {:ok, "de-u-co-phonebk-x-icu"}
      assert Collation.collation_for("en-u-kn-true") == {:ok, "en-u-kn-true-x-icu"}
    end

    test "is removed when the inventory stops" do
      start_inventory(repo: TestRepo)
      assert {:ok, _locales} = Inventory.locales()

      stop_supervised!(Inventory)

      assert Inventory.locales() == :error
      assert Inventory.locales(TestRepo) == :error
      assert Collation.collation_for("de-DE") == {:ok, "de-x-icu"}
    end
  end

  describe "several repos" do
    test "a repo that cannot be read leaves the others loaded and is logged once" do
      log =
        capture_log(fn ->
          start_inventory(repos: [Localize.Ecto.NotARepo, TestRepo], retry_interval: 60_000)
        end)

      assert log =~ "Localize.Ecto.NotARepo"
      assert Inventory.locales(Localize.Ecto.NotARepo) == :error
      assert Inventory.locales() == Inventory.query_locales(TestRepo)
    end

    test "a repo whose inventory is not loaded resolves against the bundled list" do
      capture_log(fn ->
        start_inventory(repos: [Localize.Ecto.NotARepo, TestRepo], retry_interval: 60_000)
      end)

      for locale <- ["de-DE", "zh-TW" | newer_locales()] do
        assert Collation.collation_for(locale, repo: Localize.Ecto.NotARepo) ==
                 Collation.collation_for(locale, available: Collation.known_collations())
      end
    end

    test "retries a repo that could not be read" do
      log =
        capture_log(fn ->
          pid = start_inventory(repos: [Localize.Ecto.NotARepo], retry_interval: 10)
          Process.sleep(50)
          :sys.get_state(pid)
        end)

      # Logged on the first failure only, not on every retry.
      assert length(String.split(log, "could not read the collations")) == 2
      assert Inventory.locales() == :error
    end
  end

  describe "collation version drift" do
    test "logs nothing for a healthy database" do
      log = capture_log(fn -> start_inventory(repo: TestRepo) end)
      refute log =~ "recorded version differs"
    end

    test "logs each drifted collation and the statements that rebuild its indexes" do
      TestRepo.query!("create collation inventory_drift (provider = icu, locale = 'de')", [])
      TestRepo.query!("create table inventory_words (word text collate inventory_drift)", [])
      TestRepo.query!("create index inventory_words_idx on inventory_words (word)", [])

      # Backdate the recorded version to simulate an ICU upgrade.
      TestRepo.query!(
        "update pg_collation set collversion = '0.0' where collname = 'inventory_drift'",
        []
      )

      log = capture_log(fn -> start_inventory(repo: TestRepo) end)

      assert log =~ "Localize.Ecto.TestRepo has 1 collation whose recorded version differs"
      assert log =~ "public.inventory_drift, recorded 0.0, actual "
      assert log =~ "  REINDEX INDEX public.inventory_words_idx;"
      assert log =~ ~s[  ALTER COLLATION "public"."inventory_drift" REFRESH VERSION;]

      # The drift check does not stop the inventory loading.
      assert {:ok, [_ | _]} = Inventory.locales(TestRepo)
    after
      TestRepo.query!("drop table if exists inventory_words", [])
      TestRepo.query!("drop collation if exists inventory_drift", [])
    end
  end
end
