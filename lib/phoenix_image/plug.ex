defmodule PhoenixImage.Plug do
  @moduledoc """
  The HTTP interface for PhoenixImage.
  """
  import Plug.Conn

  @behaviour Plug

  @impl true
  def init(opts) do
    Keyword.put_new(opts, :cache_control, "public, max-age=31536000, immutable")
  end

  @impl true
  def call(conn, opts) do
    conn = fetch_query_params(conn)
    cache_control = opts[:cache_control] || "public, max-age=31536000, immutable"

    with {:ok, source, process_opts} <- validate_params(conn.query_params),
         {:ok, binary, mime_type} <- PhoenixImage.Optimizer.process(source, process_opts) do
      conn
      |> put_resp_content_type(mime_type)
      |> put_resp_header("cache-control", cache_control)
      |> send_resp(200, binary)
    else
      {:error, {:bad_request, reason}} ->
        send_resp(conn, 400, "Invalid parameters: #{reason}")

      {:error, reason} when is_binary(reason) ->
        status = if String.contains?(reason, "status 404"), do: 404, else: 500
        send_resp(conn, status, "Error: #{reason}")
    end
  end

  defp validate_params(%{"src" => source} = params) do
    options =
      []
      |> maybe_put_int(:width, params["w"])
      |> maybe_put_int(:height, params["h"])
      |> maybe_put_int(:quality, params["q"])
      |> maybe_put_format(params["f"])

    {:ok, source, options}
  end

  defp validate_params(_), do: {:error, {:bad_request, "Missing 'src' parameter"}}

  defp maybe_put_int(opts, key, value) when is_binary(value) do
    case Integer.parse(value) do
      {int, ""} when int > 0 ->
        if key == :quality and int > 100, do: opts, else: Keyword.put(opts, key, int)

      _ ->
        opts
    end
  end

  defp maybe_put_int(opts, _key, _value), do: opts

  defp maybe_put_format(opts, format) when format in ~w(webp avif jpg png) do
    Keyword.put(opts, :format, String.to_existing_atom(format))
  end

  defp maybe_put_format(opts, _format), do: opts
end
