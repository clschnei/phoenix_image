defmodule PhoenixImage.Optimizer do
  @moduledoc """
  Internal image processing engine used by `PhoenixImage.Plug`.
  """

  @doc """
  Fetches and processes an image from `source`.

  Supported options:

  - `:width` positive integer
  - `:height` positive integer
  - `:quality` integer in `1..100`
  - `:format` `:webp | :avif | :jpg | :png`

  Returns:

  - `{:ok, binary, mime_type}` on success
  - `{:error, reason}` on fetch/processing failures
  """
  def process(source, options \\ []) do
    with {:ok, binary} <- fetch_image(source) do
      do_process(binary, options)
    end
  end

  defp fetch_image(source) do
    case Req.get(source) do
      {:ok, %{status: 200, body: body}} -> {:ok, body}
      {:ok, %{status: status}} -> {:error, "Failed to fetch image: status #{status}"}
      {:error, reason} -> {:error, "Failed to fetch image: #{inspect(reason)}"}
    end
  end

  defp do_process(binary, options) do
    width = Keyword.get(options, :width)
    height = Keyword.get(options, :height)
    quality = Keyword.get(options, :quality, 80)
    format = Keyword.get(options, :format, :webp)
    suffix = suffix_for(format)

    with {:ok, image} <- Image.from_binary(binary),
         :ok <- check_format_support(suffix),
         {:ok, image} <- resize_image(image, width, height),
         {:ok, processed_binary} <- Image.write(image, :memory, suffix: suffix, quality: quality) do
      {:ok, processed_binary, MIME.type(String.trim_leading(suffix, "."))}
    else
      {:error, :unsupported_format} ->
        {:error,
         "Unsupported format: #{format}. Your libvips installation might be missing the required encoder (e.g., libwebp, libavif)."}

      {:error, reason} ->
        {:error, "Image processing failed: #{inspect(reason)}"}
    end
  end

  defp check_format_support(suffix) do
    case Vix.Vips.Foreign.get_suffixes() do
      {:ok, suffixes} ->
        if suffix in suffixes, do: :ok, else: {:error, :unsupported_format}

      _ ->
        # If we can't get suffixes, we proceed and let Image.write/3 handle it
        :ok
    end
  end

  defp resize_image(image, nil, nil), do: {:ok, image}

  defp resize_image(image, width, height) when is_integer(width) and is_integer(height) do
    # Fit within the requested box while preserving aspect ratio.
    Image.thumbnail(image, "#{width}x#{height}", crop: :none)
  end

  defp resize_image(image, width, nil) when is_integer(width) do
    # Resize while maintaining aspect ratio, specifying width
    Image.thumbnail(image, width)
  end

  defp resize_image(image, nil, height) when is_integer(height) do
    # Resize while maintaining aspect ratio, specifying height
    # Using a large width ensures height is the constraining factor
    Image.thumbnail(image, 100_000_000, height: height)
  end

  defp suffix_for(:webp), do: ".webp"
  defp suffix_for(:avif), do: ".avif"
  defp suffix_for(:jpg), do: ".jpg"
  defp suffix_for(:png), do: ".png"
  defp suffix_for(_), do: ".webp"
end
