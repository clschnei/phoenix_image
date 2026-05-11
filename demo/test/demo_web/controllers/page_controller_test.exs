defmodule DemoWeb.PageControllerTest do
  use DemoWeb.ConnCase

  test "GET /", %{conn: conn} do
    conn = get(conn, ~p"/")
    body = html_response(conn, 200)
    assert body =~ "PhoenixImage Demo"
    assert body =~ "/images/optimize"
    assert body =~ "Component preview"
    assert body =~ "srcset="
    assert body =~ "sunburst-logo.png"
  end
end
