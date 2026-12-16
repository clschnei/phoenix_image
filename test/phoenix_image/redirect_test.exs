defmodule PhoenixImage.RedirectTest do
  use ExUnit.Case, async: false

  import Plug.Test

  alias PhoenixImage.Optimizer

  defmodule Upstream do
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, {test, image}) do
      send(test, {:upstream, conn.request_path})

      case conn.path_info do
        ["image.png"] ->
          send_resp(conn, 200, image)

        ["redirect", status] ->
          conn
          |> put_resp_header("location", "/image.png")
          |> send_resp(String.to_integer(status), "")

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

    pid =
      start_supervised!({Bandit, plug: {Upstream, {self(), binary}}, ip: {127, 0, 0, 1}, port: 0})

    {:ok, {{127, 0, 0, 1}, port}} = ThousandIsland.listener_info(pid)
    %{origin: "http://127.0.0.1:#{port}"}
  end

  for mode <- [:static, :protected, :adaptive] do
    @tag mode: mode
    test "#{mode} rejects redirects without following them through the Plug or direct calls",
         %{origin: origin} do
      assert %Plug.Conn{status: 200, resp_body: body} = optimize("/image.png", origin)
      assert byte_size(body) > 0
      assert_received {:upstream, "/image.png"}

      assert {:ok, binary, "image/png", _metadata} =
               Optimizer.process(origin <> "/image.png", format: :png)

      assert byte_size(binary) > 0
      assert_received {:upstream, "/image.png"}

      for path <- [
            "/redirect/301",
            "/redirect/302",
            "/redirect/303",
            "/redirect/307",
            "/redirect/308",
            "/self"
          ] do
        assert %Plug.Conn{status: 502} = optimize(path, origin)
        assert_received {:upstream, ^path}
        refute_received {:upstream, _}

        assert {:error, :fetch_failed} = Optimizer.process(origin <> path, format: :png)
        assert_received {:upstream, ^path}
        refute_received {:upstream, _}
      end
    end
  end

  defp optimize(source, origin) do
    query = URI.encode_query(%{src: source, f: "png"})
    PhoenixImage.Plug.call(conn(:get, "/images/optimize?" <> query), origin: origin)
  end
end
