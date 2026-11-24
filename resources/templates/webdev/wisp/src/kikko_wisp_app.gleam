import gleam/erlang/process
import mist
import wisp.{type Request, type Response}
import wisp/wisp_mist

pub fn handle_request(req: Request) -> Response {
  case wisp.path_segments(req) {
    [] ->
      wisp.json_response(
        "{\"service\":\"kikko-wisp\",\"status\":\"ok\"}",
        200,
      )
    ["healthz"] -> wisp.ok() |> wisp.string_body("ok")
    _ -> wisp.not_found()
  }
}

pub fn main() {
  wisp.configure_logger()
  let secret_key_base = wisp.random_string(64)

  let assert Ok(_) =
    wisp_mist.handler(handle_request, secret_key_base)
    |> mist.new
    |> mist.bind("0.0.0.0")
    |> mist.port(8000)
    |> mist.start_http

  process.sleep_forever()
}
