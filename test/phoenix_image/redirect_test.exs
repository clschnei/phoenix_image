defmodule PhoenixImage.RedirectTest do
  use ExUnit.Case, async: false

  import Plug.Test

  alias PhoenixImage.Optimizer

  defmodule Upstream do
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, {test, listener, image, other_origin}) do
      send(test, {:upstream, listener, conn.request_path})

      case conn.path_info do
        ["image.png"] ->
          send_resp(conn, 200, image)

        ["redirect", status] ->
          conn
          |> put_resp_header("location", "/image.png")
          |> send_resp(String.to_integer(status), "")

        ["other-origin"] ->
          conn
          |> put_resp_header("location", other_origin <> "/image.png")
          |> send_resp(302, "")

        ["streaming-redirect"] ->
          conn =
            conn
            |> put_resp_header("location", "/image.png")
            |> send_chunked(302)

          send(test, {:redirect_headers_sent, self()})

          receive do
            :finish_redirect -> conn
          after
            5_000 -> conn
          end

        ["self"] ->
          conn
          |> put_resp_header("location", "/self")
          |> send_resp(302, "")
      end
    end
  end

  setup %{mode: mode} do
    previous_mode = Application.fetch_env(:phx_image, :mode)
    :ok = Application.stop(:phx_image)

    on_exit(fn ->
      :ok = Application.stop(:phx_image)

      case previous_mode do
        {:ok, previous} -> Application.put_env(:phx_image, :mode, previous)
        :error -> Application.delete_env(:phx_image, :mode)
      end

      :ok = Application.start(:phx_image)
    end)

    Application.put_env(:phx_image, :mode, mode)
    :ok = Application.start(:phx_image)

    {:ok, image} = Image.new(8, 4, color: :red)
    {:ok, binary} = Image.write(image, :memory, suffix: ".png")

    other_origin = start_upstream(:secondary, binary)
    origin = start_upstream(:primary, binary, other_origin)
    opts = PhoenixImage.Plug.init(origin: origin, allowed_origins: [other_origin])
    %{origin: origin, other_origin: other_origin, opts: opts}
  end

  for mode <- [:static, :protected, :adaptive] do
    @tag mode: mode
    test "#{mode} rejects redirects without following them through the Plug or direct calls",
         %{origin: origin, other_origin: other_origin, opts: opts} do
      assert %Plug.Conn{status: 200, resp_body: body} = optimize("/image.png", opts)
      assert byte_size(body) > 0
      assert_received {:upstream, :primary, "/image.png"}

      assert {:ok, binary, "image/png", _metadata} =
               Optimizer.process(origin <> "/image.png", format: :png)

      assert byte_size(binary) > 0
      assert_received {:upstream, :primary, "/image.png"}

      assert %Plug.Conn{status: 200} = optimize(other_origin <> "/image.png", opts)
      assert_received {:upstream, :secondary, "/image.png"}

      assert {:ok, _, "image/png", _} =
               Optimizer.process(other_origin <> "/image.png", format: :png)

      assert_received {:upstream, :secondary, "/image.png"}

      for path <- [
            "/redirect/301",
            "/redirect/302",
            "/redirect/303",
            "/redirect/307",
            "/redirect/308",
            "/self",
            "/other-origin"
          ] do
        assert %Plug.Conn{status: 502} = optimize(path, opts)
        assert_received {:upstream, :primary, ^path}
        refute_received {:upstream, _, _}

        assert {:error, :fetch_failed} = Optimizer.process(origin <> path, format: :png)
        assert_received {:upstream, :primary, ^path}
        refute_received {:upstream, _, _}
      end
    end
  end

  @tag mode: :static
  test "static mode classifies a redirect while the response body is still open",
       %{origin: origin, opts: opts} do
    path = "/streaming-redirect"
    plug = Task.async(fn -> optimize(path, opts) end)
    assert_receive {:redirect_headers_sent, server}, 1_000
    assert %Plug.Conn{status: 502} = Task.await(plug, 1_000)
    send(server, :finish_redirect)
    assert_received {:upstream, :primary, ^path}
    refute_received {:upstream, _, _}

    direct = Task.async(fn -> Optimizer.process(origin <> path, format: :png) end)
    assert_receive {:redirect_headers_sent, server}, 1_000
    assert {:error, :fetch_failed} = Task.await(direct, 1_000)
    send(server, :finish_redirect)
    assert_received {:upstream, :primary, ^path}
    refute_received {:upstream, _, _}
  end

  defp start_upstream(listener, image, other_origin \\ nil) do
    pid =
      start_supervised!(
        Supervisor.child_spec(
          {Bandit,
           plug: {Upstream, {self(), listener, image, other_origin}}, ip: {127, 0, 0, 1}, port: 0},
          id: listener
        )
      )

    {:ok, {{127, 0, 0, 1}, port}} = ThousandIsland.listener_info(pid)
    "http://127.0.0.1:#{port}"
  end

  defp optimize(source, opts) do
    query = URI.encode_query(%{src: source, f: "png"})
    PhoenixImage.Plug.call(conn(:get, "/images/optimize?" <> query), opts)
  end
end
