defmodule PhoenixImage.Plug do
  @moduledoc """
  Serves resized and re-encoded images over HTTP.

  Mount outside an aliased Phoenix router scope:

      get "/images/optimize", PhoenixImage.Plug, []

  For example, `GET /images/optimize?src=/images/logo.png&w=320` returns
  WebP up to 320 pixels wide. Root-relative sources are fetched over HTTP
  using the request scheme, host and port. Encode URLs containing their own
  query with `URI.encode_query/1`; see [remote images](guides/remote-images.md).

  ## Plug Options

  - `:cache_control` - response cache header
    (default: `"public, max-age=31536000, immutable"`).
  - `:allowed_hosts` - list of additional hosts allowed for absolute `src`
    values (default `[]`). Same-host requests are always allowed. `:any`
    permits arbitrary hosts and is unsuitable for public endpoints.

  ## Query Params

  | Parameter | Default | Accepted values |
  | --- | --- | --- |
  | `src` | Required | Absolute HTTP(S) URL or root-relative path |
  | `w` | Omitted | Width in pixels, 1–8192 |
  | `h` | Omitted | Height in pixels, 1–8192 |
  | `q` | `80` | Quality, 1–100 |
  | `f` | `webp` | `webp`, `avif`, `jpg`, `png` |
  | `upscale` | `false` | `true` or `false` |

  Blank `w`, `h` and `q` count as omitted. Without dimensions the original
  size is retained. One dimension scales proportionally; two fit the image
  inside the box without cropping. For example, 1200×800 fits a 300×300
  box at 300×200. Enlargement is disabled unless `upscale=true`, then capped
  at twice the original size. Protected modes may impose smaller limits.

  ## Responses

  This Plug sends the response and halts the connection on success and on
  every handled error. Plugs later in the pipeline do not run.

  - `200` with optimized binary body, output `Content-Type` and `Cache-Control`.
    May include `x-phoenix-image-upscale: skipped` when enlargement was clamped.
  - `400` invalid parameters.
  - `403` disallowed source host.
  - `404` source not found upstream.
  - Protected modes: `413` limits exceeded, `415` unsupported input,
    `422` invalid metadata, `502` upstream failure, `504` fetch deadline.
  - `500` static upstream failure or processing error.
  - `503` optimization queue full, queue wait expired, or optimization unavailable.
    These responses include `Retry-After: 1` and
    `Cache-Control: no-store`. See [resource protection](guides/resource-protection.md)
    for queue configuration and protected mode errors.
  """
  import Plug.Conn

  @behaviour Plug
  @default_cache_control "public, max-age=31536000, immutable"
  @max_upscale_factor 2.0
  @max_dimension 8192
  @protected_errors %{
    source_limit: 413,
    output_limit: 413,
    memory_limit: 413,
    unsupported_input: 415,
    invalid_metadata: 422,
    fetch_failed: 502,
    fetch_timeout: 504,
    not_found: 404
  }

  @impl true
  def init(opts) do
    opts
    |> Keyword.put_new(:cache_control, @default_cache_control)
    |> Keyword.put_new(:allowed_hosts, [])
  end

  @impl true
  def call(conn, opts) do
    conn = fetch_query_params(conn)
    cache_control = opts[:cache_control] || @default_cache_control

    with {:ok, source, process_opts} <- validate_params(conn, conn.query_params, opts),
         {:ok, binary, mime_type, meta} <- PhoenixImage.Optimizer.process(source, process_opts) do
      conn
      |> maybe_put_upscale_header(meta)
      |> put_resp_content_type(mime_type)
      |> put_resp_header("cache-control", cache_control)
      |> send_resp(200, binary)
    else
      {:error, {:bad_request, reason}} ->
        send_resp(conn, 400, "Invalid parameters: #{reason}")

      {:error, {:forbidden, reason}} ->
        send_resp(conn, 403, "Forbidden: #{reason}")

      {:error, reason} when reason in [:busy, :queue_timeout, :unavailable] ->
        conn
        |> put_resp_header("retry-after", "1")
        |> put_resp_header("cache-control", "no-store")
        |> send_resp(503, unavailable_message(reason))

      {:error, reason} when is_map_key(@protected_errors, reason) ->
        send_resp(conn, Map.fetch!(@protected_errors, reason), "Image error: #{reason}")

      {:error, reason} when is_binary(reason) ->
        status = if String.contains?(reason, "status 404"), do: 404, else: 500
        send_resp(conn, status, "Error: #{reason}")
    end
    |> halt()
  end

  defp unavailable_message(:busy), do: "Image optimization queue full"
  defp unavailable_message(:queue_timeout), do: "Image optimization queue wait expired"
  defp unavailable_message(:unavailable), do: "Image optimization unavailable"

  defp validate_params(conn, %{"src" => source} = params, opts) do
    with {:ok, width} <- parse_dimension("Width (w)", params["w"]),
         {:ok, height} <- parse_dimension("Height (h)", params["h"]),
         {:ok, quality} <- parse_quality(params["q"]),
         {:ok, format} <- parse_format(params["f"]),
         {:ok, upscale} <- parse_upscale(params["upscale"]),
         {:ok, source_uri} <- normalize_source(source, conn, opts) do
      options =
        []
        |> maybe_put(:width, width)
        |> maybe_put(:height, height)
        |> maybe_put(:quality, quality)
        |> maybe_put(:format, format)
        |> maybe_put(:upscale, upscale)
        |> maybe_put(:max_upscale_factor, @max_upscale_factor)

      {:ok, source_uri, options}
    end
  end

  defp validate_params(_conn, _params, _opts),
    do: {:error, {:bad_request, "Missing 'src' parameter"}}

  defp parse_dimension(_param, value) when value in [nil, ""], do: {:ok, nil}

  defp parse_dimension(field, value) do
    parse_integer_in_range(
      value,
      1..@max_dimension,
      "#{field} must be a whole number from 1 to #{@max_dimension} pixels, or left blank."
    )
  end

  defp parse_quality(value) when value in [nil, ""], do: {:ok, nil}

  defp parse_quality(value) do
    parse_integer_in_range(
      value,
      1..100,
      "Quality (q) must be a whole number from 1 to 100, or left blank."
    )
  end

  defp parse_format(nil), do: {:ok, nil}

  defp parse_format("webp"), do: {:ok, :webp}
  defp parse_format("avif"), do: {:ok, :avif}
  defp parse_format("jpg"), do: {:ok, :jpg}
  defp parse_format("png"), do: {:ok, :png}

  defp parse_format(_format), do: {:error, {:bad_request, "f must be one of webp,avif,jpg,png"}}

  defp parse_upscale(nil), do: {:ok, false}
  defp parse_upscale("true"), do: {:ok, true}
  defp parse_upscale("false"), do: {:ok, false}
  defp parse_upscale(_), do: {:error, {:bad_request, "upscale must be true or false"}}

  defp parse_integer_in_range(value, range, message) do
    with true <- is_binary(value),
         {int, ""} <- Integer.parse(value),
         true <- int in range do
      {:ok, int}
    else
      _ -> {:error, {:bad_request, message}}
    end
  end

  defp normalize_source(source, conn, opts) when is_binary(source) do
    uri = URI.parse(source)

    cond do
      uri.scheme in ["http", "https"] ->
        validate_allowed_host(uri, conn, opts)

      String.starts_with?(source, "/") ->
        base = base_url(conn)
        resolved = URI.merge(base, source)
        validate_allowed_host(resolved, conn, opts)

      true ->
        {:error, {:bad_request, "src must be an absolute http(s) URL or root-relative path"}}
    end
  end

  defp normalize_source(_source, _conn, _opts),
    do: {:error, {:bad_request, "src must be an absolute http(s) URL or root-relative path"}}

  defp validate_allowed_host(%URI{host: nil}, _conn, _opts),
    do: {:error, {:bad_request, "src must include a host"}}

  defp validate_allowed_host(%URI{host: host} = uri, conn, opts) do
    allowed_hosts = Keyword.get(opts, :allowed_hosts, [])

    if allowed_hosts == :any or host == conn.host or
         Enum.any?(allowed_hosts, &(to_string(&1) == host)) do
      {:ok, URI.to_string(uri)}
    else
      {:error, {:forbidden, "src host not allowed"}}
    end
  end

  defp maybe_put(opts, _key, nil), do: opts
  defp maybe_put(opts, key, value), do: Keyword.put(opts, key, value)

  defp maybe_put_upscale_header(conn, %{upscale_skipped: true}),
    do: put_resp_header(conn, "x-phoenix-image-upscale", "skipped")

  defp maybe_put_upscale_header(conn, _meta), do: conn

  defp base_url(conn) do
    scheme = Atom.to_string(conn.scheme)
    default_port = if conn.scheme == :https, do: 443, else: 80
    port_part = if conn.port != default_port, do: ":#{conn.port}", else: ""
    "#{scheme}://#{conn.host}#{port_part}"
  end
end
