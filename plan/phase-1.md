Here is the **Phase 1 Execution Plan** for the `phoenix_image` repository. You can pass this directly to the Gemini CLI or an AI coding agent to scaffold the project.

### Project Specification: `phoenix_image` (Phase 1)

**Goal:** Create a Mix library that provides an on-demand image optimization Plug for Phoenix applications. This phase focuses solely on the backend processing pipeline (fetching, resizing, and serving).

#### 1. Repository Setup

- **Project Name:** `phoenix_image`
- **Type:** Elixir Mix Project (Library)
- **Elixir Version:** `~> 1.15`
- **System Requirement:** `libvips` (Must be installed on the host machine).

#### 2. Dependencies

Add the following libraries to `mix.exs`:

- **`{:image, "~> 0.54"}`**: The core engine for image processing (based on libvips).
- **`{:plug, "~> 1.14"}`**: To create the HTTP endpoint interface.
- **`{:req, "~> 0.5"}`**: To fetch remote images (e.g., from S3 or external URLs) before optimization.

#### 3. Core Modules to Implement

**A. `PhoenixImage.Optimizer**`

- **Purpose:** The "Engine". It handles the raw image manipulation.
- **Key Function:** `process(source, options)`
- **Requirements:**
- Accept a `source` (can be a local file path or a remote URL).
- Accept `options` keyword list: `width`, `height`, `quality`, `format`.
- **Logic:**

1. Fetch the image (if remote) or open it (if local).
2. Resize the image.

- If `width` AND `height` are provided: Use "smart crop" (thumbnail) logic to fill dimensions.
- If only `width` or only `height` is provided: Resize while maintaining aspect ratio.

3. Apply quality compression (default to 80 if not specified).
4. Return the processed binary data and the mime type.

**B. `PhoenixImage.Plug**`

- **Purpose:** The "Interface". It exposes the Optimizer to the browser via HTTP.
- **Requirements:**
- Extract query parameters: `src` (source URL), `w` (width), `q` (quality), `f` (format).
- **Validation:** Ensure `src` exists and `w`/`q` are valid integers.
- **Processing:** Call `PhoenixImage.Optimizer.process/2`.
- **Response:**
- **Success (200):** Return the image binary with the correct `Content-Type`.
- **Caching:** Set `Cache-Control: public, max-age=31536000, immutable` (Critical for performance).
- **Error (400/500):** Return a text error if processing fails or params are missing.

#### 4. Out of Scope (for Phase 1)

- HMAC Token Signing/Verification (Security).
- Frontend Components (Heex).
- Blur-up placeholder generation.
- Advanced format negotiation (e.g., auto-converting to AVIF based on browser headers).

#### 5. Verification Plan

- Create a test that passes a mock image URL to the Plug and asserts that it returns a 200 OK with a binary body and correct Cache-Control headers.
