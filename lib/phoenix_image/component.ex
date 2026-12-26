if Code.ensure_loaded?(Phoenix.Component) do
  defmodule PhoenixImage.Component do
    @moduledoc """
    Renders responsive images in HEEx using URLs served by `PhoenixImage.Plug`.

    Requires `:phoenix_live_view`. Import in your template module or shared
    HTML helpers:

        import PhoenixImage.Component, only: [image: 1]

    Configure `:optimize_path`, `:device_sizes`, `:image_sizes` and
    `:allowed_hosts` under `config :phx_image, :image_component`. Set `:signing`
    to sign optimizer URLs and `:signature_ttl` for an optional lifetime in seconds.
    See [responsive images](guides/responsive-images.md) for defaults and
    [remote images](guides/remote-images.md) for host configuration and
    route-specific restrictions.

    ## Shared Parameter Validation

    The component validates inputs against the same parameter rules as
    `PhoenixImage.Plug` and raises `ArgumentError` on invalid values (including
    when `unoptimized: true`):

    - `width` and `height` must be integers in `1..8192` when `fill: false`.
    - When `fill: true`, `width` and `height` must not be provided (directly or
      through global attributes).
    - `intrinsic_width` and `intrinsic_height` must be integers in `1..8192` when
      provided; `intrinsic_height` requires `intrinsic_width`.
    - `quality` must be an integer in `1..100` (or `nil`, defaulting to `80` in the Plug).
    - `format` must be one of `"webp"`, `"avif"`, `"jpg"`, or `"png"` (default `"webp"`).
    - `fit` must be one of `"fit"` or `"crop"` (default `"fit"`).
    - `upscale` must be a boolean (default `false`).
    - `src` must be a root-relative path starting with a single `/` or an absolute
      HTTP(S) URL with a valid host, optional port in `1..65535`, and no userinfo.
    - Configured `:device_sizes` and `:image_sizes` lists must be non-empty lists
      of integers in `1..8192`.

    Component validation does not replace Plug authorization: `:allowed_hosts`
    only checks absolute URLs during rendering and does not grant fetch access
    on the Plug route. Route allowlists (`:allowed_widths`, `:allowed_heights`,
    `:allowed_qualities`, `:allowed_formats`, `:allowed_fits`) and `:origin` /
    `:allowed_origins` are enforced independently by `PhoenixImage.Plug`.
    """
    use Phoenix.Component

    alias PhoenixImage.Params
    alias PhoenixImage.Signing

    @default_device_sizes [640, 750, 828, 1080, 1200, 1920, 2048, 3840]
    @default_image_sizes [16, 32, 48, 64, 96, 128, 256, 384]
    @default_optimize_path "/images/optimize"
    @fill_style_defaults [
      {"position", "absolute"},
      {"inset", "0"},
      {"width", "100%"},
      {"height", "100%"},
      {"object-fit", "cover"}
    ]

    @doc """
    Renders an `<img>` with an optimized `src` and width-based `srcset`.

    Supply both positive dimensions or use `fill` with neither. Without `sizes`
    or `fill`, candidates include `image_sizes` up to twice the requested width
    along with the `1×` and `2×` widths, and `sizes` defaults to `"\#{width}px"`
    so high-density screens can select the `2×` candidate while keeping rendered
    CSS dimensions stable. Otherwise the component uses `device_sizes`.

    Pass `intrinsic_width` (and optionally `intrinsic_height`) so `srcset`
    descriptors never exceed the width the optimizer can return. When
    `intrinsic_width` is omitted, `srcset` (and `sizes`) are omitted to avoid
    advertising unavailable widths without network I/O during rendering, while
    preserving the optimized fallback `src`.

    ```heex
    <.image src="/images/logo.png" alt="Acme" width={240} height={120}
      intrinsic_width={480} intrinsic_height={240} />

    <.image src="/images/lake.jpg" alt="Lake" width={900} height={600}
      intrinsic_width={1800} intrinsic_height={1200}
      sizes="(max-width: 900px) 100vw, 900px" />

    <div style="position: relative; aspect-ratio: 3 / 1;">
      <.image src="/images/hero.jpg" alt="Summit" fill={true} sizes="100vw"
        intrinsic_width={2400} intrinsic_height={800}
        preload={true} class="rounded-lg" style="object-fit: contain;" />
    </div>
    ```

    ## Container Fill Contract

    When `fill={true}`:

    - **Component owns** positioning and default sizing/fit via inline styles:
      `position: absolute; inset: 0; width: 100%; height: 100%; object-fit: cover;`.
      This keeps the image filling the reserved box both before and after load
      without requiring a library stylesheet.
    - **Caller owns** the parent container, which must establish a positioning
      context (`position: relative`, `absolute`, `fixed`, or `sticky`) and
      reserve a non-zero box (for example via `aspect-ratio`, explicit
      `width`/`height`, or grid/flex sizing). Add `overflow: hidden` on the
      parent when clipping to rounded corners.
    - **Classes and style overrides**: user `class` attributes are preserved
      untouched, and user `style` declarations are merged after the defaults
      (matching property names are replaced case-insensitively, e.g.
      `style="object-fit: contain; object-position: top;"`). Because inline
      `style` has higher specificity than class selectors, override fill
      defaults via `style` rather than utility classes.
    - **Conflicting dimensions**: combining `fill={true}` with `width` or
      `height` (directly or via `:rest` global attributes) raises
      `ArgumentError`.
    """
    attr(:src, :string, required: true, doc: "Root-relative path or allowed HTTP(S) URL.")

    attr(:alt, :string,
      required: true,
      doc: "Alternative text. Use an empty string for decoration."
    )

    attr(:width, :integer,
      default: nil,
      doc: "HTML width and fallback request width in pixels (1–8192)."
    )

    attr(:height, :integer,
      default: nil,
      doc: "HTML height and fallback request height in pixels (1–8192)."
    )

    attr(:intrinsic_width, :integer,
      default: nil,
      doc: "Source image width in pixels (1–8192). Required to emit srcset."
    )

    attr(:intrinsic_height, :integer,
      default: nil,
      doc:
        "Source image height in pixels (1–8192). Caps srcset widths when height would exceed output limits."
    )

    attr(:fill, :boolean,
      default: false,
      doc:
        "Fill a positioned parent container with default inline styles (absolute, inset: 0, 100% size, object-fit: cover). Cannot be combined with width or height."
    )

    attr(:sizes, :string, default: nil, doc: "Describe the image's layout width to the browser.")

    attr(:quality, :integer,
      default: nil,
      doc: "Output quality from 1 to 100. The optimizer defaults to 80."
    )

    attr(:format, :string,
      default: "webp",
      values: ~w(webp avif jpg png),
      doc: "Output format."
    )

    attr(:fit, :string,
      default: "fit",
      values: ~w(fit crop),
      doc:
        "Resize strategy: \"fit\" preserves aspect ratio inside the box; \"crop\" covers and center-crops when both width and height are provided (with fill=true, srcset remains width-only)."
    )

    attr(:loading, :string,
      default: "lazy",
      values: ~w(lazy eager),
      doc: "Browser loading strategy."
    )

    attr(:preload, :boolean,
      default: false,
      doc: "Set eager loading and high fetch priority without adding a link tag."
    )

    attr(:unoptimized, :boolean,
      default: false,
      doc: "Keep the original URL and omit srcset. Validation still applies."
    )

    attr(:upscale, :boolean,
      default: false,
      doc: "Allow enlargement up to twice the source size."
    )

    attr(:path, :string, default: nil, doc: "Override the optimizer endpoint for this image.")

    attr(:allowed_hosts, :list,
      default: nil,
      doc: "Replace the component host list for this image only."
    )

    attr(:rest, :global, doc: "Additional HTML attributes forwarded to the image.")

    @spec image(map()) :: Phoenix.LiveView.Rendered.t()
    def image(assigns) do
      attrs = image_attrs(assigns)
      assigns = assign(assigns, :attrs, attrs)

      ~H"""
      <img {@attrs} />
      """
    end

    @doc """
    Builds an attribute map without rendering HTML or fetching the image.

    Pass the attributes from `image/1` as an atom-keyed map or keyword list.
    Missing `:src` or `:alt` raises `KeyError` with otherwise valid inputs.
    Invalid sizing or a disallowed source raises `ArgumentError`.

    ## Intrinsic Dimensions and `srcset`

    No network I/O is performed during rendering, so `srcset` descriptors are
    only emitted when `:intrinsic_width` is provided:

    - Without `:intrinsic_width`, both `:srcset` and `:sizes` are omitted and
      the optimized fallback `:src` is preserved.
    - For fixed-size images (without `:sizes` or `:fill`), candidate widths
      include `:image_sizes` up to `2×` `:width` along with both the `1×` and
      `2×` widths, and `:sizes` defaults to `"\#{width}px"` so high-density
      displays can pick the `2×` candidate. Otherwise `:device_sizes` is used.
    - With `:intrinsic_width` (and optional `:intrinsic_height`), candidate
      widths are capped to the maximum output width allowed by `:upscale`
      (`1.0×` when `false`, `2.0×` when `true`), the default `8192` pixel
      ceiling (protected modes may configure a smaller `max_output_dimension`
      and return HTTP `413` / `:output_limit`), and any aspect-ratio height
      constraint derived from `:intrinsic_height`.
    - With `fit: "crop"` and `fill: false` (both `:width` and `:height`
      provided), each `srcset` candidate pairs its width with
      `h = max(1, round(w * height / width))`, capping candidate widths so both
      `w` and `h` stay within `8192` and within `:intrinsic_width` /
      `:intrinsic_height` scaled by the `:upscale` factor. When `fit: "crop"`
      is combined with `fill: true`, `srcset` candidates remain width-only
      because the container aspect ratio is unknown at render time. When
      `fit: "fit"` (default), `srcset` candidates remain width-only.
    - Duplicate widths produced by clamping are eliminated and descriptors are
      sorted ascending.
    - Because `PhoenixImage.Plug` checks requested `w` verbatim against
      `:allowed_widths`, a route that restricts widths must allowlist any
      clamped descriptor widths emitted here or it will return HTTP `403`.

        iex> attrs = PhoenixImage.Component.image_attrs(src: "/logo.png", alt: "Logo", width: 80, height: 40, intrinsic_width: 160, intrinsic_height: 80)
        iex> URI.decode_query(URI.parse(attrs.src).query)["w"]
        "80"
        iex> String.contains?(attrs.srcset, " 80w")
        true

        iex> attrs = PhoenixImage.Component.image_attrs(src: "/logo.png", alt: "Logo", width: 80, height: 40)
        iex> Map.has_key?(attrs, :srcset)
        false

        iex> attrs = PhoenixImage.Component.image_attrs(%{src: "/hero.jpg", alt: "", fill: true, preload: true})
        iex> {attrs.loading, attrs.fetchpriority}
        {"eager", "high"}

        iex> PhoenixImage.Component.image_attrs(src: "/logo.png", alt: "", fill: true, unoptimized: true)
        %{src: "/logo.png", alt: "", loading: "lazy", style: "position: absolute; inset: 0; width: 100%; height: 100%; object-fit: cover;"}

        iex> PhoenixImage.Component.image_attrs(src: "/logo.png", alt: "", width: 80)
        ** (ArgumentError) width and height are required when fill is false
    """
    @spec image_attrs(map() | keyword()) :: map()
    def image_attrs(assigns) when is_map(assigns) do
      assigns
      |> validate_assigns!()
      |> build_attrs()
    end

    def image_attrs(assigns) when is_list(assigns) do
      assigns
      |> Enum.into(%{})
      |> image_attrs()
    end

    defp validate_assigns!(assigns) do
      fill = Map.get(assigns, :fill, false)
      width = Map.get(assigns, :width)
      height = Map.get(assigns, :height)
      intrinsic_width = Map.get(assigns, :intrinsic_width)
      intrinsic_height = Map.get(assigns, :intrinsic_height)
      rest = Map.get(assigns, :rest, %{})
      has_dimensions = not is_nil(width) or not is_nil(height) or has_rest_dimensions?(rest)

      cond do
        fill and has_dimensions ->
          raise ArgumentError, "fill=true cannot be used with width/height"

        not fill and (not is_integer(width) or not is_integer(height)) ->
          raise ArgumentError, "width and height are required when fill is false"

        is_nil(intrinsic_width) and not is_nil(intrinsic_height) ->
          raise ArgumentError, "intrinsic_width is required when intrinsic_height is provided"

        true ->
          if not fill do
            unwrap!(Params.validate_dimension(width, "width"))
            unwrap!(Params.validate_dimension(height, "height"))
          end

          unwrap!(Params.validate_dimension(intrinsic_width, "intrinsic_width"))
          unwrap!(Params.validate_dimension(intrinsic_height, "intrinsic_height"))
          unwrap!(Params.validate_quality(Map.get(assigns, :quality)))
          unwrap!(Params.validate_format(Map.get(assigns, :format, Params.default_format_name())))
          unwrap!(Params.validate_fit(Map.get(assigns, :fit, Params.default_fit_name())))
          unwrap!(Params.validate_upscale(Map.get(assigns, :upscale, false)))
          validate_candidate_config!()
          validate_source_host!(assigns)
          assigns
      end
    end

    defp validate_candidate_config! do
      config = component_config()

      for key <- [:device_sizes, :image_sizes] do
        case config[key] do
          nil -> :ok
          sizes -> Params.validate_candidate_sizes!(key, sizes)
        end
      end
    end

    defp validate_source_host!(assigns) do
      src = Map.fetch!(assigns, :src)

      case Params.parse_source(src) do
        {:ok, {:relative, _uri}} ->
          :ok

        {:ok, {:absolute, %URI{host: host}}} ->
          allowed_hosts =
            (Map.get(assigns, :allowed_hosts) || component_config()[:allowed_hosts] || [])
            |> Enum.map(&to_string/1)

          if host in allowed_hosts do
            :ok
          else
            raise ArgumentError, "src host not allowed: #{host}"
          end

        {:error, {:bad_request, message}} ->
          raise ArgumentError, message
      end
    end

    defp unwrap!({:ok, _value}), do: :ok
    defp unwrap!({:error, message}), do: raise(ArgumentError, message)

    defp build_attrs(assigns) do
      src = Map.fetch!(assigns, :src)
      alt = Map.fetch!(assigns, :alt)
      width = Map.get(assigns, :width)
      height = Map.get(assigns, :height)
      fill = Map.get(assigns, :fill, false)
      preload = Map.get(assigns, :preload, false)
      loading = Map.get(assigns, :loading, "lazy")
      sizes = Map.get(assigns, :sizes)

      url_builder =
        unless Map.get(assigns, :unoptimized, false), do: optimizer_url_builder(assigns)

      source =
        if url_builder, do: optimize_url(src, width, height, assigns, url_builder), else: src

      attrs =
        %{
          src: source,
          alt: alt,
          loading: if(preload, do: "eager", else: loading),
          fetchpriority: if(preload, do: "high", else: nil),
          width: if(fill, do: nil, else: width),
          height: if(fill, do: nil, else: height),
          sizes: sizes
        }
        |> maybe_put_srcset(assigns, fill, url_builder)
        |> Enum.reject(fn {_k, v} -> is_nil(v) end)
        |> Enum.into(%{})

      rest = Map.get(assigns, :rest, %{})

      {attrs, rest} =
        if fill do
          {user_style, rest} = pop_user_style(rest)
          rest = Map.drop(rest, [:width, :height, "width", "height"])
          {Map.put(attrs, :style, merge_fill_style(user_style)), rest}
        else
          {attrs, rest}
        end

      Map.merge(attrs, rest)
    end

    defp has_rest_dimensions?(rest) when is_map(rest) do
      Enum.any?([:width, :height, "width", "height"], fn key ->
        not is_nil(Map.get(rest, key))
      end)
    end

    defp has_rest_dimensions?(_rest), do: false

    defp pop_user_style(rest) do
      style =
        case Map.get(rest, :style) do
          nil -> Map.get(rest, "style")
          value -> value
        end

      {style, Map.drop(rest, [:style, "style"])}
    end

    defp merge_fill_style(nil), do: format_style_declarations(@fill_style_defaults)

    defp merge_fill_style(user_style) when is_binary(user_style) do
      @fill_style_defaults
      |> Kernel.++(parse_style_declarations(user_style))
      |> dedupe_style_declarations()
      |> format_style_declarations()
    end

    defp merge_fill_style(other) do
      raise ArgumentError, "style must be a string, got: #{inspect(other)}"
    end

    defp parse_style_declarations(style) do
      style
      |> split_style_declarations([], [], 0, nil)
      |> Enum.flat_map(fn declaration ->
        case String.split(declaration, ":", parts: 2) do
          [prop, value] ->
            prop = prop |> String.trim() |> normalize_style_property()
            value = String.trim(value)
            if prop != "" and value != "", do: [{prop, value}], else: []

          _ ->
            []
        end
      end)
    end

    defp normalize_style_property("--" <> _ = prop), do: prop
    defp normalize_style_property(prop), do: String.downcase(prop)

    defp split_style_declarations("", current, acc, _depth, _quote) do
      Enum.reverse([current |> Enum.reverse() |> IO.iodata_to_binary() | acc])
    end

    defp split_style_declarations(<<";", rest::binary>>, current, acc, 0, nil) do
      segment = current |> Enum.reverse() |> IO.iodata_to_binary()
      split_style_declarations(rest, [], [segment | acc], 0, nil)
    end

    defp split_style_declarations(<<q, rest::binary>>, current, acc, depth, nil)
         when q in [?', ?"] do
      split_style_declarations(rest, [q | current], acc, depth, q)
    end

    defp split_style_declarations(<<?\\, char::utf8, rest::binary>>, current, acc, depth, quote)
         when quote in [?', ?"] do
      split_style_declarations(rest, [<<char::utf8>>, ?\\ | current], acc, depth, quote)
    end

    defp split_style_declarations(<<q, rest::binary>>, current, acc, depth, q) do
      split_style_declarations(rest, [q | current], acc, depth, nil)
    end

    defp split_style_declarations(<<"(", rest::binary>>, current, acc, depth, nil) do
      split_style_declarations(rest, [?( | current], acc, depth + 1, nil)
    end

    defp split_style_declarations(<<")", rest::binary>>, current, acc, depth, nil)
         when depth > 0 do
      split_style_declarations(rest, [?) | current], acc, depth - 1, nil)
    end

    defp split_style_declarations(<<char::utf8, rest::binary>>, current, acc, depth, quote) do
      split_style_declarations(rest, [<<char::utf8>> | current], acc, depth, quote)
    end

    defp dedupe_style_declarations(declarations) do
      declarations
      |> Enum.reduce([], fn {prop, val}, acc ->
        if List.keymember?(acc, prop, 0) do
          List.keyreplace(acc, prop, 0, {prop, val})
        else
          [{prop, val} | acc]
        end
      end)
      |> Enum.reverse()
    end

    defp format_style_declarations(declarations) do
      Enum.map_join(declarations, " ", fn {prop, val} -> "#{prop}: #{val};" end)
    end

    defp maybe_put_srcset(attrs, _assigns, _fill, nil), do: attrs

    defp maybe_put_srcset(attrs, assigns, fill, url_builder) do
      case Map.get(assigns, :intrinsic_width) do
        nil ->
          Map.delete(attrs, :sizes)

        _intrinsic_width ->
          src = Map.fetch!(assigns, :src)
          width = Map.get(assigns, :width)
          height = Map.get(assigns, :height)
          fit = Map.get(assigns, :fit, Params.default_fit_name())

          crop_with_ratio? =
            fit == "crop" and not fill and is_integer(width) and is_integer(height)

          srcset =
            assigns
            |> srcset_widths(fill, crop_with_ratio?)
            |> Enum.map_join(", ", fn w ->
              candidate_h =
                if crop_with_ratio?, do: max(1, round(w * height / width)), else: nil

              "#{optimize_url(src, w, candidate_h, assigns, url_builder)} #{w}w"
            end)

          attrs
          |> Map.put(:srcset, srcset)
          |> maybe_put_fixed_sizes(fill, width)
      end
    end

    defp maybe_put_fixed_sizes(attrs, false, width) when is_integer(width) do
      case Map.get(attrs, :sizes) do
        sizes when is_binary(sizes) and sizes != "" -> attrs
        _ -> Map.put(attrs, :sizes, "#{width}px")
      end
    end

    defp maybe_put_fixed_sizes(attrs, _fill, _width), do: attrs

    defp srcset_widths(assigns, fill, crop_with_ratio?) do
      config = component_config()
      width = Map.get(assigns, :width)
      sizes = Map.get(assigns, :sizes)
      max_width = max_output_width(assigns, crop_with_ratio?)

      candidates =
        cond do
          fill or (is_binary(sizes) and sizes != "") ->
            config[:device_sizes] || @default_device_sizes

          is_integer(width) ->
            image_sizes = config[:image_sizes] || @default_image_sizes
            target_max = width * 2
            Enum.filter([width, target_max | image_sizes], &(&1 <= target_max))

          true ->
            config[:device_sizes] || @default_device_sizes
        end

      candidates
      |> Enum.map(&min(&1, max_width))
      |> Enum.uniq()
      |> Enum.sort()
    end

    defp max_output_width(assigns, crop_with_ratio?) do
      intrinsic_width = Map.fetch!(assigns, :intrinsic_width)
      intrinsic_height = Map.get(assigns, :intrinsic_height)
      upscale = Map.get(assigns, :upscale, false)
      output_limit = Params.max_dimension()

      factor = if upscale, do: Params.max_upscale_factor(), else: 1.0
      upscaled_max_width = trunc(Float.floor(intrinsic_width * factor))

      if crop_with_ratio? do
        target_width = Map.fetch!(assigns, :width)
        target_height = Map.fetch!(assigns, :height)

        max_allowed_height =
          case intrinsic_height do
            nil -> output_limit
            ih -> min(output_limit, trunc(Float.floor(ih * factor)))
          end

        height_capped_width = div(max_allowed_height * target_width, target_height)
        cap = Enum.min([upscaled_max_width, output_limit, height_capped_width]) |> max(1)

        if max(1, round(cap * target_height / target_width)) > max_allowed_height do
          max(1, cap - 1)
        else
          cap
        end
      else
        limits =
          case intrinsic_height do
            nil ->
              [upscaled_max_width, output_limit]

            ih ->
              height_capped_width = div(output_limit * intrinsic_width, ih)
              [upscaled_max_width, output_limit, height_capped_width]
          end

        limits |> Enum.min() |> max(1)
      end
    end

    defp optimize_url(src, width, height, assigns, url_builder) do
      fit = Map.get(assigns, :fit, Params.default_fit_name())

      params =
        %{
          "src" => src,
          "w" => width,
          "h" => height,
          "q" => Map.get(assigns, :quality),
          "f" => Map.get(assigns, :format, Params.default_format_name()),
          "fit" => if(fit == "crop", do: "crop", else: nil),
          "upscale" => if(Map.get(assigns, :upscale, false), do: "true", else: nil)
        }
        |> Enum.reject(fn {_k, v} -> is_nil(v) end)
        |> Enum.into(%{})

      url_builder.(params)
    end

    defp optimizer_url_builder(assigns) do
      config = component_config()
      path = Map.get(assigns, :path) || config[:optimize_path] || @default_optimize_path

      case config[:signing] do
        nil ->
          fn params -> path <> "?" <> URI.encode_query(params) end

        provider ->
          Signing.signer!(path,
            key_provider: provider,
            expires_at: signature_expiry(config[:signature_ttl])
          )
      end
    end

    defp signature_expiry(nil), do: nil

    defp signature_expiry(ttl) when is_integer(ttl) and ttl > 0,
      do: System.system_time(:second) + ttl

    defp signature_expiry(_),
      do: raise(ArgumentError, "signature_ttl must be a positive integer in seconds")

    defp component_config do
      Application.get_env(:phx_image, :image_component, [])
    end
  end
else
  defmodule PhoenixImage.Component do
    @moduledoc """
    Stub module when `:phoenix_live_view` is not available.

    Add `{:phoenix_live_view, "~> 1.0"}` to your app dependencies to use
    `PhoenixImage.Component`.
    """

    @live_view_message "PhoenixImage.Component requires the optional dependency :phoenix_live_view"

    @doc """
    Raises unless `:phoenix_live_view` is added as a dependency.
    """
    def image(_assigns), do: raise(ArgumentError, @live_view_message)

    @doc """
    Raises unless `:phoenix_live_view` is added as a dependency.
    """
    def image_attrs(_assigns), do: raise(ArgumentError, @live_view_message)
  end
end
