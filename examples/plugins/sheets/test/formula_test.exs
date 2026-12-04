defmodule Plugins.Sheets.FormulaTest do
  use ExUnit.Case, async: true

  alias Plugins.Sheets.Formula

  defp eval(cells), do: Formula.evaluate(cells)
  defp d(text), do: Decimal.new(text)

  describe "numbers" do
    test "plain and comma-grouped numbers parse; anything else is text" do
      assert {:ok, n} = Formula.parse_number("1,200")
      assert Decimal.equal?(n, d("1200"))
      assert {:ok, n} = Formula.parse_number(" -12,345.5 ")
      assert Decimal.equal?(n, d("-12345.5"))
      assert {:ok, n} = Formula.parse_number("80")
      assert Decimal.equal?(n, d("80"))

      for text <- ["1,20", "12,00,000", "1.200,5", "1e3", "abc", "", "1,2345", ","] do
        assert Formula.parse_number(text) == :error, text
      end

      assert {:text, "Rent"} = Formula.parse("Rent")
      assert {:number, _} = Formula.parse("1,200")
      assert :empty = Formula.parse("   ")
    end

    test "decimals add exactly and display with comma separators" do
      results = eval(%{"A1" => "0.1", "A2" => "0.2", "A3" => "=SUM(A1:A2)"})
      assert {:sum, total, "A1:A2"} = results["A3"]
      assert Formula.plain(total) == "0.3"
      assert Formula.grouped(d("1325")) == "1,325"
      assert Formula.grouped(d("-1234567.25")) == "-1,234,567.25"
      assert Formula.grouped(d("999")) == "999"
    end
  end

  describe "=SUM" do
    test "adds the numbers in a range, comma-grouped input included" do
      results =
        eval(%{"B2" => "1,200", "B3" => "80", "B4" => "45", "B7" => "=SUM(B2:B6)"})

      assert {:sum, total, "B2:B6"} = results["B7"]
      assert Formula.grouped(total) == "1,325"
      assert Formula.describe("B7", results["B7"]) == "B7, sum of B2 to B6, 1,325"
    end

    test "skips text and empty cells inside the range" do
      results = eval(%{"B2" => "1200", "B3" => "Power", "B5" => "5", "B7" => "=SUM(B2:B6)"})
      assert {:sum, total, _} = results["B7"]
      assert Formula.plain(total) == "1205"
    end

    test "accepts a reversed range, a single cell, lower case and spaces" do
      results =
        eval(%{
          "A1" => "2",
          "A2" => "3",
          "C1" => "=sum( a2 : a1 )",
          "C2" => "=SUM(A2)"
        })

      assert {:sum, total, "A1:A2"} = results["C1"]
      assert Formula.plain(total) == "5"
      assert {:sum, single, "A2"} = results["C2"]
      assert Formula.plain(single) == "3"
    end

    test "includes another SUM's result" do
      results = eval(%{"A1" => "1", "A2" => "=SUM(A1)", "A3" => "=SUM(A1:A2)"})
      assert {:sum, total, _} = results["A3"]
      assert Formula.plain(total) == "2"
    end
  end

  describe "errors" do
    test "a range outside the sheet" do
      results = eval(%{"B7" => "=SUM(B2:Z99)"})
      assert {:error, "Range B2:Z99 is outside the sheet (A1 to H20).", nil} = results["B7"]
      assert Formula.display(results["B7"]) == "Error"

      assert {:error, "Range A0:A3 is outside the sheet (A1 to H20).", _} =
               eval(%{"B1" => "=SUM(A0:A3)"})["B1"]

      assert {:error, "Range A1:A21 is outside the sheet (A1 to H20).", _} =
               eval(%{"B1" => "=SUM(A1:A21)"})["B1"]
    end

    test "a formula that includes its own cell" do
      assert {:error, "B7 can't include itself.", "B2:B7"} =
               eval(%{"B2" => "1", "B7" => "=SUM(B2:B7)"})["B7"]
    end

    test "two formulas that include each other" do
      results = eval(%{"A1" => "=SUM(B1)", "B1" => "=SUM(A1)"})
      assert {:error, _, _} = results["A1"]
      assert {:error, _, _} = results["B1"]
    end

    test "an incomplete formula" do
      for raw <- ["=SUM(B2", "=SUM(", "=SUM()", "=SUM(B2:)", "=", "=SU", "=SUM", "=SUM(B2:B6"] do
        assert {:error, "This formula isn't complete.", nil} = eval(%{"B7" => raw})["B7"], raw
      end
    end

    test "any function but SUM" do
      for raw <- ["=AVERAGE(B2:B6)", "=MAX(B2)", "=1+2", "=B2"] do
        assert {:error, "Only SUM works in this version.", nil} = eval(%{"B7" => raw})["B7"],
               raw
      end
    end

    test "an Error inside a range makes the sum an Error" do
      results = eval(%{"A1" => "=AVERAGE(B1)", "A2" => "=SUM(A1)"})
      assert {:error, "A1 can't be computed.", "A1"} = results["A2"]
    end
  end
end
