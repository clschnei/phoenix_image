defmodule PhoenixImage do
  @moduledoc """
  On-demand image optimization for Phoenix and Plug applications.

  * Render responsive `<img>` tags in HEEx with `PhoenixImage.Component`.
  * Serve resized WebP, AVIF, JPEG or PNG responses with `PhoenixImage.Plug`.
  * Get the encoded bytes directly with `PhoenixImage.Optimizer.process/2`.

  The component builds URLs; the Plug processes the browser's request.
  Only the component requires LiveView. Start with the [quick start](README.md).
  """
end
