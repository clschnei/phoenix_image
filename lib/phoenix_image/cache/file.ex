defmodule PhoenixImage.Cache.File do
  @moduledoc """
  Reference single-node filesystem adapter implementing `PhoenixImage.Cache`.

  Stores optimized image variants under a configured root directory so cached
  entries survive application restarts without external services.

  ## Scope and limitations

  This adapter is designed for **single-node** deployments backed by a local
  POSIX filesystem (where `rename(2)` within the same directory tree is atomic
  and readers with an open file descriptor are unaffected by unlinks).

  It does **not** coordinate across multiple nodes. Do not share the cache
  directory over network filesystems (such as NFS) or between multiple BEAM
  instances expecting coherent capacity enforcement or cross-node locking. For
  multi-node deployments, implement `PhoenixImage.Cache` on top of a shared
  store or object storage.

  ## On-disk layout

  - Entry files are stored under sharded subdirectories using the SHA-256 hex
    digest of the opaque cache key:

        <dir>/<first 2 hex chars>/<64 hex chars>.pimg

    Raw keys, source URLs, and query parameters are never used in filenames.
  - Each entry is stored in a single self-contained file with a binary header,
    explicit expiry timestamp (Unix milliseconds), metadata flags, MIME type,
    body length, and CRC32 checksum.
  - Writes go to a unique temporary file under `<dir>/.tmp/`, are synced, and
    are atomically moved into place with `File.rename/2`.

  ## Configuration

  Pass `{PhoenixImage.Cache.File, opts}` as the `:cache` option on
  `PhoenixImage.Plug` or `PhoenixImage.Optimizer.process/2`:

      cache: {
        PhoenixImage.Cache.File,
        dir: "/var/cache/phoenix_image",
        ttl: :timer.hours(24),
        max_entries: 10_000,
        max_bytes: 512 * 1024 * 1024
      }

  Options:

  - `:dir` (required) — path to the cache root directory.
  - `:ttl` — positive integer milliseconds or `:infinity` (default: `:infinity`).
  - `:max_entries` — positive integer maximum number of live entries
    (default: `nil`, unbounded).
  - `:max_bytes` — positive integer maximum total size in bytes of live entry
    files (default: `nil`, unbounded).
  - `:tmp_max_age` — non-negative integer milliseconds before orphaned files in
    `.tmp/` are removed by `cleanup/1` (default: `:timer.minutes(5)`).
  - `:clock` — 0-arity function returning the current Unix timestamp in
    milliseconds (default: `fn -> System.system_time(:millisecond) end`).

  When `:max_entries` or `:max_bytes` is configured, `put/3` runs a full
  synchronous `cleanup/1` pass after storing an entry. This scans every live
  entry across all shard directories (`lstat` + open + 27-byte header read +
  close), which is O(N) syscalls inline on each cache-miss write. At larger
  cache sizes (such as `max_entries: 10_000`), consider leaving bounds off on
  the write path and running `cleanup/1` periodically from a supervised process
  instead. Under concurrent writes with bounds enabled, writers scanning at the
  same time can temporarily overshoot or over-evict relative to the configured
  limit.

  Eviction orders live entries by POSIX `mtime` (1-second resolution) and breaks
  ties within the same second by SHA-256 entry path order, so entries written
  in the same second are not strictly evicted oldest-first.

  During `cleanup/1`, each entry is checked only for a valid 27-byte binary
  header and matching total file size; full CRC32 checksum and MIME UTF-8
  validation happen on `get/2`. A file with a valid header and matching length
  but a bit-flipped body is treated as live by `cleanup/1` and evicted when
  read by `get/2`.

  ## Failure handling

  - Missing, expired, or corrupt/truncated entries return `:miss` on `get/2`
    (expired and corrupt files are removed best-effort).
  - Unavailable or unwritable storage returns `{:error, reason}` per the
    `PhoenixImage.Cache` contract, which `PhoenixImage.Plug` and
    `PhoenixImage.Optimizer` degrade safely.
  - An encoded entry larger than `:max_bytes` is not stored and `put/3` returns
    `{:error, :entry_too_large}` without evicting existing entries.
  - On a single node, `get/2` or `cleanup/1` may unlink a path after observing
    an expired, corrupt, or over-bound entry just after a concurrent writer
    atomically replaces that path. This race is benign: it causes an extra
    cache miss, never a corrupt read.

  See [caching](guides/caching.md#filesystem-cache-adapter) for permissions,
  directory setup, and cleanup scheduling examples.
  """

  @behaviour PhoenixImage.Cache

  alias Elixir.File, as: FS

  @magic "PHXIMG"
  @format_version 1
  @header_size 27
  @checksum_size 4
  @prefix_size @header_size + @checksum_size
  @max_mime_bytes 65_535
  @default_tmp_max_age :timer.minutes(5)
  @tmp_dir_name ".tmp"
  @entry_ext ".pimg"
  @shard_regex ~r/\A[0-9a-f]{2}\z/
  @entry_regex ~r/\A[0-9a-f]{64}\.pimg\z/

  @type cleanup_stats :: %{
          removed_expired: non_neg_integer(),
          removed_corrupt: non_neg_integer(),
          removed_evicted: non_neg_integer(),
          removed_tmp: non_neg_integer(),
          remaining_entries: non_neg_integer(),
          remaining_bytes: non_neg_integer()
        }

  @type config :: %{
          dir: String.t(),
          ttl: PhoenixImage.Cache.ttl(),
          max_entries: pos_integer() | nil,
          max_bytes: pos_integer() | nil,
          tmp_max_age: non_neg_integer(),
          clock: (-> integer())
        }

  @doc """
  Looks up a cached entry by opaque `key`.

  Returns `{:ok, entry}` on a hit, `:miss` when absent, expired, or corrupt, or
  `{:error, reason}` when storage cannot be accessed.
  """
  @impl true
  @spec get(PhoenixImage.Cache.key(), keyword()) ::
          {:ok, PhoenixImage.Cache.entry()} | :miss | {:error, term()}
  def get(key, opts) when is_binary(key) and is_list(opts) do
    with {:ok, config} <- parse_config(opts) do
      path = entry_path(config.dir, key)
      read_entry(path, config.clock.())
    end
  end

  def get(_key, _opts), do: {:error, :invalid_args}

  @doc """
  Atomically stores `entry` under opaque `key`.

  Writes to a unique temporary file under `<dir>/.tmp/`, syncs it, and renames
  it into the sharded cache path. When `:max_entries` or `:max_bytes` is set,
  runs a full synchronous O(N) `cleanup/1` pass after storing.
  """
  @impl true
  @spec put(PhoenixImage.Cache.key(), PhoenixImage.Cache.entry(), keyword()) ::
          :ok | {:error, term()}
  def put(key, entry, opts) when is_binary(key) and is_list(opts) do
    with {:ok, config} <- parse_config(opts),
         {:ok, payload} <- encode_entry(entry, config.ttl, config.clock.()),
         :ok <- check_entry_size(payload, config.max_bytes),
         digest <- key_digest(key),
         target <- entry_path_for_digest(config.dir, digest),
         :ok <- write_atomic(config.dir, digest, target, payload) do
      maybe_enforce_bounds(config)
      :ok
    end
  end

  def put(_key, _entry, _opts), do: {:error, :invalid_args}

  @doc """
  Removes orphaned temporary files, corrupt entries, expired entries, and
  enforces configured `:max_entries` / `:max_bytes` bounds.

  Validates only the 27-byte binary header and total file size per entry; CRC32
  and MIME UTF-8 validation run on `get/2`. Eviction orders entries by 1-second
  POSIX `mtime`, breaking ties by SHA-256 entry path order.

  Accepts the same options as `get/2` and `put/3`. Safe to call while readers
  and writers are active on the same node.
  """
  @spec cleanup(keyword()) :: {:ok, cleanup_stats()} | {:error, term()}
  def cleanup(opts) when is_list(opts) do
    with {:ok, config} <- parse_config(opts) do
      do_cleanup(config)
    end
  end

  def cleanup(_opts), do: {:error, :invalid_args}

  @doc """
  Returns the on-disk path for `key` under `dir`.

  The filename is derived exclusively from the SHA-256 digest of `key`.
  """
  @spec entry_path(String.t(), PhoenixImage.Cache.key()) :: String.t()
  def entry_path(dir, key) when is_binary(dir) and is_binary(key) do
    entry_path_for_digest(dir, key_digest(key))
  end

  # --- Reading and decoding ---

  defp read_entry(path, now) do
    case FS.read(path) do
      {:ok, binary} ->
        case decode_entry(binary, now) do
          {:ok, entry} ->
            {:ok, entry}

          :expired ->
            safe_rm(path)
            :miss

          :corrupt ->
            safe_rm(path)
            :miss
        end

      {:error, :enoent} ->
        :miss

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp decode_entry(
         <<
           @magic,
           @format_version::unsigned-big-8,
           expires_flag::unsigned-big-8,
           expires_at_ms::signed-big-64,
           upscale_flag::unsigned-big-8,
           mime_len::unsigned-big-16,
           body_len::unsigned-big-64,
           expected_crc::unsigned-big-32,
           rest::binary
         >>,
         now
       )
       when expires_flag in [0, 1] and upscale_flag in [0, 1] and mime_len > 0 and
              byte_size(rest) == mime_len + body_len do
    if expired?(expires_flag, expires_at_ms, now) do
      :expired
    else
      <<mime_type::binary-size(^mime_len), body::binary-size(^body_len)>> = rest

      if :erlang.crc32([mime_type, body]) == expected_crc and String.valid?(mime_type) do
        {:ok,
         %{
           binary: body,
           mime_type: mime_type,
           metadata: %{upscale_skipped: upscale_flag == 1}
         }}
      else
        :corrupt
      end
    end
  end

  defp decode_entry(_other, _now), do: :corrupt

  defp encode_entry(
         %{binary: body, mime_type: mime_type, metadata: %{upscale_skipped: skipped}},
         ttl,
         now
       )
       when is_binary(body) and is_binary(mime_type) and is_boolean(skipped) do
    mime_len = byte_size(mime_type)

    cond do
      mime_len == 0 or mime_len > @max_mime_bytes ->
        {:error, :invalid_entry}

      not String.valid?(mime_type) ->
        {:error, :invalid_entry}

      true ->
        {expires_flag, expires_at_ms} =
          case ttl do
            :infinity -> {0, 0}
            ms -> {1, now + ms}
          end

        upscale_flag = if skipped, do: 1, else: 0
        crc = :erlang.crc32([mime_type, body])

        payload =
          <<
            @magic,
            @format_version::unsigned-big-8,
            expires_flag::unsigned-big-8,
            expires_at_ms::signed-big-64,
            upscale_flag::unsigned-big-8,
            mime_len::unsigned-big-16,
            byte_size(body)::unsigned-big-64,
            crc::unsigned-big-32,
            mime_type::binary,
            body::binary
          >>

        {:ok, payload}
    end
  end

  defp encode_entry(_invalid, _ttl, _now), do: {:error, :invalid_entry}

  defp expired?(0, _expires_at_ms, _now), do: false
  defp expired?(1, expires_at_ms, now), do: now >= expires_at_ms

  # --- Atomic writes ---

  defp write_atomic(dir, digest, target, payload) do
    tmp_dir = Path.join(dir, @tmp_dir_name)
    shard_dir = Path.dirname(target)

    with :ok <- FS.mkdir_p(tmp_dir),
         :ok <- FS.mkdir_p(shard_dir) do
      unique = :crypto.strong_rand_bytes(8) |> Base.encode16(case: :lower)
      tmp_path = Path.join(tmp_dir, "#{digest}.#{unique}.tmp")

      case write_and_sync(tmp_path, payload) do
        :ok ->
          case FS.rename(tmp_path, target) do
            :ok ->
              :ok

            {:error, reason} ->
              safe_rm(tmp_path)
              {:error, reason}
          end

        {:error, reason} ->
          safe_rm(tmp_path)
          {:error, reason}
      end
    end
  end

  defp write_and_sync(path, payload) do
    case :file.open(path, [:write, :binary, :raw, :exclusive]) do
      {:ok, fd} ->
        result =
          with :ok <- :file.write(fd, payload) do
            :file.sync(fd)
          end

        close_result = :file.close(fd)

        case {result, close_result} do
          {:ok, :ok} -> :ok
          {{:error, reason}, _} -> {:error, reason}
          {:ok, {:error, reason}} -> {:error, reason}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp check_entry_size(_payload, nil), do: :ok
  defp check_entry_size(payload, max_bytes) when byte_size(payload) <= max_bytes, do: :ok
  defp check_entry_size(_payload, _max_bytes), do: {:error, :entry_too_large}

  defp maybe_enforce_bounds(%{max_entries: nil, max_bytes: nil}), do: :ok

  defp maybe_enforce_bounds(config) do
    _ = do_cleanup(config)
    :ok
  end

  # --- Cleanup and eviction ---

  defp do_cleanup(config) do
    now = config.clock.()

    case FS.stat(config.dir) do
      {:error, :enoent} ->
        {:ok, empty_stats()}

      {:error, reason} ->
        {:error, reason}

      {:ok, %FS.Stat{type: :directory}} ->
        removed_tmp = cleanup_tmp(Path.join(config.dir, @tmp_dir_name), now, config.tmp_max_age)

        with {:ok, {live, removed_expired, removed_corrupt}} <- scan_entries(config.dir, now) do
          {remaining, removed_evicted, remaining_bytes} =
            evict_over_bounds(live, config.max_entries, config.max_bytes)

          {:ok,
           %{
             removed_expired: removed_expired,
             removed_corrupt: removed_corrupt,
             removed_evicted: removed_evicted,
             removed_tmp: removed_tmp,
             remaining_entries: length(remaining),
             remaining_bytes: remaining_bytes
           }}
        end

      {:ok, _not_dir} ->
        {:error, :enotdir}
    end
  end

  defp cleanup_tmp(tmp_dir, now_ms, max_age_ms) do
    case FS.ls(tmp_dir) do
      {:ok, names} ->
        Enum.reduce(names, 0, fn name, count ->
          path = Path.join(tmp_dir, name)

          with {:ok, %FS.Stat{type: :regular, mtime: mtime_s}} <- FS.lstat(path, time: :posix),
               true <- now_ms - mtime_s * 1_000 >= max_age_ms,
               :ok <- FS.rm(path) do
            count + 1
          else
            _ -> count
          end
        end)

      {:error, _} ->
        0
    end
  end

  defp scan_entries(dir, now) do
    case FS.ls(dir) do
      {:ok, names} ->
        shards = Enum.filter(names, &Regex.match?(@shard_regex, &1))

        acc =
          Enum.reduce(shards, {[], 0, 0}, fn shard, {live, expired, corrupt} ->
            shard_dir = Path.join(dir, shard)
            scan_shard(shard_dir, now, live, expired, corrupt)
          end)

        {:ok, acc}

      {:error, :enoent} ->
        {:ok, {[], 0, 0}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp scan_shard(shard_dir, now, live, expired, corrupt) do
    case FS.ls(shard_dir) do
      {:ok, names} ->
        names
        |> Enum.filter(&Regex.match?(@entry_regex, &1))
        |> Enum.reduce({live, expired, corrupt}, fn name, {acc_live, acc_exp, acc_cor} ->
          path = Path.join(shard_dir, name)

          case inspect_entry(path, now) do
            {:live, size, mtime} ->
              {[{path, size, mtime} | acc_live], acc_exp, acc_cor}

            :expired ->
              removed = if safe_rm(path) == :removed, do: 1, else: 0
              {acc_live, acc_exp + removed, acc_cor}

            :corrupt ->
              removed = if safe_rm(path) == :removed, do: 1, else: 0
              {acc_live, acc_exp, acc_cor + removed}

            :gone ->
              {acc_live, acc_exp, acc_cor}
          end
        end)

      {:error, _} ->
        {live, expired, corrupt}
    end
  end

  defp inspect_entry(path, now) do
    with {:ok, %FS.Stat{type: :regular, size: size, mtime: mtime}} <- FS.lstat(path, time: :posix),
         {:ok, header} <- read_header(path) do
      case header do
        <<
          @magic,
          @format_version::unsigned-big-8,
          expires_flag::unsigned-big-8,
          expires_at_ms::signed-big-64,
          upscale_flag::unsigned-big-8,
          mime_len::unsigned-big-16,
          body_len::unsigned-big-64
        >>
        when expires_flag in [0, 1] and upscale_flag in [0, 1] and mime_len > 0 and
               size == @prefix_size + mime_len + body_len ->
          if expired?(expires_flag, expires_at_ms, now) do
            :expired
          else
            {:live, size, mtime}
          end

        _other ->
          :corrupt
      end
    else
      {:error, :enoent} -> :gone
      {:ok, _non_regular} -> :corrupt
      {:error, _reason} -> :corrupt
    end
  end

  defp read_header(path) do
    case :file.open(path, [:read, :binary, :raw]) do
      {:ok, fd} ->
        result = :file.read(fd, @header_size)
        _ = :file.close(fd)

        case result do
          {:ok, data} when byte_size(data) == @header_size -> {:ok, data}
          {:ok, _short} -> {:ok, <<>>}
          :eof -> {:ok, <<>>}
          {:error, reason} -> {:error, reason}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp evict_over_bounds(live, max_entries, max_bytes) do
    total_bytes = Enum.reduce(live, 0, fn {_path, size, _mtime}, acc -> acc + size end)
    sorted = Enum.sort_by(live, fn {path, _size, mtime} -> {mtime, path} end)

    do_evict(sorted, length(sorted), total_bytes, 0, max_entries, max_bytes)
  end

  defp do_evict(entries, count, bytes, evicted, max_entries, max_bytes) do
    over_entries? = max_entries != nil and count > max_entries
    over_bytes? = max_bytes != nil and bytes > max_bytes

    if (over_entries? or over_bytes?) and entries != [] do
      [{path, size, _mtime} | rest] = entries
      _ = safe_rm(path)
      do_evict(rest, count - 1, bytes - size, evicted + 1, max_entries, max_bytes)
    else
      {entries, evicted, bytes}
    end
  end

  # --- Helpers ---

  defp key_digest(key) do
    :crypto.hash(:sha256, key) |> Base.encode16(case: :lower)
  end

  defp entry_path_for_digest(dir, digest) do
    shard = binary_part(digest, 0, 2)
    Path.join([dir, shard, digest <> @entry_ext])
  end

  defp safe_rm(path) do
    case FS.rm(path) do
      :ok -> :removed
      {:error, :enoent} -> :gone
      {:error, reason} -> {:error, reason}
    end
  end

  defp empty_stats do
    %{
      removed_expired: 0,
      removed_corrupt: 0,
      removed_evicted: 0,
      removed_tmp: 0,
      remaining_entries: 0,
      remaining_bytes: 0
    }
  end

  defp parse_config(opts) do
    if Keyword.keyword?(opts) do
      with {:ok, dir} <- validate_dir(opts[:dir]),
           {:ok, ttl} <- validate_ttl(Keyword.get(opts, :ttl, :infinity)),
           {:ok, max_entries} <- validate_optional_pos_int(opts[:max_entries], :max_entries),
           {:ok, max_bytes} <- validate_optional_pos_int(opts[:max_bytes], :max_bytes),
           {:ok, tmp_max_age} <-
             validate_tmp_max_age(Keyword.get(opts, :tmp_max_age, @default_tmp_max_age)),
           {:ok, clock} <- validate_clock(Keyword.get(opts, :clock, &default_clock/0)) do
        {:ok,
         %{
           dir: dir,
           ttl: ttl,
           max_entries: max_entries,
           max_bytes: max_bytes,
           tmp_max_age: tmp_max_age,
           clock: clock
         }}
      end
    else
      {:error, :invalid_args}
    end
  end

  defp default_clock, do: System.system_time(:millisecond)

  defp validate_dir(dir) when is_binary(dir) and byte_size(dir) > 0 do
    if String.valid?(dir), do: {:ok, dir}, else: {:error, :invalid_dir}
  end

  defp validate_dir(_), do: {:error, :invalid_dir}

  defp validate_ttl(:infinity), do: {:ok, :infinity}
  defp validate_ttl(ttl) when is_integer(ttl) and ttl > 0, do: {:ok, ttl}
  defp validate_ttl(_), do: {:error, :invalid_ttl}

  defp validate_optional_pos_int(nil, _name), do: {:ok, nil}
  defp validate_optional_pos_int(val, _name) when is_integer(val) and val > 0, do: {:ok, val}
  defp validate_optional_pos_int(_val, name), do: {:error, {:invalid_option, name}}

  defp validate_tmp_max_age(val) when is_integer(val) and val >= 0, do: {:ok, val}
  defp validate_tmp_max_age(_), do: {:error, {:invalid_option, :tmp_max_age}}

  defp validate_clock(fun) when is_function(fun, 0), do: {:ok, fun}
  defp validate_clock(_), do: {:error, {:invalid_option, :clock}}
end
