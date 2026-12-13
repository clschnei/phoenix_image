defmodule PhoenixImage.Resources do
  @moduledoc false
  @root "/sys/fs/cgroup"

  def sample do
    if :os.type() == {:unix, :linux},
      do: read(&File.read!/1),
      else: {:error, :unsupported_platform}
  end

  def read(file) do
    at = System.monotonic_time(:millisecond)

    with [_, path] <- Regex.run(~r/^0::(\/.*)$/m, file.("/proc/self/cgroup")),
         false <- ".." in Path.split(path) do
      dir = Path.join(@root, path)
      status = file.("/proc/self/status")
      rss = field(status, "VmRSS:") * 1024
      host = file.("/proc/meminfo")
      available = field(host, "MemAvailable:") * 1024
      total = field(host, "MemTotal:") * 1024

      cpus =
        min(
          cpu_count(file.(dir <> "/cpuset.cpus.effective")),
          cpu_count(field_text(status, "Cpus_allowed_list:"))
        )

      usage = field(file.(dir <> "/cpu.stat"), "usage_usec")
      {capacity, headroom, ratio} = ancestors(dir, file, {cpus, available, available / total})
      true = capacity > 0 and rss > 0

      {:ok,
       %{
         at: at,
         capacity: capacity,
         usage_us: usage,
         headroom: headroom,
         free_ratio: ratio,
         rss: rss
       }}
    else
      _ -> {:error, :unsupported_cgroup}
    end
  rescue
    _ in [File.Error, ArgumentError, MatchError, ArithmeticError] -> {:error, :unavailable}
  end

  # In a cgroup namespace the mount root itself can be a limited leaf.
  defp ancestors(dir, file, {cpu, bytes, ratio}) do
    cpu =
      case String.split(limit(file, dir, "cpu.max")) do
        ["max"] -> cpu
        ["max", _] -> cpu
        [quota, period] -> min(cpu, String.to_integer(quota) / String.to_integer(period))
        _ -> raise ArgumentError
      end

    values =
      case String.trim(limit(file, dir, "memory.max")) do
        "max" ->
          {cpu, bytes, ratio}

        limit ->
          max_bytes = String.to_integer(limit)

          free =
            max(0, max_bytes - String.to_integer(String.trim(file.(dir <> "/memory.current"))))

          {cpu, min(bytes, free), min(ratio, free / max_bytes)}
      end

    if dir == @root,
      do: values,
      else: ancestors(Path.dirname(dir), file, values)
  end

  # The real hierarchy root has no limit files. A namespace root may have both.
  defp limit(file, dir, name) do
    file.(Path.join(dir, name))
  rescue
    e in File.Error ->
      if dir == @root and e.reason == :enoent, do: "max", else: reraise(e, __STACKTRACE__)
  end

  defp field(data, key), do: String.to_integer(field_text(data, key))

  defp field_text(data, key) do
    [_, value | _] =
      data |> String.split("\n") |> Enum.find("", &String.starts_with?(&1, key)) |> String.split()

    value
  end

  defp cpu_count(text) do
    String.split(String.trim(text), ",")
    |> Enum.map(fn part ->
      case String.split(part, "-") do
        [n] ->
          true = String.to_integer(n) >= 0
          1

        [first, last] ->
          String.to_integer(last) - String.to_integer(first) + 1

        _ ->
          raise ArgumentError
      end
    end)
    |> Enum.sum()
  end
end
