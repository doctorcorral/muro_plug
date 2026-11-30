defmodule BenchHello.Endpoint do
  @moduledoc """
  The same Plug, mounted as a Phoenix endpoint so each adapter serves
  one application.
  """

  use Phoenix.Endpoint, otp_app: :bench_hello

  plug(BenchHello.Plug)
end
