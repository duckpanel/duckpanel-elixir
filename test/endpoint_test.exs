defmodule Duckpanel.EndpointTest do
  use ExUnit.Case
  alias Duckpanel.{Endpoint, ServerClient}
  @warning "duckpanel: invalid endpoint; expected an http(s) base URL without query or fragment"

  test "unset endpoint uses hosted default" do
    assert Duckpanel.default_endpoint() == "https://ingest.duckpanel.io"
    assert Endpoint.resolve() == Duckpanel.default_endpoint()

    for input <- [nil, "", "   ", "\t\n"],
        do: assert(Endpoint.resolve(input) == Duckpanel.default_endpoint())
  end

  test "preserves paths and removes trailing slashes" do
    for suffix <- ["", "///"],
        do:
          assert(
            Endpoint.resolve("https://ingest.acme.dev" <> suffix) == "https://ingest.acme.dev"
          )

    assert Endpoint.resolve("http://localhost:8090/duckpanel/") ==
             "http://localhost:8090/duckpanel"
  end

  test "refuses invalid endpoints" do
    owner = self()

    for input <- [
          "ftp://x.example",
          "x.example",
          "https://x.example/?a=1",
          "https://x.example/#f",
          42,
          false,
          "https:///path",
          "http://",
          <<255>>
        ] do
      assert is_nil(Endpoint.resolve(input, &send(owner, &1)))
      assert_receive @warning
    end
  end

  @tag :tmp_dir
  test "both clients ignore calls after refusal and accept corrected init", %{tmp_dir: dir} do
    on_exit(fn -> File.rm_rf!(dir) end)
    owner = self()
    {:ok, l} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, p} = :inet.port(l)
    base = "http://127.0.0.1:#{p}/prefix"
    opts = [endpoint: "ftp://x", logger: &send(owner, &1), storage_directory: dir]
    assert {:error, :invalid} = Duckpanel.init("abc", opts)
    assert_receive @warning
    refute Process.whereis(Duckpanel)
    Duckpanel.track("ignored")
    assert :ignore = ServerClient.start_link([name: ServerClient, key: "abc"] ++ opts)
    assert_receive @warning
    refute Process.whereis(ServerClient)
    ServerClient.track(ServerClient, "id", "ignored")
    valid = Keyword.put(opts, :endpoint, base <> "/")
    {:ok, d} = Duckpanel.init("abc", valid)
    on_exit(fn -> if Process.alive?(d), do: GenServer.stop(d) end)
    s = start_supervised!({ServerClient, [name: ServerClient, key: "abc"] ++ valid})

    for client <- [d, s] do
      state = :sys.get_state(client)
      assert state.events == []
      assert to_string(state.url) == base <> "/v1/batch?key=abc"
    end
  end
end
