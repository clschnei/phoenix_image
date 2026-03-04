defmodule PhoenixImage.Optimizer do
  @moduledoc """
  The image processing engine for PhoenixImage.
  """

  @doc """
  Processes an image from a source with given options.
  """
  def process(source, options \\ []) do
    case fetch_image(source) do
      {:ok, binary} ->
        do_process(binary, options)

      {:error, reason} ->
        {:error, reason}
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

    with {:ok, image} <- Image.from_binary(binary),
         {:ok, image} <- resize_image(image, width, height),
         {:ok, processed_binary} <- Image.write(image, :memory, suffix: suffix_for(format), quality: quality) do
      mime_type = MIME.type(suffix_for(format) |> String.trim_leading("."))
      {:ok, processed_binary, mime_type}
    else
      {:error, reason} -> {:error, "Image processing failed: #{inspect(reason)}"}
    end
  end

  defp resize_image(image, nil, nil), do: {:ok, image}

  defp resize_image(image, width, height) when is_integer(width) and is_integer(height) do
    # Smart crop to fill dimensions
    Image.thumbnail(image, "#{width}x#{height}")
  end

  defp resize_image(image, width, nil) when is_integer(width) do
    # Resize while maintaining aspect ratio
    Image.resize(image, width)
  end

  defp resize_image(image, nil, height) when is_integer(height) do
    # Resize while maintaining aspect ratio
    # Note: Image.resize(image, width_or_opts) - to resize by height, we need options
    Image.resize(image, %{height: height})
  end

  defp suffix_for(:webp), do: ".webp"
  defp suffix_for(:avif), do: ".avif"
  defp suffix_for(:jpg), do: ".jpg"
  defp suffix_for(:png), do: ".png"
  defp suffix_for(_), do: ".webp"
end
