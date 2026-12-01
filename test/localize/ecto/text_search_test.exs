defmodule Localize.Ecto.TextSearchTest do
  use ExUnit.Case, async: true

  alias Localize.Ecto.TextSearch

  doctest Localize.Ecto.TextSearch

  describe "config_for/2" do
    test "resolves by language subtag" do
      assert TextSearch.config_for("de") == {:ok, "german"}
      assert TextSearch.config_for("de-AT") == {:ok, "german"}
      assert TextSearch.config_for("pt-BR") == {:ok, "portuguese"}
      assert TextSearch.config_for("nn") == {:ok, "norwegian"}
    end

    test "falls back to simple for languages without a stemmer" do
      assert TextSearch.config_for("ja") == {:ok, "simple"}
      assert TextSearch.config_for("zh-Hant-TW") == {:ok, "simple"}
      assert TextSearch.config_for("und") == {:ok, "simple"}
    end

    test "restricts to an available list" do
      assert TextSearch.config_for("de", available: ["english", "simple"]) == {:ok, "simple"}
      assert TextSearch.config_for("de", available: ["german"]) == {:ok, "german"}
    end

    test "returns an error for an invalid locale" do
      assert {:error, %Localize.InvalidLocaleError{}} = TextSearch.config_for("zzzz")
    end
  end

  describe "config_for!/2" do
    test "raises for an invalid locale" do
      assert_raise Localize.InvalidLocaleError, fn -> TextSearch.config_for!("zzzz") end
    end
  end

  describe "resolve_or_simple/1" do
    test "resolves a valid locale as config_for!/2 does" do
      for locale <- ["de-AT", "pt-BR", "ja", :fr, "und"] do
        assert TextSearch.resolve_or_simple(locale) == TextSearch.config_for!(locale)
      end
    end

    test "resolves a locale that is not valid to simple" do
      for locale <- [nil, "", :"", "xx-INVALID!", %{"locale" => "en"}, 42, ["en"]] do
        assert TextSearch.resolve_or_simple(locale) == "simple", inspect(locale)
      end
    end

    test "uses a configuration name given directly, and refuses one that is not a string" do
      assert TextSearch.resolve_or_simple(config: "english_unaccent") == "english_unaccent"
      assert TextSearch.resolve_or_simple(config: 42) == "simple"
      assert TextSearch.resolve_or_simple(config: "") == "simple"
    end

    test "resolves the current locale for empty options or a nil configuration" do
      assert TextSearch.resolve_or_simple([]) == "english"
      assert TextSearch.resolve_or_simple(config: nil) == "english"
      assert TextSearch.resolve_or_simple(available: ["simple"]) == "simple"
    end
  end
end
