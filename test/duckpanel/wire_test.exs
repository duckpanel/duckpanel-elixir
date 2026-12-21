defmodule Duckpanel.WireTest do
  use ExUnit.Case, async: true
  alias Duckpanel.Wire

  test "all contract requests round trip with this SDK's metadata" do
    root = System.get_env("DUCKPANEL_CONTRACT", ".cache/sdk-contract-v1.2.0")
    files = Path.wildcard(Path.join(root, "fixtures/requests/*.json"))
    assert length(files) == 6

    for file <- files do
      {url, body} = file |> File.read!() |> :json.decode() |> Map.pop!("_url")

      events =
        for e <- body["events"] do
          Wire.event(e["event"], e["time"], e["distinct_id"], e["props"], e["ttl_days"])
        end

      expected =
        put_in(body, ["sdk", "name"], "elixir")
        |> put_in(["sdk", "version"], Mix.Project.config()[:version])

      assert Wire.path("test") == url
      batch = Wire.batch(body["batch_id"], events, body["sdk"]["dropped"] || 0)
      assert :json.decode(Wire.encode(batch)) === expected
    end
  end

  test "escapes the key and preserves JSON null" do
    assert Wire.path("a&b") == "/v1/batch?key=a%26b"
    assert Wire.encode([nil, :null]) == "[null,null]"
  end
end
