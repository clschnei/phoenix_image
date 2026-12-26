defmodule PhoenixImage.Signing do
  @moduledoc """
  Issues signed optimization URLs on the server, without Phoenix or LiveView.

  Enable verification on the Plug with `signing: {MyApp.ImageKeys, :signing_key}`.
  The zero-arity provider is called at runtime and must return a binary of at
  least 32 bytes. See [remote images](guides/remote-images.md) for configuration.
  """

  @param_keys ~w(src w h q f fit upscale)
  @signed_keys @param_keys ++ ["exp"]
  @query_keys ["sig" | @signed_keys]
  @max_query_bytes 1_000_000
  @max_expiry 9_223_372_036_854_775_807
  @max_expiry_digits 19
  # RFC 3986 path characters: pchar and the slash separator.
  @encoded_route_path ~r"\A/(?!/)(?:[A-Za-z0-9._~!$&'()*+,;=:@/-]|%[0-9A-Fa-f]{2})*\z"
  @dot_segment ~r"/(?:\.|%2[eE]){1,2}(?:/|\z)"

  @doc """
  Builds a signed URL for a canonical, URL-encoded, root-relative optimizer route.

  The path must use RFC 3986 path characters with well-formed percent escapes.
  Literal or percent-encoded `.` and `..` segments are rejected. The supplied
  path is emitted unchanged and must match the request path seen by the Plug.

  Pass the exact decoded source and transformations as a map (atom or string
  keys) or keyword list. Values are strings; integers for `w`, `h`, `q`,
  booleans for `upscale`, and atoms `:fit`/`:crop` for `fit` are also accepted.
  Omit unused parameters. Pass the
  original source URL, including any nested query, without outer escaping.
  Raises `ArgumentError` if the complete encoded query, including the signature,
  exceeds 1,000,000 bytes.

  `:key_provider` is `{module, function}`. Optional `:expires_at` is a positive
  Unix timestamp in seconds; the URL stops working at that second.

      PhoenixImage.Signing.sign_url("/images/optimize", %{src: "/logo.png", w: 320},
        key_provider: {MyApp.ImageKeys, :signing_key},
        expires_at: System.system_time(:second) + 300
      )
  """
  @spec sign_url(String.t(), map() | keyword(), keyword()) :: String.t()
  def sign_url(path, params, opts), do: signer!(path, opts).(params)

  @doc false
  def signer!(path, opts) do
    provider = provider!(opts[:key_provider])
    expires_at = opts[:expires_at]

    unless is_binary(path) and Regex.match?(@encoded_route_path, path) and
             not Regex.match?(@dot_segment, path) do
      raise ArgumentError,
            "signed optimizer URL requires a canonical URL-encoded root-relative path"
    end

    unless is_nil(expires_at) or
             (is_integer(expires_at) and expires_at in 1..@max_expiry) do
      raise ArgumentError, "expires_at must be a positive Unix timestamp in seconds"
    end

    case fetch_key(provider) do
      {:ok, key} ->
        fn params -> encode_url(path, params, expires_at, key) end

      :error ->
        raise ArgumentError, "image signing key provider must return at least 32 bytes"
    end
  end

  @doc false
  def provider!({module, function} = provider) when is_atom(module) and is_atom(function),
    do: provider

  def provider!(_),
    do: raise(ArgumentError, "image signing requires a {module, function} key provider")

  @doc false
  def verify(path, query, provider, now \\ System.system_time(:second)) do
    with true <- byte_size(query) <= @max_query_bytes,
         {:ok, %{"src" => _, "sig" => sig} = params} <- decode_query(query, %{}),
         true <- byte_size(sig) == 43,
         true <- unexpired?(params["exp"], now),
         {:ok, key} <- fetch_key(provider),
         true <- Plug.Crypto.secure_compare(mac(path, canonical_query(params), key), sig) do
      {:ok, Map.take(params, @param_keys)}
    else
      _ -> {:error, :invalid_signature}
    end
  end

  defp encode_url(path, params, expires_at, key) do
    unless is_map(params) or is_list(params) do
      raise ArgumentError, "image signing parameters must be a map or keyword list"
    end

    params = Enum.reduce(params, %{}, &put_signing_param!/2)

    unless Map.has_key?(params, "src") do
      raise ArgumentError, "image signing requires a src parameter"
    end

    params =
      if expires_at, do: Map.put(params, "exp", Integer.to_string(expires_at)), else: params

    query = canonical_query(params)
    signed_query = query <> "&sig=" <> mac(path, query, key)

    if byte_size(signed_query) > @max_query_bytes do
      raise ArgumentError, "signed optimizer query exceeds #{@max_query_bytes} bytes"
    end

    path <> "?" <> signed_query
  end

  defp put_signing_param!({key, value}, params) when is_atom(key),
    do: put_signing_param!({Atom.to_string(key), value}, params)

  defp put_signing_param!({key, value}, params) when key in ~w(w h q) and is_integer(value),
    do: put_signing_param!({key, Integer.to_string(value)}, params)

  defp put_signing_param!({"upscale", value}, params) when is_boolean(value),
    do: put_signing_param!({"upscale", Atom.to_string(value)}, params)

  defp put_signing_param!({"fit", value}, params) when value in [:fit, :crop],
    do: put_signing_param!({"fit", Atom.to_string(value)}, params)

  defp put_signing_param!({key, value}, params)
       when key in @param_keys and is_binary(value) and not is_map_key(params, key) do
    if String.valid?(value), do: Map.put(params, key, value), else: invalid_params!()
  end

  defp put_signing_param!(_, _), do: invalid_params!()

  defp invalid_params!, do: raise(ArgumentError, "invalid image signing parameters")

  # Decode the raw query before Plug can collapse duplicate keys or interpret brackets.
  # The verified map is also the input to request validation.
  defp decode_query(query, params) do
    [pair | rest] = :binary.split(query, "&")

    with [raw_key, raw_value] <- :binary.split(pair, "="),
         {:ok, key} when key in @query_keys and not is_map_key(params, key) <- decode(raw_key),
         {:ok, value} <- decode(raw_value) do
      params = Map.put(params, key, value)

      case rest do
        [remaining] -> decode_query(remaining, params)
        [] -> {:ok, params}
      end
    else
      _ -> :error
    end
  end

  defp decode(raw) do
    unless Regex.match?(~r/%(?![0-9a-fA-F]{2})/, raw) do
      value = URI.decode_www_form(raw)
      if String.valid?(value), do: {:ok, value}, else: :error
    end
  end

  defp canonical_query(params) do
    for key <- @signed_keys, {:ok, value} <- [Map.fetch(params, key)] do
      {key, value}
    end
    |> URI.encode_query(:rfc3986)
  end

  defp mac(path, query, key) do
    payload = ["phoenix-image-url-v1\n", URI.encode_www_form(path), "\n", query]
    :crypto.mac(:hmac, :sha256, key, payload) |> Base.url_encode64(padding: false)
  end

  defp unexpired?(nil, _now), do: true

  defp unexpired?(<<first, _::binary>> = expiry, now)
       when first in ?1..?9 and byte_size(expiry) <= @max_expiry_digits do
    case Integer.parse(expiry) do
      {seconds, ""} -> seconds <= @max_expiry and now < seconds
      _ -> false
    end
  end

  defp unexpired?(_, _now), do: false

  defp fetch_key({module, function}) do
    case apply(module, function, []) do
      key when is_binary(key) and byte_size(key) >= 32 -> {:ok, key}
      _ -> :error
    end
  rescue
    # Provider errors may contain sensitive data. Fail closed without exposing them.
    _error -> :error
  end
end
