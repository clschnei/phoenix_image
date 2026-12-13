defmodule PhoenixImage.Download do
  @moduledoc false
  alias PhoenixImage.Probe

  def fetch(source, limits) do
    req = Finch.build(:get, source, [{"accept-encoding", "identity"}])

    case Finch.stream_while(req, PhoenixImage.HTTP, {<<>>, nil}, &consume(&1, &2, limits),
           receive_timeout: limits.fetch_timeout,
           pool_timeout: limits.fetch_timeout
         ) do
      {:ok, {:error, _} = error} ->
        error

      {:ok, {body, nil}} ->
        with {:ok, size} <- Probe.read(body, limits), do: {:ok, body, size}

      {:ok, {body, size}} ->
        {:ok, body, size}

      {:error, %{reason: :timeout}, _} ->
        {:error, :fetch_timeout}

      {:error, _, _} ->
        {:error, :fetch_failed}
    end
  rescue
    _ in [ArgumentError, RuntimeError] -> {:error, :fetch_failed}
  end

  def consume({:status, 200}, acc, _), do: {:cont, acc}
  def consume({:status, 404}, _, _), do: {:halt, {:error, :not_found}}
  def consume({:status, _}, _, _), do: {:halt, {:error, :fetch_failed}}

  def consume({:headers, headers}, acc, limits) do
    Enum.reduce_while(headers, {:cont, acc}, fn
      {"content-length", value}, result ->
        case Integer.parse(value) do
          {n, ""} when n > limits.max_bytes -> {:halt, {:halt, {:error, :source_limit}}}
          {n, ""} when n >= 0 -> {:cont, result}
          _ -> {:halt, {:halt, {:error, :fetch_failed}}}
        end

      {"content-encoding", encoding}, _ when encoding != "identity" ->
        {:halt, {:halt, {:error, :unsupported_input}}}

      _, result ->
        {:cont, result}
    end)
  end

  def consume({:data, chunk}, {body, size}, limits) do
    if byte_size(body) + byte_size(chunk) > limits.max_bytes do
      {:halt, {:error, :source_limit}}
    else
      body = <<body::binary, chunk::binary>>

      if is_nil(size) and byte_size(body) >= limits.probe_bytes do
        case Probe.read(body, limits) do
          {:ok, dimensions} -> {:cont, {body, dimensions}}
          error -> {:halt, error}
        end
      else
        {:cont, {body, size}}
      end
    end
  end

  def consume({:trailers, _}, acc, _), do: {:cont, acc}
end
