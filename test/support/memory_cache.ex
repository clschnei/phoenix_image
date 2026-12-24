defmodule PhoenixImage.Test.MemoryCache do
  @moduledoc """
  Testing-only in-memory `PhoenixImage.Cache` adapter backed by an `Agent`.

  Supports deterministic clock injection for expiry tests, lookup/store call
  counters, and fault injection for failure-degradation tests.
  """

  @behaviour PhoenixImage.Cache

  use Agent

  @type fault ::
          nil
          | {:error, term()}
          | {:raise, String.t()}
          | {:exit, term()}
          | {:throw, term()}
          | {:return, term()}

  @spec start_link(keyword()) :: Agent.on_start()
  def start_link(opts \\ []) do
    clock = Keyword.get(opts, :clock, fn -> System.monotonic_time(:millisecond) end)

    state = %{
      entries: %{},
      clock: clock,
      get_count: 0,
      put_count: 0,
      get_fault: nil,
      put_fault: nil,
      seen_keys: []
    }

    Agent.start_link(fn -> state end, Keyword.take(opts, [:name]))
  end

  @spec stats(Agent.agent()) :: %{get_count: non_neg_integer(), put_count: non_neg_integer()}
  def stats(cache) do
    Agent.get(cache, fn state ->
      %{get_count: state.get_count, put_count: state.put_count}
    end)
  end

  @spec seen_keys(Agent.agent()) :: [PhoenixImage.Cache.key()]
  def seen_keys(cache) do
    Agent.get(cache, fn state -> Enum.reverse(state.seen_keys) end)
  end

  @spec set_get_fault(Agent.agent(), fault()) :: :ok
  def set_get_fault(cache, fault) do
    Agent.update(cache, &%{&1 | get_fault: fault})
  end

  @spec set_put_fault(Agent.agent(), fault()) :: :ok
  def set_put_fault(cache, fault) do
    Agent.update(cache, &%{&1 | put_fault: fault})
  end

  @impl true
  def get(key, opts) do
    cache = Keyword.fetch!(opts, :store)

    result =
      Agent.get_and_update(cache, fn state ->
        now = state.clock.()
        state = %{state | get_count: state.get_count + 1, seen_keys: [key | state.seen_keys]}

        case state.get_fault do
          nil ->
            case Map.fetch(state.entries, key) do
              {:ok, {entry, expires_at}} when is_nil(expires_at) or now < expires_at ->
                {{:ok, entry}, state}

              {:ok, _expired} ->
                {:miss, %{state | entries: Map.delete(state.entries, key)}}

              :error ->
                {:miss, state}
            end

          fault ->
            {{:fault, fault}, state}
        end
      end)

    apply_result(result)
  end

  @impl true
  def put(key, entry, opts) do
    cache = Keyword.fetch!(opts, :store)
    ttl = Keyword.get(opts, :ttl, :infinity)

    result =
      Agent.get_and_update(cache, fn state ->
        now = state.clock.()
        state = %{state | put_count: state.put_count + 1, seen_keys: [key | state.seen_keys]}

        case state.put_fault do
          nil ->
            expires_at =
              case ttl do
                :infinity -> nil
                ms when is_integer(ms) and ms > 0 -> now + ms
              end

            {:ok, %{state | entries: Map.put(state.entries, key, {entry, expires_at})}}

          fault ->
            {{:fault, fault}, state}
        end
      end)

    apply_result(result)
  end

  defp apply_result({:fault, {:error, reason}}), do: {:error, reason}
  defp apply_result({:fault, {:raise, message}}), do: raise(RuntimeError, message)
  defp apply_result({:fault, {:exit, reason}}), do: exit(reason)
  defp apply_result({:fault, {:throw, value}}), do: throw(value)
  defp apply_result({:fault, {:return, value}}), do: value
  defp apply_result(value), do: value
end
