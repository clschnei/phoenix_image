defmodule PhoenixImage.Plug do
  @moduledoc """
  The HTTP interface for PhoenixImage.
  """
  import Plug.Conn

  @behaviour Plug

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, _opts) do
    conn = fetch_query_params(conn)
    params = conn.query_params

    case validate_params(params) do
      {:ok, source, options} ->
        case PhoenixImage.Optimizer.process(source, options) do
          {:ok, binary, mime_type} ->
            conn
            |> put_resp_content_type(mime_type)
            |> put_resp_header("cache-control", "public, max-age=31536000, immutable")
            |> send_resp(200, binary)

          {:error, reason} ->
            status = if String.contains?(reason, "status 404"), do: 404, else: 500
            send_resp(conn, status, "Error: #{reason}")
        end

      {:error, reason} ->
        send_resp(conn, 400, "Invalid parameters: #{reason}")
    end
  end

  defp validate_params(%{"src" => source} = params) do
    options = []
    options = add_option(options, :width, params["w"])
    options = add_option(options, :height, params["h"])
    options = add_option(options, :quality, params["q"])
    options = add_option(options, :format, params["f"])

    {:ok, source, options}
  end

  defp validate_params(_), do: {:error, "Missing 'src' parameter"}

  defp add_option(options, _key, nil), do: options

  defp add_option(options, :width, value) do
    case Integer.parse(value) do
      {w, ""} when w > 0 -> Keyword.put(options, :width, w)
      _ -> options
    end
  end

  defp add_option(options, :height, value) do
    case Integer.parse(value) do
      {h, ""} when h > 0 -> Keyword.put(options, :height, h)
      _ -> options
    end
  end

  defp add_option(options, :quality, value) do
    case Integer.parse(value) do
      {q, ""} when q >= 1 and q <= 100 -> Keyword.put(options, :quality, q)
      _ -> options
    end
  end

  defp add_option(options, :format, value) do
    try do
      case String.to_existing_atom(value) do
        format when format in [:webp, :avif, :jpg, :png] -> Keyword.put(options, :format, format)
        _ -> options
      end
    rescue
      ArgumentError -> options
    end
  end
end
