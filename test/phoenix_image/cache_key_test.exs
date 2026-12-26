defmodule PhoenixImage.CacheKeyTest do
  use ExUnit.Case, async: true

  doctest PhoenixImage.CacheKey

  alias PhoenixImage.CacheKey

  describe "deterministic vectors" do
    test "matches pinned v1 key vectors" do
      assert CacheKey.schema_version() == "v1"
      assert CacheKey.transform_version() == "1"

      assert {:ok,
              "phoenix_image:v1:54b7d72e70c65b479396fa6e4ee6a9e1c65b48ed62d61e7bbda2d844abbe85c2"} ==
               CacheKey.build("https://cdn.example.com/photo.jpg", width: 800)

      assert {:ok,
              "phoenix_image:v1:53278b99e9711085efc9123ba0af86eab7680764e69bea520eda59bed03cb675"} ==
               CacheKey.build("https://cdn.example.com/photo.jpg")

      assert {:ok,
              "phoenix_image:v1:b3755d1ce046fe14034313c061a58e93e610b79a56e5101705b85912b12f72d4"} ==
               CacheKey.build("https://cdn.example.com/photo.jpg?album=summer&v=2",
                 width: 800,
                 format: :avif
               )

      assert {:ok,
              "phoenix_image:v1:770003b0cf593b66e1c45d7c721aa127ef391572c91b046f14315096fcb4c34f"} ==
               CacheKey.build("https://other.example.com/photo.jpg", width: 800)

      assert {:ok,
              "phoenix_image:v1:4de119a156efdc1fbe4f6264184f3e4d929cc31778f9658ea37326e32be95732"} ==
               CacheKey.build("https://cdn.example.com/photo.jpg", [width: 800],
                 namespace: "tenant-a"
               )
    end
  end

  describe "equivalent defaults and option ordering" do
    test "omitted defaults equal explicit defaults" do
      source = "https://cdn.example.com/photo.jpg"
      {:ok, baseline} = CacheKey.build(source)

      assert {:ok, ^baseline} =
               CacheKey.build(source,
                 width: nil,
                 height: nil,
                 quality: 80,
                 format: :webp,
                 fit: :fit,
                 upscale: false,
                 max_upscale_factor: 2.0
               )

      assert {:ok, ^baseline} =
               CacheKey.build(source, format: :webp, upscale: false, quality: 80)

      assert {:ok, ^baseline} =
               CacheKey.build(source, [], namespace: "default", version: "1")
    end

    test "max_upscale_factor is ignored when upscale is false and normalized when true" do
      source = "https://cdn.example.com/photo.jpg"

      assert CacheKey.build!(source, width: 1200, upscale: false) ==
               CacheKey.build!(source, width: 1200, upscale: false, max_upscale_factor: 3.5)

      assert CacheKey.build!(source, width: 1200, upscale: true) ==
               CacheKey.build!(source, width: 1200, upscale: true, max_upscale_factor: 2)

      assert CacheKey.build!(source, width: 1200, upscale: true, max_upscale_factor: 2.0) ==
               CacheKey.build!(source, width: 1200, upscale: true, max_upscale_factor: 2)

      refute CacheKey.build!(source, width: 1200, upscale: true, max_upscale_factor: 2.0) ==
               CacheKey.build!(source, width: 1200, upscale: true, max_upscale_factor: 3.0)
    end

    test "fit: :fit matches omitted default and fit: :crop produces a distinct key only with both dimensions" do
      source = "https://cdn.example.com/photo.jpg"
      {:ok, default_key} = CacheKey.build(source, width: 400, height: 400)
      {:ok, fit_key} = CacheKey.build(source, width: 400, height: 400, fit: :fit)
      {:ok, crop_key} = CacheKey.build(source, width: 400, height: 400, fit: :crop)

      assert default_key == fit_key
      refute default_key == crop_key
      assert crop_key =~ ~r/\Aphoenix_image:v1:[0-9a-f]{64}\z/

      # Without both dimensions, Optimizer treats fit: :crop as a no-op, so keys match :fit.
      assert CacheKey.build!(source, fit: :crop) == CacheKey.build!(source, fit: :fit)

      assert CacheKey.build!(source, width: 400, fit: :crop) ==
               CacheKey.build!(source, width: 400, fit: :fit)

      assert CacheKey.build!(source, height: 400, fit: :crop) ==
               CacheKey.build!(source, height: 400, fit: :fit)
    end
  end

  describe "canonical source identity" do
    test "normalizes scheme, host case, IPv6, default ports, empty path, and fragments" do
      assert {:ok, "https://cdn.example.com/photo.jpg"} =
               CacheKey.canonical_source("HTTPS://CDN.Example.COM:443/photo.jpg#top")

      assert {:ok, "http://cdn.example.com/photo.jpg"} =
               CacheKey.canonical_source("HTTP://cdn.example.com:0080/photo.jpg")

      assert {:ok, "https://cdn.example.com/"} =
               CacheKey.canonical_source("https://cdn.example.com")

      assert {:ok, "https://cdn.example.com:8443/photo.jpg"} =
               CacheKey.canonical_source("https://cdn.example.com:8443/photo.jpg")

      assert CacheKey.canonical_source("http://[2001:0db8:0000:0000::1]/a.jpg") ==
               CacheKey.canonical_source("http://[2001:db8::1]/a.jpg")

      assert {:ok, "https://cdn.example.com/photo.jpg"} =
               CacheKey.canonical_source("https://cdn.example.com./photo.jpg")

      assert CacheKey.build!("https://cdn.example.com./photo.jpg") ==
               CacheKey.build!("https://cdn.example.com/photo.jpg")

      assert CacheKey.build!("HTTPS://CDN.Example.COM:443/photo.jpg#preview") ==
               CacheKey.build!("https://cdn.example.com/photo.jpg")
    end

    test "distinguishes different origins and path casing" do
      base = CacheKey.build!("https://cdn.example.com/Images/photo.jpg")

      refute base == CacheKey.build!("http://cdn.example.com/Images/photo.jpg")
      refute base == CacheKey.build!("https://other.example.com/Images/photo.jpg")
      refute base == CacheKey.build!("https://cdn.example.com:8443/Images/photo.jpg")
      refute base == CacheKey.build!("https://cdn.example.com/images/photo.jpg")
    end

    test "preserves nested queries, duplicates, and version parameters regardless of order" do
      url_a = "https://cdn.example.com/photo.jpg?v=2&album=a%26b&token=x+y%2Bz"
      url_b = "https://cdn.example.com/photo.jpg?token=x+y%2Bz&album=a%26b&v=2"

      assert {:ok, "https://cdn.example.com/photo.jpg?album=a%26b&token=x+y%2Bz&v=2"} =
               CacheKey.canonical_source(url_a)

      assert CacheKey.build!(url_a) == CacheKey.build!(url_b)

      # Different source versions must produce distinct cache keys
      refute CacheKey.build!("https://cdn.example.com/photo.jpg?v=1") ==
               CacheKey.build!("https://cdn.example.com/photo.jpg?v=2")

      # Duplicate parameters are preserved and sorted
      assert {:ok, "https://cdn.example.com/photo.jpg?tag=a&tag=b"} =
               CacheKey.canonical_source("https://cdn.example.com/photo.jpg?tag=b&tag=a")

      refute CacheKey.build!("https://cdn.example.com/photo.jpg?tag=a") ==
               CacheKey.build!("https://cdn.example.com/photo.jpg?tag=a&tag=a")

      # Empty trailing query marker is dropped
      assert CacheKey.build!("https://cdn.example.com/photo.jpg?") ==
               CacheKey.build!("https://cdn.example.com/photo.jpg")

      # Valueless flag and empty-value key= are distinguished
      assert {:ok, "https://cdn.example.com/photo.jpg?flag"} =
               CacheKey.canonical_source("https://cdn.example.com/photo.jpg?flag")

      assert {:ok, "https://cdn.example.com/photo.jpg?flag="} =
               CacheKey.canonical_source("https://cdn.example.com/photo.jpg?flag=")

      refute CacheKey.build!("https://cdn.example.com/photo.jpg?flag") ==
               CacheKey.build!("https://cdn.example.com/photo.jpg?flag=")

      # Percent-encoding casing is preserved by design
      refute CacheKey.build!("https://cdn.example.com/a%2fb.jpg") ==
               CacheKey.build!("https://cdn.example.com/a%2Fb.jpg")

      refute CacheKey.build!("https://cdn.example.com/photo.jpg?k=a%2fb") ==
               CacheKey.build!("https://cdn.example.com/photo.jpg?k=a%2Fb")
    end
  end

  describe "variants, versions, and namespace isolation" do
    test "distinguishes formats, dimensions, quality, and upscale" do
      source = "https://cdn.example.com/photo.jpg"
      base = CacheKey.build!(source, width: 800, quality: 80, format: :webp, upscale: false)

      for format <- [:avif, :jpg, :png] do
        refute base == CacheKey.build!(source, width: 800, format: format)
      end

      refute base == CacheKey.build!(source, width: 400)
      refute base == CacheKey.build!(source, height: 800)
      refute base == CacheKey.build!(source, width: 800, height: 600)
      refute base == CacheKey.build!(source, width: 800, quality: 75)
      refute base == CacheKey.build!(source, width: 800, upscale: true)
    end

    test "isolates entries by namespace and transformation version" do
      source = "https://cdn.example.com/photo.jpg"

      default_key = CacheKey.build!(source, width: 800)
      ns_a = CacheKey.build!(source, [width: 800], namespace: "app-a")
      ns_b = CacheKey.build!(source, [width: 800], namespace: "app-b")
      v2 = CacheKey.build!(source, [width: 800], version: "2")

      assert length(Enum.uniq([default_key, ns_a, ns_b, v2])) == 4
    end

    test "length-prefix framing prevents delimiter collisions across fields" do
      source = "https://cdn.example.com/photo.jpg"

      refute CacheKey.build!(source, [], namespace: "a:1;b", version: "c") ==
               CacheKey.build!(source, [], namespace: "a", version: "1;b:c")
    end
  end

  describe "secret safety" do
    test "opaque key never exposes raw URLs, secrets, or namespace names" do
      secret_token = "super-secret-upstream-token-987654"
      secret_ns = "confidential-tenant-slug"
      source = "https://private.cdn.example.com/assets/doc.png?sig=#{secret_token}&v=3"

      key = CacheKey.build!(source, [width: 640], namespace: secret_ns)

      assert key =~ ~r/\Aphoenix_image:v1:[0-9a-f]{64}\z/
      refute key =~ secret_token
      refute key =~ secret_ns
      refute key =~ "private.cdn.example.com"
      refute key =~ "assets/doc.png"
    end
  end

  describe "validation errors" do
    test "rejects invalid sources" do
      for bad_source <- [
            nil,
            "/images/photo.jpg",
            "ftp://cdn.example.com/photo.jpg",
            "https:///photo.jpg",
            "https://user:pass@cdn.example.com/photo.jpg",
            "https://cdn.example.com:99999/photo.jpg",
            "https://cdn.example.com:abc/photo.jpg",
            "https://cdn.example.com/" <> <<255>>
          ] do
        assert {:error, :invalid_source} = CacheKey.build(bad_source)
        assert_raise ArgumentError, fn -> CacheKey.build!(bad_source) end
      end
    end

    test "rejects invalid or unknown options" do
      source = "https://cdn.example.com/photo.jpg"

      for bad_opts <- [
            [width: 0],
            [width: -10],
            [height: "100"],
            [quality: 0],
            [quality: 101],
            [format: :gif],
            [fit: :cover],
            [fit: "crop"],
            [upscale: "true"],
            [max_upscale_factor: 1.0],
            [max_upscale_factor: Integer.pow(10, 400)],
            [upscale: true, max_upscale_factor: Integer.pow(10, 400)],
            [width: 800, width: -1],
            [width: 800, width: 800],
            [unknown: 123],
            :not_a_keyword_list
          ] do
        assert {:error, :invalid_options} = CacheKey.build(source, bad_opts)
      end

      for bad_key_opts <- [
            [namespace: ""],
            [namespace: :atom],
            [namespace: "a", namespace: ""],
            [namespace: "a", namespace: "a"],
            [version: ""],
            [version: 2],
            [version: "1", version: "2"],
            [extra: "value"]
          ] do
        assert {:error, :invalid_options} = CacheKey.build(source, [], bad_key_opts)
      end
    end
  end
end
