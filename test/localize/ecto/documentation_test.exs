defmodule Localize.Ecto.DocumentationTest do
  # The README and the Audit docs show sample output containing the
  # CLDR version and the Unicode version of Localize's collation data,
  # which come from the localize dependency and move with it. Both have
  # gone stale unnoticed between releases, so they are asserted rather
  # than reviewed by eye.
  use ExUnit.Case, async: true

  @cldr_version to_string(Localize.version())
  @unicode_version Localize.Collation.unicode_version()

  test "the CLDR and Unicode versions in the README sample output are current" do
    readme = File.read!(Path.join(__DIR__, "../../../README.md"))

    assert readme =~ "Application: CLDR #{@cldr_version}, Unicode #{@unicode_version}\n",
           """
           README.md shows a stale CLDR or Unicode version in the \
           `mix localize.ecto.audit` sample output. localize now reports \
           CLDR #{@cldr_version} and Unicode #{@unicode_version}.
           """
  end

  test "the CLDR and Unicode versions in the Audit docs are current" do
    {:docs_v1, _, _, _, _, _, docs} = Code.fetch_docs(Localize.Ecto.Audit)

    {_, _, _, %{"en" => doc}, _} =
      Enum.find(docs, fn {{_kind, name, arity}, _, _, _, _} ->
        {name, arity} == {:unicode_versions, 1}
      end)

    assert doc =~ ~s|cldr: "#{@cldr_version}", unicode: "#{@unicode_version}"|,
           """
           The unicode_versions/1 example in lib/localize/ecto/audit.ex shows a \
           stale CLDR or Unicode version. localize now reports CLDR \
           #{@cldr_version} and Unicode #{@unicode_version}.
           """
  end
end
