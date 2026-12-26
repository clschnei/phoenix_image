defmodule PhoenixImage.Optimizer do
  @moduledoc """
  Fetches a remote image and returns encoded bytes directly to Elixir callers.

  Use `process/2` when you need the image in memory, for example to save
  a thumbnail during an import. Supply a trusted absolute HTTP(S) URL.
  The origin checks and relative URL resolution in `PhoenixImage.Plug` do
  not apply to direct calls.

  All calls share a per-BEAM-node admission controller. The `:phx_image`
  application starts it automatically, including without LiveView. If automatic
  application startup is disabled, start `:phx_image` before using the optimizer.

  Static startup configuration and defaults:

      config :phx_image,
        max_concurrent_jobs: 2,
        max_queued_jobs: 20,
        queue_timeout: 5_000

  Concurrency and queue timeout (in milliseconds) must be positive integers.
  Queue capacity is a non-negative integer; zero disables waiting. Invalid
  settings prevent startup. Admission happens before fetching. When all permits
  are in use, requests wait in FIFO admission order without fetching. The
  waiting deadline includes time spent in the controller's mailbox and stops at
  admission. A full queue rejects new requests immediately. Waiting absorbs
  bursts without increasing throughput; keep the queue wait below your HTTP
  request timeout. The Plug returns HTTP 503 for a full queue, expired wait,
  or unavailable controller.

  This limits concurrent pipelines, not per-image memory or libvips threads.
  See [resource protection](guides/resource-protection.md) for shutdown
  behavior, protected modes, input restrictions and separate stage deadlines.
  """

  @typedoc "Output encoder. The installed libvips build must support the format."
  @type format :: :webp | :avif | :jpg | :png

  @typedoc "Resize strategy when both width and height are supplied."
  @type fit :: :fit | :crop

  @type option ::
          {:width, pos_integer()}
          | {:height, pos_integer()}
          | {:quality, 1..100}
          | {:format, format()}
          | {:fit, fit()}
          | {:upscale, boolean()}
          | {:max_upscale_factor, number()}
          | {:cache, PhoenixImage.Cache.config()}

  @typedoc "Whether a requested dimension was reduced to respect the enlargement limit."
  @type metadata :: %{upscale_skipped: boolean()}

  @typedoc "Admission, download, validation or image processing failure."
  @type error_reason ::
          :busy
          | :queue_timeout
          | :unavailable
          | {:bad_request, String.t()}
          | :source_limit
          | :output_limit
          | :memory_limit
          | :unsupported_input
          | :invalid_metadata
          | :not_found
          | :fetch_failed
          | :fetch_timeout
          | :invalid_image
          | :encoder_unavailable
          | :processing_failed

  @type result :: {:ok, binary(), String.t(), metadata()} | {:error, error_reason()}

  @redirect_statuses [301, 302, 303, 307, 308]

  @doc """
  Fetches and processes an image from `source`, returning the result synchronously.
  The pipeline runs in a supervised task. With no dimensions it converts the
  format at the original size (`fit: :crop` is a no-op). One dimension
  preserves the aspect ratio for both `:fit` and `:crop`. Two dimensions with
  `fit: :fit` (the default) fit the image inside the box without cropping; with
  `fit: :crop` they cover the box and center-crop to the exact effective
  dimensions.

      PhoenixImage.Optimizer.process("https://cdn.example.com/photo.jpg",
        width: 800, format: :webp, quality: 85
      )

  Supported options:

  - `:width` positive integer
  - `:height` positive integer
  - `:quality` integer in `1..100`, default `80`
  - `:format` `:webp | :avif | :jpg | :png`, default `:webp`
  - `:fit` `:fit | :crop`, default `:fit`
  - `:upscale` boolean, default `false`
  - `:max_upscale_factor` number above `1`, default `2.0`; applies with `:upscale`
  - `:cache` optional `PhoenixImage.Cache` adapter configuration (`nil`, `false`,
    `module`, or `{module, opts}`); defaults to `nil` (disabled). When enabled,
    dimensions are validated before lookup, cache hits bypass admission and
    upstream fetching, only successful results are stored, and adapter errors
    degrade safely. If `PhoenixImage.CacheKey.build/3` returns
    `{:error, _reason}` (for example, a direct call with an out-of-range
    `:quality`, unknown `:format`, or a source URL containing userinfo),
    caching is bypassed and the pipeline runs directly. See
    [caching](guides/caching.md).

  Returns:

  - `{:ok, binary, mime_type, metadata}` on success, e.g. MIME type
    `"image/webp"` and `%{upscale_skipped: false}`
  - `{:error, {:bad_request, message}}` when a dimension is not a positive integer
    or `:fit` is not `:fit` or `:crop`
  - `{:error, :not_found}` for upstream HTTP 404
  - `{:error, :fetch_timeout}` for an upstream fetch timeout
  - `{:error, :fetch_failed}` for other upstream failures, including non-binary responses
  - `{:error, :invalid_image}` when the downloaded bytes cannot be opened as an image
  - `{:error, :encoder_unavailable}` when libvips has no in-memory encoder for the output format
  - `{:error, :processing_failed}` when resizing or encoding fails
  - `{:error, :busy}` when the waiting queue is full
  - `{:error, :queue_timeout}` when the admission deadline expires before a permit is granted
  - `{:error, :unavailable}` when the controller is unavailable or the job is
    interrupted by a shutdown

  Protected modes also return specific `t:error_reason/0` values for input and
  resource checks. See [troubleshooting](guides/resource-protection.md#troubleshooting).

  When upgrading from 0.4, replace matches on fetch or processing error strings
  with matches on the reason atoms above. Use your own messages
  for display. The success tuple and existing protected and admission reasons
  are unchanged.
  """
  @spec process(String.t()) :: result()
  @spec process(String.t(), [option()]) :: result()
  def process(source, options \\ []) do
    cache = PhoenixImage.Cache.normalize!(Keyword.get(options, :cache))
    transform_options = Keyword.delete(options, :cache)

    with :ok <- validate_request_options(transform_options) do
      case cache do
        nil ->
          coalesce(source, transform_options, fn -> run_pipeline(source, transform_options) end)

        {_adapter, key_opts, _adapter_opts} ->
          process_with_cache(source, transform_options, cache, key_opts)
      end
    end
  end

  defp process_with_cache(source, transform_options, cache, key_opts) do
    case PhoenixImage.CacheKey.build(source, transform_options, key_opts) do
      {:ok, key} ->
        case PhoenixImage.Cache.fetch(cache, key) do
          {:ok, _binary, _mime_type, _metadata} = hit ->
            hit

          :miss ->
            PhoenixImage.Coalescer.run(key, fn ->
              process_and_store(source, transform_options, cache, key)
            end)
        end

      {:error, _reason} ->
        run_pipeline(source, transform_options)
    end
  end

  defp process_and_store(source, transform_options, cache, key) do
    case run_pipeline(source, transform_options) do
      {:ok, binary, mime_type, metadata} = result ->
        PhoenixImage.Cache.store(cache, key, binary, mime_type, metadata)
        result

      error ->
        error
    end
  end

  defp coalesce(source, options, fun) do
    case PhoenixImage.CacheKey.build(source, options) do
      {:ok, key} -> PhoenixImage.Coalescer.run(key, fun)
      {:error, _reason} -> fun.()
    end
  end

  defp run_pipeline(source, options) do
    case Process.whereis(PhoenixImage.Protected) do
      nil ->
        PhoenixImage.Admission.run(fn ->
          with :ok <- validate_request_options(options),
               {:ok, binary} <- fetch_image(source) do
            do_process(binary, options, nil)
          end
        end)

      controller ->
        PhoenixImage.Protected.run(controller, fn limits, reserve ->
          with :ok <- validate_request_options(options),
               :ok <- check_output(options[:width] || 1, options[:height] || 1, limits),
               {:ok, binary, {w, h} = size} <- PhoenixImage.Download.fetch(source, limits),
               {ow, oh} <- output_size(w, h, options),
               :ok <- check_output(ow, oh, limits),
               :ok <- reserve.(byte_size(binary), estimate(w * h, ow * oh, options)) do
            do_process(binary, options, {size, limits})
          end
        end)
    end
  end

  defp validate_request_options(options) do
    with :ok <- validate_dimensions(options),
         {:ok, _fit} <- PhoenixImage.Params.validate_optimizer_fit(Keyword.get(options, :fit)) do
      :ok
    end
  end

  defp validate_dimensions(options) do
    if Enum.all?([options[:width], options[:height]], fn value ->
         is_nil(value) or (is_integer(value) and value > 0)
       end) do
      :ok
    else
      {:error, {:bad_request, "Dimensions must be positive integers"}}
    end
  end

  defp output_size(w, h, opts) do
    case {opts[:width], opts[:height]} do
      {nil, nil} -> {w, h}
      {nil, y} -> {div(w * y + h - 1, h), y}
      {x, nil} -> {x, div(h * x + w - 1, w)}
      box -> box
    end
  end

  defp estimate(source, output, opts) do
    encoder = if opts[:format] == :avif, do: 32, else: 16
    16_777_216 + 16 * source + encoder * output
  end

  defp check_output(w, h, limits) do
    if max(w, h) <= limits.max_output_dimension, do: :ok, else: {:error, :output_limit}
  end

  defp fetch_image(source) do
    request =
      Req.new(source, decode_body: false, redirect: false)
      |> Req.Request.append_request_steps(stream_response: &stream_response/1)
      |> Req.Request.prepend_response_steps(collect_response: &collect_response/1)

    case Req.get(request) do
      {:ok, %{status: status}} when status in @redirect_statuses -> {:error, :fetch_failed}
      {:ok, %{status: 200, body: body}} when is_binary(body) -> {:ok, body}
      {:ok, %{status: 404}} -> {:error, :not_found}
      {:error, %{reason: :timeout}} -> {:error, :fetch_timeout}
      _ -> {:error, :fetch_failed}
    end
  rescue
    error in RuntimeError ->
      # Finch only reraises the NimblePool checkout timeout as a RuntimeError.
      # The original exit stack identifies that path without matching the message.
      case __STACKTRACE__ do
        [{NimblePool, :exit!, 3, _}, {Finch.HTTP1.Pool, :request, 6, _} | _] ->
          {:error, :fetch_timeout}

        stacktrace ->
          reraise error, stacktrace
      end
  end

  defp stream_response(%{adapter: Req.Finch} = request), do: %{request | into: :self}
  defp stream_response(request), do: request

  # Req exposes the status and headers before the async body completes.
  defp collect_response({request, %{status: status, body: %Req.Response.Async{}} = response})
       when status in @redirect_statuses do
    Req.cancel_async_response(response)
    Req.Request.halt(request, %{response | body: ""})
  end

  defp collect_response({request, %{body: %Req.Response.Async{} = body} = response}) do
    # Buffer ordinary responses before Req's normal response steps (including retries).
    body = body |> Enum.to_list() |> IO.iodata_to_binary()
    {%{request | into: nil}, %{response | body: body}}
  rescue
    error in Finch.TransportError ->
      {%{request | into: nil}, %Req.TransportError{reason: error.reason}}

    error in Finch.HTTPError ->
      protocol = if error.module == Mint.HTTP2, do: :http2, else: :http1
      {%{request | into: nil}, %Req.HTTPError{protocol: protocol, reason: error.reason}}

    error in Finch.Error ->
      {%{request | into: nil}, %Req.HTTPError{protocol: :http2, reason: error.reason}}
  end

  defp collect_response(request_response), do: request_response

  defp do_process(binary, options, protection) do
    width = Keyword.get(options, :width)
    height = Keyword.get(options, :height)
    quality = Keyword.get(options, :quality, 80)
    format = Keyword.get(options, :format, :webp)
    fit = Keyword.get(options, :fit, :fit)
    upscale = Keyword.get(options, :upscale, false)
    max_upscale_factor = Keyword.get(options, :max_upscale_factor, 2.0)
    suffix = suffix_for(format)

    with {:ok, image} <- decode_image(binary),
         :ok <- verify_source(image, protection),
         :ok <- check_encoder(suffix),
         {:ok, image, meta} <-
           resize_image(image, width, height, fit, upscale, max_upscale_factor),
         :ok <- verify_output(image, protection),
         {:ok, processed_binary} <- Image.write(image, :memory, suffix: suffix, quality: quality) do
      {:ok, processed_binary, MIME.type(String.trim_leading(suffix, ".")), meta}
    else
      {:error, reason} = error
      when reason in [
             :invalid_image,
             :unsupported_input,
             :invalid_metadata,
             :output_limit,
             :encoder_unavailable
           ] ->
        error

      {:error, _} ->
        {:error, :processing_failed}
    end
  end

  defp decode_image(binary) do
    case Image.from_binary(binary) do
      {:ok, image} -> {:ok, image}
      {:error, _} -> {:error, :invalid_image}
    end
  end

  defp verify_source(_, nil), do: :ok

  defp verify_source(image, {size, _}) do
    cond do
      Image.pages(image) != 1 -> {:error, :unsupported_input}
      {Image.width(image), Image.height(image)} != size -> {:error, :invalid_metadata}
      true -> :ok
    end
  end

  defp verify_output(_, nil), do: :ok

  defp verify_output(image, {_, limits}),
    do: check_output(Image.width(image), Image.height(image), limits)

  defp check_encoder(suffix) do
    case Vix.Vips.Foreign.find_save_buffer(suffix) do
      {:ok, _} -> :ok
      {:error, _} -> {:error, :encoder_unavailable}
    end
  end

  defp resize_image(image, nil, nil, _fit, _upscale, _max_factor),
    do: {:ok, image, %{upscale_skipped: false}}

  defp resize_image(image, width, height, fit, upscale, max_factor)
       when is_integer(width) and is_integer(height) do
    {effective_width, effective_height, skipped?} =
      constrain_requested_size(image, width, height, upscale, max_factor)

    crop_mode = if fit == :crop, do: :center, else: :none

    # Fit inside the box (:none) or cover and center-crop (:center).
    case Image.thumbnail(image, "#{effective_width}x#{effective_height}", crop: crop_mode) do
      {:ok, resized} -> {:ok, resized, %{upscale_skipped: skipped?}}
      error -> error
    end
  end

  defp resize_image(image, width, nil, _fit, upscale, max_factor) when is_integer(width) do
    {effective_width, skipped?} = constrain_width(image, width, upscale, max_factor)

    # Resize while maintaining aspect ratio, specifying width
    # Using a large height ensures width is the constraining factor for portrait images
    case Image.thumbnail(image, effective_width, height: 100_000_000) do
      {:ok, resized} -> {:ok, resized, %{upscale_skipped: skipped?}}
      error -> error
    end
  end

  defp resize_image(image, nil, height, _fit, upscale, max_factor) when is_integer(height) do
    {effective_height, skipped?} = constrain_height(image, height, upscale, max_factor)

    # Resize while maintaining aspect ratio, specifying height
    # Using a large width ensures height is the constraining factor
    case Image.thumbnail(image, 100_000_000, height: effective_height) do
      {:ok, resized} -> {:ok, resized, %{upscale_skipped: skipped?}}
      error -> error
    end
  end

  defp constrain_requested_size(image, width, height, upscale, max_factor) do
    source_width = Image.width(image)
    source_height = Image.height(image)
    ratio = upscale_ratio(upscale, max_factor)

    max_width = trunc(Float.floor(source_width * ratio))
    max_height = trunc(Float.floor(source_height * ratio))
    effective_width = min(width, max_width)
    effective_height = min(height, max_height)
    skipped? = effective_width < width or effective_height < height
    {effective_width, effective_height, skipped?}
  end

  defp constrain_width(image, width, upscale, max_factor) do
    source_width = Image.width(image)
    max_width = trunc(Float.floor(source_width * upscale_ratio(upscale, max_factor)))
    effective_width = min(width, max_width)
    {effective_width, effective_width < width}
  end

  defp constrain_height(image, height, upscale, max_factor) do
    source_height = Image.height(image)
    max_height = trunc(Float.floor(source_height * upscale_ratio(upscale, max_factor)))
    effective_height = min(height, max_height)
    {effective_height, effective_height < height}
  end

  defp upscale_ratio(true, max_factor) when is_number(max_factor) and max_factor > 1.0,
    do: max_factor

  defp upscale_ratio(_, _), do: 1.0

  defp suffix_for(:webp), do: ".webp"
  defp suffix_for(:avif), do: ".avif"
  defp suffix_for(:jpg), do: ".jpg"
  defp suffix_for(:png), do: ".png"
  defp suffix_for(_), do: ".webp"
end
