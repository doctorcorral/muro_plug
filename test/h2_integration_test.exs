defmodule MuroPlug.H2RouterTest do
  use ExUnit.Case, async: true

  alias MuroPlug.MintClient

  @moduletag :capture_log

  defmodule Teapot do
    defexception message: "short and stout", plug_status: 418
  end

  defmodule Router do
    use Plug.Router

    plug(Plug.Head)
    plug(Plug.Parsers, parsers: [:urlencoded, :multipart])
    plug(:match)
    plug(:dispatch)

    get "/hello/:name" do
      send_resp(conn, 200, "hello #{name} #{get_http_protocol(conn)}")
    end

    post "/form" do
      conn
      |> put_resp_content_type("text/plain")
      |> send_resp(201, "#{conn.body_params["a"]}+#{conn.body_params["b"]}")
    end

    post "/upload" do
      %Plug.Upload{path: path, filename: name} = conn.body_params["file"]
      send_resp(conn, 200, "#{name}:#{byte_size(File.read!(path))}:#{conn.body_params["note"]}")
    end

    get "/static" do
      conn
      |> put_resp_content_type("text/plain")
      |> send_file(200, Path.expand("../mix.exs", __DIR__))
    end

    get "/stream" do
      conn = send_chunked(conn, 200)

      Enum.reduce(1..5, conn, fn i, conn ->
        {:ok, conn} = chunk(conn, "chunk-#{i};")
        conn
      end)
    end

    get "/bad" do
      _ = conn
      raise Plug.BadRequestError
    end

    get "/teapot" do
      _ = conn
      raise MuroPlug.H2RouterTest.Teapot
    end

    get "/boom" do
      _ = conn
      raise "boom"
    end

    match _ do
      send_resp(conn, 404, "nope")
    end
  end

  setup do
    port = MuroPlug.TestClient.serve(Router, [])
    {:ok, port: port, c: MintClient.connect(port)}
  end

  defp call(c, method, path, headers \\ [], body \\ nil) do
    {c, ref} = MintClient.request(c, method, path, headers, body)
    MintClient.await(c, ref)
  end

  test "a Plug.Router app over HTTP/2: GET, form POST, 404, file, HEAD, chunks", %{c: c} do
    {c, r} = call(c, "GET", "/hello/muro")
    assert {r.status, r.body} == {200, "hello muro HTTP/2"}

    {c, r} =
      call(
        c,
        "POST",
        "/form",
        [{"content-type", "application/x-www-form-urlencoded"}],
        "a=1&b=two"
      )

    assert {r.status, r.body} == {201, "1+two"}
    assert {"content-type", "text/plain; charset=utf-8"} in r.headers

    {c, r} = call(c, "GET", "/missing")
    assert {r.status, r.body} == {404, "nope"}

    {c, r} = call(c, "GET", "/static")
    assert r.body == File.read!(Path.expand("../mix.exs", __DIR__))

    {c, r} = call(c, "HEAD", "/hello/x")
    assert {r.status, r.body} == {200, ""}
    assert {"content-length", "14"} in r.headers

    {_c, r} = call(c, "GET", "/stream")
    assert r.body == "chunk-1;chunk-2;chunk-3;chunk-4;chunk-5;"
  end

  test "Plug.Parsers reads a multipart upload from DATA frames", %{c: c} do
    file = :crypto.strong_rand_bytes(250_000)
    boundary = "----muroplugboundary"

    body =
      [
        "--#{boundary}\r\ncontent-disposition: form-data; name=\"note\"\r\n\r\nhi\r\n",
        "--#{boundary}\r\ncontent-disposition: form-data; name=\"file\"; filename=\"f.bin\"\r\n",
        "content-type: application/octet-stream\r\n\r\n",
        file,
        "\r\n--#{boundary}--\r\n"
      ]
      |> IO.iodata_to_binary()

    {_c, r} =
      call(
        c,
        "POST",
        "/upload",
        [{"content-type", "multipart/form-data; boundary=#{boundary}"}],
        body
      )

    assert {r.status, r.body} == {200, "f.bin:250000:hi"}
  end

  test "a Plug.Router exception (wrapped by Plug.Router) answers its plug_status", %{c: c} do
    {c, r} = call(c, "GET", "/bad")
    assert r.status == 400
    {c, r} = call(c, "GET", "/teapot")
    assert r.status == 418
    {c, r} = call(c, "GET", "/boom")
    assert r.status == 500
    {_c, r} = call(c, "GET", "/hello/after")
    assert r.status == 200
  end
