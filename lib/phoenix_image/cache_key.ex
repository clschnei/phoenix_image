defmodule PhoenixImage.CacheKey do
  @moduledoc """
  Builds deterministic, opaque cache keys for optimized image variants.

  A cache key uniquely identifies an optimized image output without exposing the
  source URL, nested query parameters, or credentials in storage names.

  Each key is derived from a length-prefixed canonical preimage containing:

  1. The cache key schema version (`schema_version/0`, currently `"v1"`).
  2. The application namespace (`:namespace`, default `"default"`).
  3. The transformation and encoder version (`:version`, default
     `transform_version/0`).
  4. The canonicalized absolute HTTP(S) source URL (preserving path casing,
     nested query strings, and source version parameters, while normalizing
     scheme, host, default port, and query parameter order, and stripping
     fragments).
  5. The effective normalized transformation options (`:width`, `:height`,
     `:quality`, `:format`, `:upscale`, effective `:max_upscale_factor`, and
     non-default `:fit`).

  The preimage is hashed with SHA-256 and formatted as:

      phoenix_image:v1:<64 lowercase hex characters>

  Because keys are opaque digests, raw source URLs and secret query parameters
  (such as signed upstream tokens) never appear in storage names.

  See [caching](guides/caching.md) for canonicalization rules, invalidation,
  expiry, authorization-before-lookup requirements, and namespace isolation.
  """

  @schema_version "v1"
  @default_transform_version "1"
  @default_namespace "default"
  @default_quality 80
  @default_format :webp
  @default_fit :fit
  @default_upscale false
  @default_max_upscale_factor 2.0
  @allowed_formats [:webp, :avif, :jpg, :png]
  @allowed_fits [:fit, :crop]
  @transform_keys [:width, :height, :quality, :format, :fit, :upscale, :max_upscale_factor]
  @key_opt_keys [:namespace, :version]
  @source_authority ~r/\Ahttps?:\/\/([^\/?#]*)/i
  @host_and_port ~r/\A(\[[0-9a-fA-F:.]+\]|[a-zA-Z0-9._-]+)(?::([0-9]+))?\z/

  @type transform_option ::
          {:width, pos_integer() | nil}
          | {:height, pos_integer() | nil}
          | {:quality, 1..100}
          | {:format, PhoenixImage.Optimizer.format()}
          | {:fit, PhoenixImage.Optimizer.fit()}
          | {:upscale, boolean()}
          | {:max_upscale_factor, number()}

  @type key_option ::
          {:namespace, String.t()}
          | {:version, String.t()}

  @type error_reason :: :invalid_source | :invalid_options

  @doc """
  Returns the cache key schema version used as the key prefix and domain tag.
  """
  @spec schema_version() :: String.t()
  def schema_version, do: @schema_version

  @doc """
  Returns the default transformation and encoder version.
  """
  @spec transform_version() :: String.t()
  def transform_version, do: @default_transform_version

  @doc """
  Builds an opaque cache key string for `source` and the given options.

  `source` must be an absolute HTTP(S) URL without userinfo. Resolve
  root-relative paths against the trusted origin before building a key.

  `transform_opts` accepts the same option names and defaults as
  `PhoenixImage.Optimizer.process/2`:

  - `:width` - positive integer or `nil` (default `nil`)
  - `:height` - positive integer or `nil` (default `nil`)
  - `:quality` - integer in `1..100` (default `80`)
  - `:format` - `:webp | :avif | :jpg | :png` (default `:webp`)
  - `:fit` - `:fit | :crop` (default `:fit`); omitted from the preimage when
    `:fit` or when either `:width` or `:height` is `nil` (since `:crop` is a
    no-op without both dimensions) to preserve existing `v1` key hashes;
    otherwise appends `{"fit", "crop"}`
  - `:upscale` - boolean (default `false`)
  - `:max_upscale_factor` - number greater than `1.0` (default `2.0`);
    ignored for key derivation when `:upscale` is `false`

  `key_opts` accepts:

  - `:namespace` - non-empty UTF-8 string isolating cache entries across
    applications, tenants, or environments (default `"default"`)
  - `:version` - non-empty UTF-8 string identifying the transformation and
    encoder version (default `transform_version/0`)

  ## Examples

      iex> PhoenixImage.CacheKey.build("https://cdn.example.com/photo.jpg", width: 800)
      {:ok, "phoenix_image:v1:54b7d72e70c65b479396fa6e4ee6a9e1c65b48ed62d61e7bbda2d844abbe85c2"}

  """
  @spec build(String.t(), [transform_option()], [key_option()]) ::
          {:ok, String.t()} | {:error, error_reason()}
  def build(source, transform_opts \\ [], key_opts \\ []) do
    with {:ok, canonical} <- canonical_source(source),
         {:ok, normalized_transform} <- normalize_transform_opts(transform_opts),
         {:ok, normalized_key_opts} <- normalize_key_opts(key_opts) do
      preimage = encode_preimage(canonical, normalized_transform, normalized_key_opts)
      digest = :crypto.hash(:sha256, preimage) |> Base.encode16(case: :lower)
      {:ok, "phoenix_image:#{@schema_version}:#{digest}"}
    end
  end

  @doc """
  Same as `build/3`, but raises `ArgumentError` if the source or options are invalid.
  """
  @spec build!(String.t(), [transform_option()], [key_option()]) :: String.t()
  def build!(source, transform_opts \\ [], key_opts \\ []) do
    case build(source, transform_opts, key_opts) do
      {:ok, key} -> key
      {:error, :invalid_source} -> raise ArgumentError, "invalid cache key source URL"
      {:error, :invalid_options} -> raise ArgumentError, "invalid cache key options"
    end
  end

  @doc """
  Canonicalizes an absolute HTTP(S) source URL.

  Normalization rules:

  - Lowercases scheme (`http` or `https`) and hostname.
  - Canonicalizes IPv6 literals (for example, `[2001:0db8::1]` becomes
    `[2001:db8::1]`).
  - Removes default ports (`80` for `http`, `443` for `https`) and strips
    leading zeros from explicit ports.
  - Uses `"/"` when the path is empty.
  - Preserves path casing, percent-encoding, nested queries, and source version
    parameters.
  - Sorts query pairs lexicographically by raw `{key, value}` so reordered
    parameters share the same identity, and drops an empty query (`?`).
  - Strips URI fragments (`#...`).
  - Rejects non-HTTP(S) schemes, missing hosts, relative paths, userinfo, and
    malformed ports.

  Do not use the returned string directly as a storage name or log entry: it
  may contain upstream query secrets.
  """
  @spec canonical_source(String.t()) :: {:ok, String.t()} | {:error, :invalid_source}
  def canonical_source(source) when is_binary(source) do
    with true <- String.valid?(source),
         [authority] <- Regex.run(@source_authority, source, capture: :all_but_first),
         {:ok, normalized_host, port} <- parse_authority(authority),
         {:ok, %URI{scheme: scheme} = uri} when is_binary(scheme) <- parse_uri(source) do
      normalized_scheme = String.downcase(scheme, :ascii)
      normalized_port = normalize_port(normalized_scheme, port)
      normalized_path = normalize_path(uri.path)
      normalized_query = normalize_query(uri.query)

      canonical =
        %URI{
          scheme: normalized_scheme,
          host: normalized_host,
          port: normalized_port,
          path: normalized_path,
          query: normalized_query,
          fragment: nil
        }
        |> URI.to_string()

      {:ok, canonical}
    else
      _ -> {:error, :invalid_source}
    end
  end

  def canonical_source(_), do: {:error, :invalid_source}

  defp parse_authority(authority) do
    with false <- String.contains?(authority, "@"),
         captures when is_list(captures) <-
           Regex.run(@host_and_port, authority, capture: :all_but_first) do
      parse_host_and_port(captures)
    else
      _ -> :error
    end
  end

  defp parse_host_and_port([host]) do
    case parse_host(host) do
      {:ok, normalized_host} -> {:ok, normalized_host, nil}
      :error -> :error
    end
  end

  defp parse_host_and_port([host, raw_port]) do
    trimmed = String.trim_leading(raw_port, "0")

    with true <- byte_size(trimmed) in 1..5,
         {port, ""} when port in 1..65_535 <- Integer.parse(trimmed),
         {:ok, normalized_host} <- parse_host(host) do
      {:ok, normalized_host, port}
    else
      _ -> :error
    end
  end

  defp parse_host("[" <> literal) do
    address = literal |> String.trim_trailing("]") |> String.to_charlist()

    case :inet.parse_ipv6strict_address(address) do
      {:ok, parsed} -> {:ok, parsed |> :inet.ntoa() |> List.to_string()}
      {:error, _} -> :error
    end
  end

  defp parse_host(host) do
    name = host |> String.replace_suffix(".", "") |> String.downcase(:ascii)

    if byte_size(name) <= 253 and
         Enum.all?(String.split(name, "."), &(byte_size(&1) in 1..63)) do
      {:ok, name}
    else
      :error
    end
  end

  defp parse_uri(source) do
    case URI.new(source) do
      {:ok, uri} -> {:ok, uri}
      {:error, _} -> :error
    end
  end

  defp normalize_port("http", 80), do: nil
  defp normalize_port("https", 443), do: nil
  defp normalize_port(_scheme, port), do: port

  defp normalize_path(path) when path in [nil, ""], do: "/"
  defp normalize_path(path), do: path

  defp normalize_query(query) when query in [nil, ""], do: nil

  defp normalize_query(query) do
    query
    |> :binary.split("&", [:global])
    |> Enum.reject(&(&1 == ""))
    |> case do
      [] ->
        nil

      pairs ->
        pairs
        |> Enum.map(&split_query_pair/1)
        |> Enum.sort()
        |> Enum.map_join("&", &join_query_pair/1)
    end
  end

  defp split_query_pair(pair) do
    case :binary.split(pair, "=") do
      [key, value] -> {key, value}
      [key] -> {key, nil}
    end
  end

  defp join_query_pair({key, nil}), do: key
  defp join_query_pair({key, value}), do: key <> "=" <> value

  defp normalize_transform_opts(opts) when is_list(opts) do
    with true <- Keyword.keyword?(opts),
         true <- valid_option_keys?(opts, @transform_keys),
         {:ok, width} <- normalize_dimension(Keyword.get(opts, :width)),
         {:ok, height} <- normalize_dimension(Keyword.get(opts, :height)),
         {:ok, quality} <- normalize_quality(Keyword.get(opts, :quality, @default_quality)),
         {:ok, format} <- normalize_format(Keyword.get(opts, :format, @default_format)),
         {:ok, fit} <- normalize_fit(Keyword.get(opts, :fit, @default_fit)),
         {:ok, upscale} <- normalize_upscale(Keyword.get(opts, :upscale, @default_upscale)),
         {:ok, max_upscale_factor} <-
           normalize_max_upscale_factor(
             upscale,
             Keyword.get(opts, :max_upscale_factor, @default_max_upscale_factor)
           ) do
      {:ok,
       %{
         width: width,
         height: height,
         quality: quality,
         format: format,
         fit: fit,
         upscale: upscale,
         max_upscale_factor: max_upscale_factor
       }}
    else
      _ -> {:error, :invalid_options}
    end
  end

  defp normalize_transform_opts(_), do: {:error, :invalid_options}

  defp normalize_dimension(nil), do: {:ok, nil}
  defp normalize_dimension(value) when is_integer(value) and value > 0, do: {:ok, value}
  defp normalize_dimension(_), do: :error

  defp normalize_quality(value) when is_integer(value) and value in 1..100, do: {:ok, value}
  defp normalize_quality(_), do: :error

  defp normalize_format(value) when value in @allowed_formats, do: {:ok, value}
  defp normalize_format(_), do: :error

  defp normalize_fit(value) when value in @allowed_fits, do: {:ok, value}
  defp normalize_fit(_), do: :error

  defp normalize_upscale(value) when is_boolean(value), do: {:ok, value}
  defp normalize_upscale(_), do: :error

  defp normalize_max_upscale_factor(false, factor) when is_number(factor) and factor > 1.0 do
    case to_finite_float(factor) do
      {:ok, _float} -> {:ok, nil}
      :error -> :error
    end
  end

  defp normalize_max_upscale_factor(true, factor) when is_number(factor) and factor > 1.0 do
    case to_finite_float(factor) do
      {:ok, float} -> {:ok, :erlang.float_to_binary(float, [:compact, decimals: 10])}
      :error -> :error
    end
  end

  defp normalize_max_upscale_factor(_, _), do: :error

  defp to_finite_float(factor) do
    {:ok, factor * 1.0}
  rescue
    ArithmeticError -> :error
  end

  defp normalize_key_opts(opts) when is_list(opts) do
    with true <- Keyword.keyword?(opts),
         true <- valid_option_keys?(opts, @key_opt_keys),
         {:ok, namespace} <- normalize_label(Keyword.get(opts, :namespace, @default_namespace)),
         {:ok, version} <-
           normalize_label(Keyword.get(opts, :version, @default_transform_version)) do
      {:ok, %{namespace: namespace, version: version}}
    else
      _ -> {:error, :invalid_options}
    end
  end

  defp normalize_key_opts(_), do: {:error, :invalid_options}

  defp valid_option_keys?(opts, allowed_keys) do
    keys = Keyword.keys(opts)
    Enum.all?(keys, &(&1 in allowed_keys)) and length(keys) == length(Enum.uniq(keys))
  end

  defp normalize_label(value) when is_binary(value) and byte_size(value) > 0 do
    if String.valid?(value), do: {:ok, value}, else: :error
  end

  defp normalize_label(_), do: :error

  defp encode_preimage(canonical_source, transform, key_opts) do
    fields = [
      {"schema", @schema_version},
      {"namespace", key_opts.namespace},
      {"version", key_opts.version},
      {"source", canonical_source},
      {"width", encode_optional_int(transform.width)},
      {"height", encode_optional_int(transform.height)},
      {"quality", Integer.to_string(transform.quality)},
      {"format", Atom.to_string(transform.format)},
      {"upscale", Atom.to_string(transform.upscale)},
      {"max_upscale_factor", transform.max_upscale_factor || ""}
    ]

    # Omit "fit" when default (:fit) or when either dimension is nil (crop is a
    # no-op without both dimensions) to preserve existing v1 cache key hashes.
    fields =
      if transform.fit == :crop and is_integer(transform.width) and is_integer(transform.height) do
        fields ++ [{"fit", "crop"}]
      else
        fields
      end

    Enum.map(fields, fn {field, value} -> [frame(field), frame(value)] end)
  end

  defp encode_optional_int(nil), do: ""
  defp encode_optional_int(value), do: Integer.to_string(value)

  # Length-prefix each field and value so arbitrary bytes (including colons,
  # newlines, and delimiters) cannot collide across adjacent fields.
  defp frame(value) do
    [Integer.to_string(byte_size(value)), ":", value, ";"]
  end
end
