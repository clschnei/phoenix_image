defmodule PhoenixImage.Params do
  @moduledoc false

  @max_dimension 8192
  @dimension_range 1..@max_dimension
  @quality_range 1..100
  @default_quality 80
  @default_format :webp
  @default_format_name "webp"
  @default_fit :fit
  @default_fit_name "fit"
  @max_upscale_factor 2.0
  @formats %{"webp" => :webp, "avif" => :avif, "jpg" => :jpg, "png" => :png}
  @format_atoms Map.values(@formats)
  @fits %{"fit" => :fit, "crop" => :crop}
  @fit_atoms Map.values(@fits)
  @variant_allowlists [
    allowed_widths: @dimension_range,
    allowed_heights: @dimension_range,
    allowed_qualities: @quality_range,
    allowed_formats: @format_atoms,
    allowed_fits: @fit_atoms
  ]
  @source_authority ~r/\Ahttps?:\/\/([^\/?#]*)/i
  @host_and_port ~r/\A(\[[0-9a-fA-F:.]+\]|[a-zA-Z0-9._-]+)(?::([0-9]+))?\z/

  def max_dimension, do: @max_dimension
  def dimension_range, do: @dimension_range
  def quality_range, do: @quality_range
  def default_quality, do: @default_quality
  def default_format, do: @default_format
  def default_format_name, do: @default_format_name
  def default_fit, do: @default_fit
  def default_fit_name, do: @default_fit_name
  def max_upscale_factor, do: @max_upscale_factor
  def format_atoms, do: @format_atoms
  def fit_atoms, do: @fit_atoms
  def variant_allowlists, do: @variant_allowlists

  def valid_allowlist?([], _allowed), do: true

  def valid_allowlist?([value | rest], allowed),
    do: value in allowed and valid_allowlist?(rest, allowed)

  def valid_allowlist?(_values, _allowed), do: false

  def validate_allowlist!(key, values) do
    allowed = Keyword.fetch!(@variant_allowlists, key)

    unless valid_allowlist?(values, allowed) do
      raise ArgumentError,
            "expected #{inspect(key)} to be a list of values in #{inspect(allowed)}"
    end

    :ok
  end

  def validate_candidate_sizes!(key, [_ | _] = sizes) do
    unless valid_allowlist?(sizes, @dimension_range) do
      raise_invalid_candidate_sizes!(key)
    end

    :ok
  end

  def validate_candidate_sizes!(key, _sizes), do: raise_invalid_candidate_sizes!(key)

  defp raise_invalid_candidate_sizes!(key) do
    raise ArgumentError,
          "expected #{inspect(key)} to be a non-empty list of integers from 1 to #{@max_dimension}"
  end

  def validate_dimension(nil, _field), do: {:ok, nil}

  def validate_dimension(value, _field) when is_integer(value) and value in @dimension_range,
    do: {:ok, value}

  def validate_dimension(_value, field),
    do: {:error, "#{field} must be a whole number from 1 to #{@max_dimension} pixels"}

  def validate_quality(nil), do: {:ok, @default_quality}
  def validate_quality(value) when is_integer(value) and value in @quality_range, do: {:ok, value}
  def validate_quality(_value), do: {:error, "quality must be a whole number from 1 to 100"}

  def validate_format(nil), do: {:ok, @default_format}

  def validate_format(value) when is_binary(value) do
    case Map.fetch(@formats, value) do
      {:ok, _format} = result -> result
      :error -> {:error, "format must be one of webp, avif, jpg, png"}
    end
  end

  def validate_format(_value), do: {:error, "format must be one of webp, avif, jpg, png"}

  def validate_upscale(nil), do: {:ok, false}
  def validate_upscale(value) when is_boolean(value), do: {:ok, value}
  def validate_upscale(_value), do: {:error, "upscale must be a boolean"}

  def validate_fit(nil), do: {:ok, @default_fit_name}
  def validate_fit(value) when value in ["fit", "crop"], do: {:ok, value}
  def validate_fit(_value), do: {:error, "fit must be one of fit, crop"}

  def validate_optimizer_fit(nil), do: {:ok, @default_fit}
  def validate_optimizer_fit(value) when value in @fit_atoms, do: {:ok, value}
  def validate_optimizer_fit(_value), do: {:error, {:bad_request, "fit must be :fit or :crop"}}

  def parse_dimension(_field, value) when value in [nil, ""], do: {:ok, nil}

  def parse_dimension(field, value) do
    parse_integer_in_range(
      value,
      @dimension_range,
      "#{field} must be a whole number from 1 to #{@max_dimension} pixels, or left blank."
    )
  end

  def parse_quality(value) when value in [nil, ""], do: {:ok, @default_quality}

  def parse_quality(value) do
    parse_integer_in_range(
      value,
      @quality_range,
      "Quality (q) must be a whole number from 1 to 100, or left blank."
    )
  end

  def parse_format(nil), do: {:ok, @default_format}

  def parse_format(value) do
    case Map.fetch(@formats, value) do
      {:ok, _format} = result -> result
      :error -> {:error, {:bad_request, "f must be one of webp,avif,jpg,png"}}
    end
  end

  def parse_upscale(nil), do: {:ok, false}
  def parse_upscale("true"), do: {:ok, true}
  def parse_upscale("false"), do: {:ok, false}
  def parse_upscale(_), do: {:error, {:bad_request, "upscale must be true or false"}}

  def parse_fit(nil), do: {:ok, @default_fit}

  def parse_fit(value) do
    case Map.fetch(@fits, value) do
      {:ok, _fit} = result -> result
      :error -> {:error, {:bad_request, "fit must be one of fit,crop"}}
    end
  end

  def parse_source("//" <> _), do: invalid_source()

  def parse_source("/" <> _ = source) do
    case URI.new(source) do
      {:ok, %URI{scheme: nil, host: nil} = relative} -> {:ok, {:relative, relative}}
      _ -> invalid_source()
    end
  end

  def parse_source(source) do
    with {:ok, uri} <- parse_absolute_source(source) do
      {:ok, {:absolute, uri}}
    end
  end

  def parse_absolute_source(source) when is_binary(source) do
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

  def parse_absolute_source(_source), do: invalid_source()

  defp parse_integer_in_range(value, range, message) do
    with true <- is_binary(value),
         {int, ""} <- Integer.parse(value),
         true <- int in range do
      {:ok, int}
    else
      _ -> {:error, {:bad_request, message}}
    end
  end

  defp invalid_source,
    do: {:error, {:bad_request, "src must be an absolute http(s) URL or root-relative path"}}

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
end
