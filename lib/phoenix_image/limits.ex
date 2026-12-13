defmodule PhoenixImage.Limits do
  @moduledoc false

  @defaults [
    input_limits: [
      max_bytes: 10_485_760,
      max_pixels: 25_000_000,
      max_dimension: 8192,
      max_output_dimension: 4096,
      probe_bytes: 262_144,
      fetch_timeout: 5000
    ],
    fetch: [max_concurrent: 4, max_queued: 20, queue_timeout: 5000, retained_bytes: 67_108_864],
    processing: [
      max_concurrent: 4,
      max_queued: 10,
      queue_timeout: 5000,
      memory_budget: 536_870_912
    ]
  ]

  def load(env) do
    settings =
      Map.new(@defaults, fn {section, defaults} ->
        opts = Keyword.get(env, section, [])

        unless Keyword.keyword?(opts),
          do: raise(ArgumentError, "#{section} must be a keyword list")

        values = Keyword.validate!(opts, defaults)

        for {key, value} <- values do
          min_value = if key == :max_queued, do: 0, else: 1

          unless is_integer(value) and value >= min_value and
                   (key not in [:fetch_timeout, :queue_timeout] or value <= 2_147_483_647) do
            raise ArgumentError, "invalid #{section}.#{key}"
          end
        end

        {section, Map.new(values)}
      end)

    if settings.fetch.retained_bytes < settings.input_limits.max_bytes do
      {:error, "fetch.retained_bytes must cover input_limits.max_bytes"}
    else
      {:ok, settings}
    end
  rescue
    error in ArgumentError -> {:error, Exception.message(error)}
  end
end
