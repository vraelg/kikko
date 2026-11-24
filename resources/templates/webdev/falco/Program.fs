module Program

open Falco
open Falco.Routing
open Falco.HostBuilder
open Microsoft.AspNetCore.Hosting

[<EntryPoint>]
let main args =
    webHost args {
        configureWebHost (fun wb -> wb.UseUrls("http://0.0.0.0:8080") |> ignore)
        endpoints [
            get "/" (Response.ofJson {| service = "kikko-falco"; status = "ok" |})
            get "/healthz" (Response.ofPlainText "ok")
        ]
    }
    0
