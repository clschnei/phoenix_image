defmodule PhoenixImage.Policy do
  @moduledoc false

  def new(config) do
    target = if config.mode == :adaptive, do: 1, else: config.processing.max_concurrent

    %{
      target: target,
      budget: config.processing.memory_budget,
      reason: :startup,
      last: nil,
      healthy: 0,
      pressure: 0,
      cooldown: 0,
      since_completion: 3
    }
  end

  def step(p, nil, _, _, _, opts), do: fallback(p, :startup, opts)
  def step(p, {:error, reason}, _, _, _, opts), do: fallback(p, reason, opts)

  def step(p, {:ok, s}, now, demand, completed, opts) do
    cond do
      now - s.at > 3000 ->
        fallback(p, :stale, opts)

      p.last && s.at <= p.last.at ->
        p

      true ->
        load =
          if p.last do
            (s.usage_us - p.last.usage_us) / ((s.at - p.last.at) * 1000 * s.capacity)
          else
            0.0
          end

        ceiling = min(opts.max_concurrent, ceil(s.capacity))
        budget = min(opts.memory_budget, div(s.headroom, 2))

        p = %{
          p
          | last: s,
            budget: budget,
            cooldown: max(0, p.cooldown - 1)
        }

        cond do
          s.free_ratio < 0.05 or s.headroom < 33_554_432 ->
            change(p, 0, :critical)

          p.target > ceiling ->
            change(p, ceiling, :cpu_ceiling)

          s.free_ratio < 0.15 or load >= 0.95 ->
            if p.pressure >= 1 and p.target > 1 do
              change(p, p.target - 1, :pressure)
            else
              %{p | pressure: p.pressure + 1, healthy: 0, since_completion: 3, reason: :pressure}
            end

          s.free_ratio >= 0.25 and load < 0.75 and (demand or p.target == 0) ->
            p = %{
              p
              | pressure: 0,
                healthy: p.healthy + 1,
                since_completion: if(completed > 0, do: 0, else: p.since_completion + 1),
                reason: :headroom
            }

            if p.healthy >= 3 and p.cooldown == 0 and p.target < ceiling and
                 (p.since_completion < 3 or p.target == 0),
               do: change(p, p.target + 1, :increase),
               else: p

          true ->
            %{p | healthy: 0, pressure: 0, since_completion: 3, reason: :hold}
        end
    end
  end

  defp fallback(p, reason, opts) do
    change(%{p | last: nil, budget: opts.memory_budget}, 1, reason)
  end

  defp change(p, target, reason),
    do: %{
      p
      | target: target,
        reason: reason,
        healthy: 0,
        pressure: 0,
        since_completion: 3,
        cooldown: 5
    }
end