end

defmodule MuroPlug.H2PhoenixTest do
  use ExUnit.Case, async: false

  alias MuroPlug.{MintClient, TestCert}

  @moduletag :capture_log

  defmodule PageController do
    use Phoenix.Controller, formats: [:html]

    def index(conn, _params),
      do: text(conn, "phoenix on muro #{Plug.Conn.get_http_protocol(conn)}")

    def echo(conn, params),
      do: text(conn, "#{params["id"]}:#{params["x"]}:#{conn.assigns[:seen]}")

    def json_like(conn, _params) do
      conn |> put_resp_content_type("text/plain") |> send_resp(200, "scheme=#{conn.scheme}")
    end
  end

  defmodule ErrorText do
    def render(template, _assigns),
      do: Phoenix.Controller.status_message_from_template(template)
  end

  defmodule Router do
    use Phoenix.Router

    pipeline :api do
      plug(:mark)
    end

    scope "/" do
      pipe_through(:api)
      get("/", PageController, :index)
      get("/scheme", PageController, :json_like)
      post("/echo/:id", PageController, :echo)
    end

    def mark(conn, _), do: Plug.Conn.assign(conn, :seen, "piped")
  end

  defmodule Endpoint do
    use Phoenix.Endpoint, otp_app: :muro_plug

    plug(Plug.Parsers, parsers: [:urlencoded])
    plug(Router)
  end

  setup_all do
    Application.put_env(:muro_plug, Endpoint,
      adapter: MuroPlug.PhoenixAdapter,
      server: true,
      http: [ip: {127, 0, 0, 1}, port: 0, http2_options: [max_concurrent_streams: 50]],
      https: [
        ip: {127, 0, 0, 1},
        port: 0,
        certfile: TestCert.certfile(),
        keyfile: TestCert.keyfile()
      ],
      secret_key_base: String.duplicate("a", 64),
      url: [host: "localhost"],
      render_errors: [formats: [text: ErrorText], layout: false]
    )

    start_supervised!(Endpoint)
    {:ok, {_ip, http}} = Endpoint.server_info(:http)
    {:ok, {_ip, https}} = Endpoint.server_info(:https)
    {:ok, http: http, https: https}
  end

  defp call(c, method, path, headers \\ [], body \\ nil) do
    {c, ref} = MintClient.request(c, method, path, headers, body)
    MintClient.await(c, ref)
  end

  test "a Phoenix endpoint over h2c: controller, pipeline, params", %{http: port} do
    c = MintClient.connect(port)
    {c, r} = call(c, "GET", "/")
    assert {r.status, r.body} == {200, "phoenix on muro HTTP/2"}
    assert {"content-type", "text/plain; charset=utf-8"} in r.headers

    {_c, r} =
      call(c, "POST", "/echo/7", [{"content-type", "application/x-www-form-urlencoded"}], "x=y")

    assert {r.status, r.body} == {200, "7:y:piped"}
  end

  test "a Phoenix endpoint over TLS with ALPN h2", %{https: port} do
    c =
      MintClient.connect(port,
        scheme: :https,
        transport_opts: [cacertfile: TestCert.cacertfile(), verify: :verify_peer]
      )

    assert MintClient.protocol(c) == :http2
    {_c, r} = call(c, "GET", "/scheme")
    assert {r.status, r.body} == {200, "scheme=https"}
  end

  test "render_errors answers a NoRouteError with 404 on HTTP/2, and the connection lives",
       %{http: port} do
    c = MintClient.connect(port)
    {c, r} = call(c, "GET", "/missing")
    assert {r.status, r.body} == {404, "Not Found"}
    {_c, r} = call(c, "GET", "/")
    assert r.status == 200
  end

  test "HTTP/1.1 is still served on the same Phoenix ports", %{http: port} do
    r = MuroPlug.TestClient.request(port, "GET / HTTP/1.1\r\nHost: localhost\r\n\r\n")
    assert {r.status, r.body} == {200, "phoenix on muro HTTP/1.1"}
  end

  test "the endpoint's :http2_options reach the server's SETTINGS", %{http: port} do
    c = MuroPlug.H2Raw.connect(port)
    settings = for <<id::16, v::32 <- c.server_settings>>, into: %{}, do: {id, v}
    assert settings[3] == 50
  end
end
