defmodule PhoenixImage.Probe do
  @moduledoc false

  def read(body, limits) do
    prefix = binary_part(body, 0, min(byte_size(body), limits.probe_bytes))

    case dimensions(prefix) do
      {w, h} when is_integer(w) and w > 0 and h > 0 ->
        if max(w, h) <= limits.max_dimension and w * h <= limits.max_pixels,
          do: {:ok, {w, h}},
          else: {:error, :source_limit}

      {:error, _} = error ->
        error

      _ ->
        {:error, :invalid_metadata}
    end
  end

  # An APNG animation control chunk must precede the first IDAT.
  defp dimensions(<<137, "PNG\r\n", 26, 10, 13::32, "IHDR", w::32, h::32, _::72, rest::binary>>),
    do: png(rest, {w, h})

  defp dimensions(<<255, 216, rest::binary>>), do: jpeg(rest, nil)

  defp dimensions(
         <<"RIFF", _::32, "WEBPVP8X", 10::little-32, flags, _::24, w::little-24, h::little-24,
           _::binary>>
       ) do
    if Bitwise.band(flags, 2) == 0, do: {w + 1, h + 1}, else: {:error, :unsupported_input}
  end

  defp dimensions(<<"RIFF", _::32, "WEBPVP8L", _::32, 47, bits::little-32, _::binary>>),
    do: {1 + Bitwise.band(bits, 16383), 1 + Bitwise.band(Bitwise.bsr(bits, 14), 16383)}

  defp dimensions(
         <<"RIFF", _::32, "WEBPVP8 ", _::32, _::24, 157, 1, 42, w::little-16, h::little-16,
           _::binary>>
       ),
       do: {Bitwise.band(w, 16383), Bitwise.band(h, 16383)}

  defp dimensions(<<137, "PNG", _::binary>>), do: nil
  defp dimensions(<<"RIFF", _::32, "WEBP", _::binary>>), do: nil
  defp dimensions(_), do: {:error, :unsupported_input}

  defp png(<<_::32, "IDAT", _::binary>>, size), do: size
  defp png(<<_::32, "acTL", _::binary>>, _), do: {:error, :unsupported_input}
  defp png(<<n::32, _::32, _::binary-size(n), _::32, rest::binary>>, size), do: png(rest, size)
  defp png(_, _), do: nil

  defp jpeg(<<255, 255, _::binary>> = data, size),
    do: jpeg(binary_part(data, 1, byte_size(data) - 1), size)

  defp jpeg(<<255, 218, _::binary>>, size), do: size
  defp jpeg(<<255, 226, _::16, "MPF", 0, _::binary>>, _), do: {:error, :unsupported_input}

  defp jpeg(<<255, marker, len::16, data::binary-size(len - 2), rest::binary>>, size) do
    case {marker, data} do
      {sof, <<_, h::16, w::16, _::binary>>} when sof in [192, 193, 194] ->
        if is_nil(size), do: jpeg(rest, {w, h})

      _ ->
        jpeg(rest, size)
    end
  end

  defp jpeg(_, _), do: nil
end
