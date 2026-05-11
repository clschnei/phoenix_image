defmodule DemoWeb.PageController do
  use DemoWeb, :controller

  def home(conn, _params) do
    source = "#{conn.scheme}://#{conn.host}:#{conn.port}/images/logo.svg"
    optimize_path = "/images/optimize"
    query = URI.encode_query(%{"src" => source, "w" => "400", "f" => "webp"})

    render(conn, :home,
      source: source,
      optimize_path: optimize_path,
      example_url: optimize_path <> "?" <> query
    )
  end
end
