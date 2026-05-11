defmodule PhoenixImage do
  @moduledoc """
  Public entry module for `phoenix_image`.

  This package is primarily used through `PhoenixImage.Plug`, which exposes
  an HTTP API for on-demand image transformation:

  - Fetch image from absolute `http/https` source or root-relative path
  - Resize while preserving aspect ratio
  - Transcode to `webp`, `avif`, `jpg`, or `png`
  - Return long-lived cache headers

  See `PhoenixImage.Plug` for request contract and options.
  """
end
