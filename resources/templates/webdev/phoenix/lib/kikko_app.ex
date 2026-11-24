defmodule KikkoApp.Application do
  use Application

  @impl true
  def start(_type, _args) do
    children = [
      KikkoAppWeb.Endpoint
    ]
    Supervisor.start_link(children, strategy: :one_for_one, name: KikkoApp.Supervisor)
  end
end

defmodule KikkoAppWeb.ErrorJSON do
  def render(template, _assigns), do: %{errors: %{detail: Phoenix.Controller.status_message_from_template(template)}}
end

defmodule KikkoAppWeb.HomeController do
  use Phoenix.Controller, formats: [:json]

  def index(conn, _params) do
    json(conn, %{service: "kikko-phoenix", status: "ok"})
  end

  def healthz(conn, _params) do
    text(conn, "ok")
  end
end

defmodule KikkoAppWeb.Router do
  use Phoenix.Router

  pipeline :api do
    plug :accepts, ["json"]
  end

  scope "/", KikkoAppWeb do
    pipe_through :api
    get "/", HomeController, :index
    get "/healthz", HomeController, :healthz
  end
end

defmodule KikkoAppWeb.Endpoint do
  use Phoenix.Endpoint, otp_app: :kikko_app
  plug Plug.RequestId
  plug Plug.Parsers,
    parsers: [:urlencoded, :multipart, :json],
    pass: ["*/*"],
    json_decoder: Phoenix.json_library()
  plug KikkoAppWeb.Router
end
