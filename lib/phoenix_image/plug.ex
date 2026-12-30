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
  - `:allowed_fits` - list of allowed fit strategy atoms (`:fit`, `:crop`).
  - `:signing` - `{module, function}` for a runtime signing key provider.
    Omit to keep the route unsigned. Signature failures return `403`.
    Signed routes use `private, no-store` regardless of `:cache_control`.
    See [remote images](guides/remote-images.md).
  - `:cache` - optional `PhoenixImage.Cache` adapter configuration (`nil`,
    `false`, `module`, or `{module, opts}`). Defaults to `nil` (disabled).
    Signature verification, origin checks, and variant validation always run
    before cache lookup. See [caching](guides/caching.md).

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
  | `fit` | `fit` | `fit`, `crop` |
  | `upscale` | `false` | `true` or `false` |

  Blank `w`, `h` and `q` count as omitted. Without dimensions the original
  size is retained (`fit=crop` is a no-op). One dimension scales proportionally
  for both `fit=fit` and `fit=crop`; two with `fit=fit` fit the image inside
  the box without cropping, while `fit=crop` covers the box and center-crops
  to the exact effective dimensions. For example, 1200×800 fits a 300×300 box
  at 300×200 with `fit=fit`, or center-crops to 300×300 with `fit=crop`.
  Enlargement is disabled unless `upscale=true`, then capped at twice the
  original size (for `fit=crop`, effective target dimensions are clamped to
  the source size or `2×` source size). Protected modes may impose smaller limits.

  Width and height allowlists only check requested dimensions. An omitted
  or blank dimension stays omitted, and the derived output size is not
  checked against the route's allowlists. Omitted or blank `q` is checked as
  `80`, omitted `f` is checked as `webp`, and omitted `fit` is checked as
  `fit`. Blank `f` and `fit` are invalid.

  ## Responses

  This Plug sends the response and halts the connection on success and on
  every handled error. Plugs later in the pipeline do not run. Every response
  includes `x-content-type-options: nosniff`.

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

  alias PhoenixImage.Params
  alias PhoenixImage.Signing

  @behaviour Plug
  @default_cache_control "public, max-age=31536000, immutable"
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

    variant_opts = Keyword.take(opts, Keyword.keys(Params.variant_allowlists()))

    for {key, values} <- variant_opts do
      Params.validate_allowlist!(key, values)
    end

    signing = opts[:signing]
    cache = opts[:cache]
    _ = PhoenixImage.Cache.normalize!(cache)

    %{
      cache_control: opts[:cache_control] || @default_cache_control,
      origin: origin,
      allowed_origins: MapSet.new(allowed_origins, &origin_key/1),
      variants: variant_opts,
      signing: if(is_nil(signing), do: nil, else: Signing.provider!(signing)),
      cache: cache
    }
  end

  @impl true
  def call(conn, opts) when is_list(opts), do: call(conn, init(opts))

  def call(conn, opts) do
    conn
    |> put_resp_header("x-content-type-options", "nosniff")
    |> dispatch(opts)
  end

  defp dispatch(conn, %{signing: provider} = opts) when not is_nil(provider) do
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

  defp dispatch(conn, %{cache_control: _} = opts),
    do: conn |> fetch_query_params() |> optimize(opts)

  defp optimize(conn, %{cache_control: cache_control, cache: cache} = opts) do
    with {:ok, source, process_opts} <- validate_params(conn.query_params, opts),
         {:ok, binary, mime_type, meta} <-
           PhoenixImage.Optimizer.process(source, maybe_put(process_opts, :cache, cache)) do
      conn
      |> maybe_put_upscale_header(meta)
      |> put_resp_content_type(mime_type, nil)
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
    with {:ok, width} <- Params.parse_dimension("Width (w)", params["w"]),
         {:ok, height} <- Params.parse_dimension("Height (h)", params["h"]),
         {:ok, quality} <- Params.parse_quality(params["q"]),
         {:ok, format} <- Params.parse_format(params["f"]),
         {:ok, fit} <- Params.parse_fit(params["fit"]),
         {:ok, upscale} <- Params.parse_upscale(params["upscale"]),
         {:ok, source_uri} <- normalize_source(source, opts),
         :ok <- allow_variant(width, variants[:allowed_widths], "w"),
         :ok <- allow_variant(height, variants[:allowed_heights], "h"),
         :ok <- allow_variant(quality, variants[:allowed_qualities], "q"),
         :ok <- allow_variant(format, variants[:allowed_formats], "f"),
         :ok <- allow_variant(fit, variants[:allowed_fits], "fit") do
      options =
        [
          quality: quality,
          format: format,
          fit: fit,
          upscale: upscale,
          max_upscale_factor: Params.max_upscale_factor()
        ]
        |> maybe_put(:width, width)
        |> maybe_put(:height, height)

      {:ok, source_uri, options}
    end
  end

  defp validate_params(_params, _opts),
    do: {:error, {:bad_request, "Missing 'src' parameter"}}

  defp allow_variant(nil, _allowed, _param), do: :ok
  defp allow_variant(_value, nil, _param), do: :ok

  defp allow_variant(value, allowed, param) do
    if value in allowed, do: :ok, else: {:error, {:forbidden, "#{param} not allowed"}}
  end

  defp normalize_source(source, %{origin: origin, allowed_origins: allowed_origins}) do
    case Params.parse_source(source) do
      {:ok, {:relative, relative}} when not is_nil(origin) ->
        {:ok, origin |> URI.merge(relative) |> URI.to_string()}

      {:ok, {:relative, _relative}} ->
        forbidden_origin()

      {:ok, {:absolute, uri}} ->
        if MapSet.member?(allowed_origins, origin_key(uri)) do
          {:ok, URI.to_string(uri)}
        else
          forbidden_origin()
        end

      {:error, _} = error ->
        error
    end
  end

  defp parse_configured_origin!(source, option) do
    case Params.parse_absolute_source(source) do
      {:ok, %URI{path: path, query: nil, fragment: nil} = uri} when path in [nil, "/"] ->
        uri

      _ ->
        raise ArgumentError,
              "PhoenixImage.Plug :#{option} must use HTTP(S) origins " <>
                "without a path, query, fragment or userinfo"
    end
  end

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

  defp maybe_put(opts, _key, nil), do: opts
  defp maybe_put(opts, key, value), do: Keyword.put(opts, key, value)

  defp maybe_put_upscale_header(conn, %{upscale_skipped: true}),
    do: put_resp_header(conn, "x-phoenix-image-upscale", "skipped")

  defp maybe_put_upscale_header(conn, _meta), do: conn
end
