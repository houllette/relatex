defmodule Relatex.TypedParamsTest do
  use ExUnit.Case, async: true

  alias Relatex.{Error, Result}

  test "binds temporal, spatial, and vector results unchanged at every nesting level" do
    db = start_supervised!(Relatex)

    assert {:ok, %Result{rows: [values]}} =
             Relatex.query(db, """
             RETURN date('2024-02-29'), localtime('09:30:04.123456789'),
                    time('09:30:04.123456789-03:30'), localdatetime('2024-02-29T09:30:04'),
                    datetime('2024-02-29T09:30:04+01:00'),
                    datetime({year: 2024, month: 2, day: 29, timezone: 'Europe/Berlin'}),
                    duration('P1Y2M3DT4.123456789S'), point({x: 1.0, y: 2.0}),
                    point({longitude: 1.0, latitude: 2.0, height: 3.0}),
                    vector([1, -128, 127], 3, INTEGER8), vector([1.5, 0.0], 2, FLOAT32)
             """)

    [first | _] = values
    nested = %{"values" => values, "deep" => [%{"value" => first}, nil]}

    assert {:ok, %Result{rows: [[^first, ^nested]]}} =
             Relatex.query(db, "RETURN $top, $nested", %{"top" => first, "nested" => nested})
  end

  test "a named-zone datetime at a DST overlap can preserve its later offset via Cypher text" do
    db = start_supervised!(Relatex)
    text = "2024-11-03T01:30:00-05:00[America/New_York]"

    assert {:ok, %Result{rows: [[{:datetime, later}]]}} =
             Relatex.query(db, "RETURN datetime('2024-11-03T01:30:00-05:00[America/New_York]')")

    assert %{offset_seconds: -18_000, zone: "America/New_York"} = later

    assert {:ok, %Result{rows: [[{:datetime, earlier}, {:datetime, plain}, {:datetime, ^later}]]}} =
             Relatex.query(db, "RETURN $named, $fixed, datetime($text)", %{
               "named" => {:datetime, later},
               "fixed" => {:datetime, %{later | zone: ""}},
               "text" => text
             })

    assert earlier == %{later | offset_seconds: -14_400}
    assert plain == %{later | zone: ""}
  end

  test "uses the declared dtype and preserves signed 64-bit vector coordinates" do
    db = start_supervised!(Relatex)

    for {dtype, coordinates} <- [
          {"INTEGER8", [-128, 127]},
          {"INTEGER16", [-32_768, 32_767]},
          {"INTEGER32", [-2_147_483_648, 2_147_483_647]},
          {"INTEGER", [-9_223_372_036_854_775_808, 9_223_372_036_854_775_807]},
          {"FLOAT16", [1.5, -0.5]},
          {"BFLOAT16", [1.5, -0.5]},
          {"FLOAT32", [1.5, -0.5]},
          {"FLOAT", [1.1, -0.1]}
        ] do
      value = {:vector, %{dtype: dtype, coordinates: coordinates}}
      assert {:ok, %Result{rows: [[^value]]}} = Relatex.query(db, "RETURN $v", %{"v" => value})
    end
  end

  test "malformed tagged values and engine domain errors never execute their write" do
    db = start_supervised!(Relatex)

    for {stage, value} <- [
          {"binding", {:date, %{year: 2024, month: 1}}},
          {"binding", {:date, %{year: 2024, month: 1, day: 1, extra: nil}}},
          {"binding", {:date, %{"year" => 2024, "month" => 1, "day" => 1}}},
          {"binding",
           {:duration, %{months: 9_223_372_036_854_775_808, days: 0, seconds: 0, nanoseconds: 0}}},
          {"binding", {:point, %{srid: 4_294_974_499, coordinates: [1.0, 2.0]}}},
          {"binding", {:point, %{srid: 7203, coordinates: [1.0, 2.0 | :bad]}}},
          {"binding", {:vector, %{dtype: "INTEGER", coordinates: [1.5]}}},
          {"binding", {:vector, %{dtype: "INTEGER", coordinates: [9_223_372_036_854_775_808]}}},
          {"binding", {:vector, %{dtype: "FLOAT32", coordinates: [1.0 | :bad]}}},
          {"binding", {:node, %{id: 1}}},
          {"internal", {:date, %{year: 2024, month: 2, day: 30}}},
          {"internal", {:point, %{srid: 7203, coordinates: [1.0, 2.0, 3.0]}}},
          {"internal", {:vector, %{dtype: "INTEGER8", coordinates: [128]}}},
          {"internal", {:vector, %{dtype: "FLOAT32", coordinates: [0.1]}}}
        ] do
      assert {:error, %Error{stage: ^stage}} =
               Relatex.transaction(db, [
                 {"CREATE (:RolledBack)", %{}},
                 {"RETURN $values", %{"values" => [value]}}
               ])
    end

    assert {:ok, %Result{rows: [[0]]}} =
             Relatex.query(db, "MATCH (n:RolledBack) RETURN count(n)")
  end
end
