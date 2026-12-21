defmodule Duckpanel.Transport do
  @moduledoc false
  def delay(n) do
    base = min(300_000, 1000 * Integer.pow(2, min(n, 9)))
    round(base * (0.8 + :rand.uniform() * 0.4))
  end

  def post(url, body, timeout) do
    opts = [
      timeout: timeout,
      connect_timeout: timeout,
      autoredirect: false,
      ssl: :httpc.ssl_verify_host_options(true)
    ]

    headers = [{~c"content-encoding", ~c"gzip"}]

    case :httpc.request(:post, {url, headers, ~c"application/json", :zlib.gzip(body)}, opts, []) do
      {:ok, {{_, code, _}, _, _}} when code == 429 or code in 500..599 -> :retry
      {:ok, _} -> :done
      _ -> :retry
    end
  catch
    _, _ -> :retry
  end
end
