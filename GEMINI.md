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
- **`PhoenixImage.Component`**: Optional HEEx component that generates optimizer URLs and responsive `srcset` attributes.
- **Admission**: Plug and direct calls share per-node limits. See `guides/resource-protection.md` for static, protected and adaptive modes.

## Building and Running
- **Compile the project:** `mix compile`
- **Run tests:** `mix test`
- **Interactive shell:** `iex -S mix`
- **Format code:** `mix format`
- **Check documentation:** `mix docs --warnings-as-errors`

## Usage (HTTP Interface)
The `PhoenixImage.Plug` expects the following query parameters:
- `src`: Root-relative path or allowed absolute HTTP(S) URL (required).
- `w`: Target width in pixels (Optional).
- `h`: Target height in pixels (Optional).
- `q`: Output quality, 1-100 (Default: 80).
- `f`: Output format: `webp`, `avif`, `jpg`, `png` (Default: `webp`).
- `upscale`: `true` permits enlargement up to 2× (default: `false`).

**Example URL:**
`/images/optimize?src=/images/photo.jpg&w=800&f=webp`

## Development Conventions
- **Pull request branches:** Rebase onto the latest PR base branch. Do not merge the base into the PR branch. Follow the [pull request workflow](CONTRIBUTING.md#pull-requests).
- **Processing Logic:** Preserves aspect ratio and fits inside the requested box without cropping.
- **Caching:** Automatically sets `Cache-Control: public, max-age=31536000, immutable` for successful responses.
- **Error Handling:** See `PhoenixImage.Plug` for HTTP status codes and `PhoenixImage.Optimizer` for direct call errors.
- **Testing:** Uses a mock image server (`Bandit` + `Plug.Router`) in tests to verify full-stack processing without hitting real external URLs.

## Project Structure
- `lib/phoenix_image/`: Core library logic.
  - `optimizer.ex`: Image processing engine.
  - `plug.ex`: HTTP interface.
- `test/phoenix_image/`: Functional and unit tests.
  - `plug_test.exs`: Integration tests for the optimization pipeline.
- `mix.exs`: Project configuration and dependencies.
