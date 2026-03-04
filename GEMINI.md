# GEMINI.md - Instructional Context for `phoenix_image`

## Project Overview
`phoenix_image` is an Elixir-based library that provides an on-demand image optimization Plug for Phoenix applications. It allows fetching, resizing, and serving images dynamically via HTTP.

- **Main Technologies:**
  - [Elixir](https://elixir-lang.org/)
  - [Image](https://hexdocs.pm/image/Image.html) (libvips-based image processing)
  - [Plug](https://hexdocs.pm/plug/readme.html) (HTTP interface)
  - [Req](https://hexdocs.pm/req/Req.html) (HTTP client for fetching remote images)
  - [Bandit](https://hexdocs.pm/bandit/Bandit.html) (Used for testing the HTTP layer)

## Core Components
- **`PhoenixImage.Optimizer`**: The engine responsible for fetching images from remote URLs and applying transformations (resizing, quality adjustment, format conversion) using the `image` library.
- **`PhoenixImage.Plug`**: The HTTP interface that exposes the optimizer. It parses query parameters and serves the processed image with appropriate caching headers.

## Building and Running
- **Compile the project:** `mix compile`
- **Run tests:** `mix test`
- **Interactive shell:** `iex -S mix`
- **Format code:** `mix format`

## Usage (HTTP Interface)
The `PhoenixImage.Plug` expects the following query parameters:
- `src`: Absolute URL of the source image (Required).
- `w`: Target width in pixels (Optional).
- `h`: Target height in pixels (Optional).
- `q`: Output quality, 1-100 (Default: 80).
- `f`: Output format: `webp`, `avif`, `jpg`, `png` (Default: `webp`).

**Example URL:**
`http://your-app.com/images/optimize?src=https://example.com/photo.jpg&w=800&f=webp`

## Development Conventions
- **Processing Logic:** Uses "smart crop" (thumbnail) when both width and height are provided. Maintains aspect ratio if only one dimension is given.
- **Caching:** Automatically sets `Cache-Control: public, max-age=31536000, immutable` for successful responses.
- **Error Handling:** Returns `404` if the source image is missing, `400` for invalid parameters, and `500` for processing failures.
- **Testing:** Uses a mock image server (`Bandit` + `Plug.Router`) in tests to verify full-stack processing without hitting real external URLs.

## Project Structure
- `lib/phoenix_image/`: Core library logic.
  - `optimizer.ex`: Image processing engine.
  - `plug.ex`: HTTP interface.
- `test/phoenix_image/`: Functional and unit tests.
  - `plug_test.exs`: Integration tests for the optimization pipeline.
- `mix.exs`: Project configuration and dependencies.
