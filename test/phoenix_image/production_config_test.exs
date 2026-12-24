defmodule PhoenixImage.ProductionConfigTest do
  use ExUnit.Case, async: false

  import Plug.Conn
  import Plug.Test

  @guide Path.expand("../../guides/resource-protection.md", __DIR__)
  @logo Path.expand("../../demo/priv/static/images/sunburst-logo.png", __DIR__)

  defmodule Upstream do
    import Plug.Conn

    def init(images), do: images

    def call(conn, images) do
      {type, image} = Map.fetch!(images, conn.request_path)

      conn
      |> put_resp_content_type(type)
      |> send_resp(200, image)
    end
  end

  test "the documented production config serves supported inputs and rejects oversized and unsupported inputs" do
    guide = File.read!(@guide)
    assert [_, snippet] = Regex.run(~r/```elixir\n(# config\/runtime\.exs\n.*?)\n```/s, guide)
    config = Config.Reader.eval!("config/runtime.exs", snippet) |> Keyword.fetch!(:phx_image)

    previous =
      Map.new(config, fn {key, _value} -> {key, Application.fetch_env(:phx_image, key)} end)

    :ok = Application.stop(:phx_image)

    on_exit(fn ->
      assert Application.stop(:phx_image) in [:ok, {:error, {:not_started, :phx_image}}]

      for {key, value} <- previous do
        case value do
          {:ok, value} -> Application.put_env(:phx_image, key, value)
          :error -> Application.delete_env(:phx_image, key)
        end
      end

      :ok = Application.start(:phx_image)
    end)

    :ok = Application.put_all_env(phx_image: config)
    :ok = Application.start(:phx_image)

    oversized = Image.new!(4097, 1, color: :red)
    {:ok, oversized_png} = Image.write(oversized, :memory, suffix: ".png")
    landscape = Image.new!(2304, 1152, color: :red)
    {:ok, landscape_png} = Image.write(landscape, :memory, suffix: ".png")
    gif = Base.decode64!("R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7")

    images = %{
      "/logo.png" => {"image/png", File.read!(@logo)},
      "/landscape.png" => {"image/png", landscape_png},
      "/oversized.png" => {"image/png", oversized_png},
      "/unsupported.gif" => {"image/gif", gif}
    }

    upstream = start_supervised!({Bandit, plug: {Upstream, images}, ip: {127, 0, 0, 1}, port: 0})
    {:ok, {{127, 0, 0, 1}, port}} = ThousandIsland.listener_info(upstream)
    opts = PhoenixImage.Plug.init(origin: "http://127.0.0.1:#{port}")

    assert %Plug.Conn{status: 200, resp_body: body} = response = optimize("/logo.png", opts)
    assert ["image/webp" <> _] = get_resp_header(response, "content-type")
    assert {:ok, image} = Image.from_binary(body)
    assert Image.width(image) == 32
    assert %Plug.Conn{status: 413} = optimize("/oversized.png", opts)
    assert %Plug.Conn{status: 415} = optimize("/unsupported.gif", opts)

    attrs =
      PhoenixImage.Component.image_attrs(
        src: "/landscape.png",
        alt: "",
        width: 1024,
        height: 512,
        intrinsic_width: 2304,
        intrinsic_height: 1152,
        sizes: "100vw"
      )

    refute attrs.srcset =~ " 3840w"

    assert [candidate, "2048w"] =
             attrs.srcset |> String.split(", ") |> List.last() |> String.split()

    assert %Plug.Conn{status: 200, resp_body: body} =
             PhoenixImage.Plug.call(conn(:get, candidate), opts)

    assert {:ok, image} = Image.from_binary(body)
    assert {Image.width(image), Image.height(image)} == {2048, 1024}
    assert %Plug.Conn{status: 200} = PhoenixImage.Plug.call(conn(:get, attrs.src), opts)
  end

  defp optimize(source, opts) do
    query = URI.encode_query(%{src: source, w: 32})
    PhoenixImage.Plug.call(conn(:get, "/images/optimize?" <> query), opts)
  end
end
