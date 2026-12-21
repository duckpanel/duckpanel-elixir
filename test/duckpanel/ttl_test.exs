defmodule Duckpanel.TTLTest do
  use ExUnit.Case, async: true
  alias Duckpanel.TTL

  @warning "duckpanel: ttl must be { months, weeks, days } in whole numbers, adding up to 1 to 3650 days; ignored"
  @now 1_773_100_800_000

  test "fixed conversions, init acceptance and event cap in a non-UTC VM" do
    root = System.get_env("DUCKPANEL_CONTRACT", ".cache/sdk-contract-v1.2.0")
    cases = Path.join(root, "fixtures/ttl-cases.json") |> File.read!() |> :json.decode()
    assert length(cases) == 8

    for %{"ttl" => ttl, "time_ms" => time, "days" => days} = row <- cases do
      assert TTL.days(ttl, time) == days
      assert TTL.event_days(ttl, time) == Map.get(row, "event_days", days)
      assert match?({:ok, _}, TTL.validate(ttl, time)) == Map.get(row, "init_valid", true)
    end

    # Late on January 30 UTC is already January 31 in Auckland.
    script = """
    cases = :json.decode(hd(System.argv()))
    IO.inspect(Enum.map(cases, fn row -> Duckpanel.TTL.days(row["ttl"], row["time_ms"]) end))
    """

    rows = cases ++ [%{"ttl" => %{"months" => 1}, "time_ms" => 1_769_817_599_999, "days" => 29}]
    input = IO.iodata_to_binary(:json.encode(rows))

    assert {output, 0} =
             System.cmd(
               "elixir",
               ["-pa", Application.app_dir(:duckpanel, "ebin"), "-e", script, input],
               env: [{"TZ", "Pacific/Auckland"}]
             )

    assert String.trim(output) == inspect(Enum.map(rows, & &1["days"]))
  end

  test "invalid options return the exact warning" do
    for bad <- [
          1,
          [],
          %{},
          %{months: -1},
          %{weeks: 1.5},
          %{days: :nan},
          %{days: 0},
          %{days: 3651},
          %{months: 999_999},
          %{days: 1, hours: 2}
        ] do
      assert {:error, @warning} = TTL.validate(bad, @now)
    end

    assert {:ok, _} = TTL.validate(%{days: 3650}, @now)
    assert {:ok, _} = TTL.validate(%{days: 1}, @now)
  end
end
