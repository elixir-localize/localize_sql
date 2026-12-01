defmodule Localize.EctoTest do
  use ExUnit.Case, async: true

  import Ecto.Query
  import Localize.Ecto

  doctest Localize.Ecto

  defp to_sql(query) do
    {query, _cast_params, _dump_params} =
      Ecto.Adapter.Queryable.plan_query(:all, Ecto.Adapters.Postgres, query)

    IO.iodata_to_binary(Ecto.Adapters.Postgres.Connection.all(query))
  end

  describe "collate/2" do
    test "emits a COLLATE clause with the quoted collation name" do
      query = from p in "products", order_by: collate(p.name, "sv"), select: p.name

      assert to_sql(query) =~ ~s[ORDER BY p0."name" COLLATE "sv-x-icu"]
    end

    test "accepts a pinned runtime locale" do
      locale = "de-DE"
      query = from p in "products", order_by: collate(p.name, ^locale), select: p.name

      assert to_sql(query) =~ ~s[COLLATE "de-x-icu"]
    end

    test "accepts a validated language tag" do
      {:ok, language_tag} = Localize.validate_locale("fr-CA")
      query = from p in "products", order_by: collate(p.name, ^language_tag), select: p.name

      assert to_sql(query) =~ ~s[COLLATE "fr-CA-x-icu"]
    end

    test "collates in select expressions" do
      query = from p in "products", select: collate(p.name, "nb")

      assert to_sql(query) =~ ~s[SELECT p0."name" COLLATE "nb-x-icu"]
    end

    test "collates in where expressions" do
      query = from p in "products", where: collate(p.name, "tr") == "istanbul", select: p.id

      assert to_sql(query) =~ ~s[WHERE (p0."name" COLLATE "tr-x-icu" = 'istanbul')]
    end

    test "uses a collation name given directly" do
      query =
        from p in "products",
          order_by: collate(p.name, collation: "german_phonebook"),
          select: p.name

      assert to_sql(query) =~ ~s[COLLATE "german_phonebook"]
    end

    test "accepts pinned runtime options" do
      options = [collation: "german_phonebook"]
      query = from p in "products", order_by: collate(p.name, ^options), select: p.name

      assert to_sql(query) =~ ~s[COLLATE "german_phonebook"]
    end

    test "resolves a -u-co- locale to its keyword collation name" do
      query =
        from p in "products",
          order_by: collate(p.name, "de-u-co-phonebk"),
          select: p.name

      assert to_sql(query) =~ ~s[COLLATE "de-u-co-phonebk-x-icu"]
    end

    test "collates a comparison" do
      query = from p in "products", where: collate(p.name < p.brand, "de"), select: p.id

      assert to_sql(query) =~ ~s[WHERE (p0."name" < p0."brand" COLLATE "de-x-icu")]
    end

    test "collates comparisons for every operator" do
      for {operator, sql} <- [
            {quote(do: p.a < p.b), "<"},
            {quote(do: p.a > p.b), ">"},
            {quote(do: p.a <= p.b), "<="},
            {quote(do: p.a >= p.b), ">="},
            {quote(do: p.a == p.b), "="},
            {quote(do: p.a != p.b), "<>"}
          ] do
        {query, _} =
          Code.eval_quoted(
            quote do
              import Ecto.Query
              import Localize.Ecto
              from p in "products", select: collate(unquote(operator), "sv")
            end
          )

        assert to_sql(query) =~ ~s[p0."a" #{sql} p0."b" COLLATE "sv-x-icu"]
      end
    end

    test "collates a comparison in a select expression" do
      query = from p in "products", select: collate(p.name < p.brand, "de")

      assert to_sql(query) =~ ~s[SELECT p0."name" < p0."brand" COLLATE "de-x-icu"]
    end

    test "resolves an invalid locale to the root collation when the query is built" do
      query = from p in "products", order_by: collate(p.name, "zzzz"), select: p.name

      assert to_sql(query) =~ ~s[COLLATE "und-x-icu"]
    end
  end

  describe "collate/1" do
    test "resolves the collation from the current locale" do
      {:ok, _} = Localize.put_locale("da")
      query = from p in "products", order_by: collate(p.name), select: p.name

      assert to_sql(query) =~ ~s[COLLATE "da-x-icu"]
    after
      Localize.put_locale("en")
    end
  end

  describe "current-locale arities of the query helpers" do
    test "lower/1, upper/1 and initcap/1 use the current locale's collation" do
      {:ok, _} = Localize.put_locale("tr")

      lower_query = from p in "products", select: lower(p.name)
      upper_query = from p in "products", select: upper(p.name)
      initcap_query = from p in "products", select: initcap(p.name)

      assert to_sql(lower_query) =~ ~s[lower(p0."name" COLLATE "tr-x-icu")]
      assert to_sql(upper_query) =~ ~s[upper(p0."name" COLLATE "tr-x-icu")]
      assert to_sql(initcap_query) =~ ~s[initcap(p0."name" COLLATE "tr-x-icu")]
    after
      Localize.put_locale("en")
    end

    test "ts_match/2 resolves the configuration from the current locale" do
      {:ok, _} = Localize.put_locale("de")
      query = from p in "products", where: ts_match(p.name, "stuhl"), select: p.name

      assert to_sql(query) =~ "to_tsvector"
    after
      Localize.put_locale("en")
    end

    test "a pinned zone is accepted by at_time_zone/2" do
      zone = "ausyd"
      query = from p in "products", select: at_time_zone(p.inserted_at, ^zone)

      assert to_sql(query) =~ "AT TIME ZONE"
    end
  end

  describe "a locale that is not valid" do
    test "resolves to the root collation and the simple configuration" do
      for locale <- [nil, "", :"", "xx-INVALID!", %{"locale" => "en"}] do
        collated = from p in "products", order_by: collate(p.name, ^locale), select: p.name
        lowered = from p in "products", select: lower(p.name, ^locale)
        searched = from p in "products", where: ts_match(p.body, "chair", ^locale), select: p.id

        assert to_sql(collated) =~ ~s[COLLATE "und-x-icu"], inspect(locale)
        assert to_sql(lowered) =~ ~s[lower(p0."name" COLLATE "und-x-icu")], inspect(locale)
        assert to_sql(searched) =~ "to_tsvector", inspect(locale)
      end
    end
  end
end
