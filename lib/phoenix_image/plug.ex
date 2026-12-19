defmodule PhoenixImage.Plug do
  @moduledoc """
  Serves resized and re-encoded images over HTTP.

  Mount outside an aliased Phoenix router scope:

      get "/images/optimize", PhoenixImage.Plug, origin: "https://www.example.com"

  For example, `GET /images/optimize?src=/images/logo.png&w=320` returns
  WebP up to 320 pixels wide. Root-relative sources are fetched over HTTP
  using the configured `:origin`. Encode URLs containing their own
  query with `URI.encode_query/1`; see [remote images](guides/remote-images.md).

  ## Plug Options

  - `:cache_control` - response cache header
    (default: `"public, max-age=31536000, immutable"`).
  - `:origin` - trusted HTTP(S) origin for resolving root-relative sources.
    Absolute sources at this origin are also allowed. Defaults to `nil`.
  - `:allowed_origins` - additional HTTP(S) origins allowed for absolute sources,
    defaulting to `[]`.
  - `:allowed_widths`, `:allowed_heights` - lists of allowed requested dimensions
    in pixels (integers from 1 to 8192).
  - `:allowed_qualities` - list of allowed output qualities (integers from 1 to 100).
  - `:allowed_formats` - list of allowed output format atoms (`:webp`, `:avif`, `:jpg`, `:png`).
  - `:signing` - `{module, function}` for a runtime signing key provider.
    Omit to keep the route unsigned. Signature failures return `403`.
    Signed routes use `private, no-store` regardless of `:cache_control`.
    See [remote images](guides/remote-images.md).

  An origin includes the scheme, host and port, without a path other than `/`,
  query, fragment or userinfo. The Plug does not derive trust from the incoming
  request. With neither origin option configured, no sources are allowed.

  Omit a variant allowlist option to leave that parameter unrestricted by the
  route. An empty list allows no values for that parameter. Invalid lists or
  entries raise `ArgumentError` at Plug initialization.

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

  Width and height allowlists only check requested dimensions. An omitted
  or blank dimension stays omitted, and the derived output size is not
  checked against the route's allowlists. Omitted or blank `q` is checked as
  `80`, and omitted `f` is checked as `webp`. Blank `f` is invalid.

  ## Responses

  This Plug sends the response and halts the connection on success and on
  every handled error. Plugs later in the pipeline do not run.

  - `200` with optimized binary body, output `Content-Type` and `Cache-Control`.
    May include `x-phoenix-image-upscale: skipped` when enlargement was clamped.
  - `400` invalid parameters.
  - `403` disallowed source origin or transformation variant.
  - `404` source not found upstream.
  - `413` limits exceeded or `415` unsupported input (protected modes).
  - `422` unreadable image or invalid image metadata.
  - `500` unavailable encoder or image processing failure.
  - `502` other upstream failure.
  - `503` optimization queue full, queue wait expired, or optimization unavailable.
    These responses include `Retry-After: 1` and
    `Cache-Control: no-store`. See [resource protection](guides/resource-protection.md)
    for queue configuration and protected mode errors.
  - `504` upstream fetch timed out.

  Upstream and image processing error bodies do not include internal diagnostics.
  """
  import Plug.Conn

  alias PhoenixImage.Signing

  @behaviour Plug
  @default_cache_control "public, max-age=31536000, immutable"
  @max_upscale_factor 2.0
  @max_dimension 8192
  @dimension_range 1..@max_dimension
  @quality_range 1..100
  @formats %{"webp" => :webp, "avif" => :avif, "jpg" => :jpg, "png" => :png}
  @default_quality 80
  @default_format :webp
  @variant_allowlists [
    allowed_widths: @dimension_range,
    allowed_heights: @dimension_range,
    allowed_qualities: @quality_range,
    allowed_formats: Map.values(@formats)
  ]
  @source_authority ~r/\Ahttps?:\/\/([^\/?#]*)/i
  @host_and_port ~r/\A(\[[0-9a-fA-F:.]+\]|[a-zA-Z0-9._-]+)(?::([0-9]+))?\z/
  @internal_error {500, "Image optimization failed"}
  @error_responses %{
    not_found: {404, "Source image not found"},
    source_limit: {413, "Image error: source_limit"},
    output_limit: {413, "Image error: output_limit"},
    memory_limit: {413, "Image error: memory_limit"},
    unsupported_input: {415, "Image error: unsupported_input"},
    invalid_metadata: {422, "Image error: invalid_metadata"},
    invalid_image: {422, "Source image could not be read"},
    encoder_unavailable: @internal_error,
    processing_failed: @internal_error,
    fetch_failed: {502, "Source image fetch failed"},
    busy: {503, "Image optimization queue full"},
    queue_timeout: {503, "Image optimization queue wait expired"},
    unavailable: {503, "Image optimization unavailable"},
    fetch_timeout: {504, "Source image fetch timed out"}
  }

  @impl true
  def init(opts) do
    if Keyword.has_key?(opts, :allowed_hosts) do
      raise ArgumentError,
            "PhoenixImage.Plug no longer accepts :allowed_hosts; use :origin and :allowed_origins"
    end

    origin =
      case opts[:origin] do
        nil -> nil
        source -> parse_configured_origin!(source, :origin)
      end

    allowed_origins = Keyword.get(opts, :allowed_origins, [])

    unless is_list(allowed_origins) do
      raise ArgumentError, "PhoenixImage.Plug :allowed_origins must be a list of HTTP(S) origins"
    end

    allowed_origins =
      Enum.map(allowed_origins, &parse_configured_origin!(&1, :allowed_origins))

    allowed_origins = if origin, do: [origin | allowed_origins], else: allowed_origins

    variant_opts = Keyword.take(opts, Keyword.keys(@variant_allowlists))

    for {key, values} <- variant_opts do
      allowed = Keyword.fetch!(@variant_allowlists, key)

      unless valid_allowlist?(values, allowed) do
        raise ArgumentError,
              "expected #{inspect(key)} to be a list of values in #{inspect(allowed)}"
      end
    end

    signing = opts[:signing]

    %{
      cache_control: opts[:cache_control] || @default_cache_control,
      origin: origin,
      allowed_origins: MapSet.new(allowed_origins, &origin_key/1),
      variants: variant_opts,
      signing: if(is_nil(signing), do: nil, else: Signing.provider!(signing))
    }
  end

  @impl true
  def call(conn, opts) when is_list(opts), do: call(conn, init(opts))

  def call(conn, %{signing: provider} = opts) when not is_nil(provider) do
    conn =
      register_before_send(conn, &put_resp_header(&1, "cache-control", "private, no-store"))

    case Signing.verify(conn.request_path, conn.query_string, provider) do
      {:ok, params} ->
        optimize(%{conn | query_params: params}, opts)

      {:error, :invalid_signature} ->
        conn
        |> send_resp(403, "Forbidden: invalid image signature")
        |> halt()
    end
  end

  def call(conn, %{cache_control: _} = opts), do: conn |> fetch_query_params() |> optimize(opts)

  defp optimize(conn, %{cache_control: cache_control} = opts) do
    with {:ok, source, process_opts} <- validate_params(conn.query_params, opts),
         {:ok, binary, mime_type, meta} <- PhoenixImage.Optimizer.process(source, process_opts) do
      conn
      |> maybe_put_upscale_header(meta)
      |> put_resp_content_type(mime_type)
      |> put_resp_header("cache-control", cache_control)
      |> send_resp(200, binary)
    else
      {:error, reason} -> send_error(conn, reason)
    end
    |> halt()
  end

  defp send_error(conn, {:bad_request, message}),
    do: send_resp(conn, 400, "Invalid parameters: #{message}")

  defp send_error(conn, {:forbidden, message}),
    do: send_resp(conn, 403, "Forbidden: #{message}")

  defp send_error(conn, reason) do
    case Map.get(@error_responses, reason, @internal_error) do
      {503, body} ->
        conn
        |> put_resp_header("retry-after", "1")
        |> put_resp_header("cache-control", "no-store")
        |> send_resp(503, body)

      {status, body} ->
        send_resp(conn, status, body)
    end
  end

  defp validate_params(%{"src" => source} = params, %{variants: variants} = opts) do
    with {:ok, width} <- parse_dimension("Width (w)", params["w"]),
         {:ok, height} <- parse_dimension("Height (h)", params["h"]),
         {:ok, quality} <- parse_quality(params["q"]),
         {:ok, format} <- parse_format(params["f"]),
         {:ok, upscale} <- parse_upscale(params["upscale"]),
         {:ok, source_uri} <- normalize_source(source, opts),
         :ok <- allow_variant(width, variants[:allowed_widths], "w"),
         :ok <- allow_variant(height, variants[:allowed_heights], "h"),
         :ok <- allow_variant(quality, variants[:allowed_qualities], "q"),
         :ok <- allow_variant(format, variants[:allowed_formats], "f") do
      options =
        [
          quality: quality,
          format: format,
          upscale: upscale,
          max_upscale_factor: @max_upscale_factor
        ]
        |> maybe_put(:width, width)
        |> maybe_put(:height, height)

      {:ok, source_uri, options}
    end
  end

  defp validate_params(_params, _opts),
    do: {:error, {:bad_request, "Missing 'src' parameter"}}

  defp valid_allowlist?([], _allowed), do: true

  defp valid_allowlist?([value | rest], allowed),
    do: value in allowed and valid_allowlist?(rest, allowed)

  defp valid_allowlist?(_values, _allowed), do: false

  defp allow_variant(nil, _allowed, _param), do: :ok
  defp allow_variant(_value, nil, _param), do: :ok

  defp allow_variant(value, allowed, param) do
    if value in allowed, do: :ok, else: {:error, {:forbidden, "#{param} not allowed"}}
  end

  defp parse_dimension(_param, value) when value in [nil, ""], do: {:ok, nil}

  defp parse_dimension(field, value) do
    parse_integer_in_range(
      value,
      @dimension_range,
      "#{field} must be a whole number from 1 to #{@max_dimension} pixels, or left blank."
    )
  end

  defp parse_quality(value) when value in [nil, ""], do: {:ok, @default_quality}

  defp parse_quality(value) do
    parse_integer_in_range(
      value,
      @quality_range,
      "Quality (q) must be a whole number from 1 to 100, or left blank."
    )
  end

  defp parse_format(nil), do: {:ok, @default_format}

  defp parse_format(value) do
    case Map.fetch(@formats, value) do
      {:ok, _format} = result -> result
      :error -> {:error, {:bad_request, "f must be one of webp,avif,jpg,png"}}
    end
  end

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

  defp normalize_source("//" <> _, _opts), do: invalid_source()

  defp normalize_source("/" <> _ = source, %{origin: origin}) do
    case URI.new(source) do
      {:ok, %URI{scheme: nil, host: nil} = relative} when not is_nil(origin) ->
        {:ok, origin |> URI.merge(relative) |> URI.to_string()}

      {:ok, %URI{scheme: nil, host: nil}} ->
        forbidden_origin()

      _ ->
        invalid_source()
    end
  end

  defp normalize_source(source, %{allowed_origins: allowed_origins}) do
    with {:ok, uri} <- parse_absolute_source(source) do
      if MapSet.member?(allowed_origins, origin_key(uri)) do
        {:ok, URI.to_string(uri)}
      else
        forbidden_origin()
      end
    end
  end

  defp parse_configured_origin!(source, option) do
    case parse_absolute_source(source) do
      {:ok, %URI{path: path, query: nil, fragment: nil} = uri} when path in [nil, "/"] ->
        uri

      _ ->
        raise ArgumentError,
              "PhoenixImage.Plug :#{option} must use HTTP(S) origins " <>
                "without a path, query, fragment or userinfo"
    end
  end

  defp parse_absolute_source(source) when is_binary(source) do
    case Regex.run(@source_authority, source, capture: :all_but_first) do
      [authority] ->
        # URI.parse/1 can discard malformed ports and silently use the default.
        with :ok <- validate_source_authority(authority) do
          case URI.parse(source) do
            %URI{host: host} = uri when is_binary(host) -> {:ok, uri}
            _ -> invalid_source()
          end
        end

      nil ->
        invalid_source()
    end
  end

  defp parse_absolute_source(_source), do: invalid_source()

  defp invalid_source,
    do: {:error, {:bad_request, "src must be an absolute http(s) URL or root-relative path"}}

  defp forbidden_origin, do: {:error, {:forbidden, "src origin not allowed"}}

  defp origin_key(%URI{scheme: scheme, host: host, port: port}) do
    {scheme, normalized_host(host), port}
  end

  defp normalized_host(host) do
    case :inet.parse_ipv6strict_address(String.to_charlist(host)) do
      {:ok, address} -> address
      {:error, :einval} -> String.downcase(host, :ascii)
    end
  end

  defp validate_source_authority(authority) do
    cond do
      String.contains?(authority, "@") ->
        {:error, {:bad_request, "src must not include userinfo"}}

      valid_source_authority?(Regex.run(@host_and_port, authority, capture: :all_but_first)) ->
        :ok

      true ->
        {:error, {:bad_request, "src must include a valid host and, if specified, a valid port"}}
    end
  end

  defp valid_source_authority?([host]), do: valid_source_host?(host)

  defp valid_source_authority?([host, port]) do
    port = String.trim_leading(port, "0")

    with true <- byte_size(port) in 1..5,
         {number, ""} when number in 1..65_535 <- Integer.parse(port) do
      valid_source_host?(host)
    else
      _ -> false
    end
  end

  defp valid_source_authority?(nil), do: false

  defp valid_source_host?("[" <> literal) do
    address = literal |> String.trim_trailing("]") |> String.to_charlist()
    match?({:ok, _}, :inet.parse_ipv6strict_address(address))
  end

  defp valid_source_host?(host) do
    name = String.replace_suffix(host, ".", "")

    # Keep the authority regex's reg-name characters for local names.
    byte_size(name) <= 253 and
      Enum.all?(String.split(name, "."), &(byte_size(&1) in 1..63))
  end

  defp maybe_put(opts, _key, nil), do: opts
  defp maybe_put(opts, key, value), do: Keyword.put(opts, key, value)

  defp maybe_put_upscale_header(conn, %{upscale_skipped: true}),
    do: put_resp_header(conn, "x-phoenix-image-upscale", "skipped")

  defp maybe_put_upscale_header(conn, _meta), do: conn
end
