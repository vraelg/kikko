import Vapor

var env = try Environment.detect()
try LoggingSystem.bootstrap(from: &env)

let app = try await Application.make(env)
app.http.server.configuration.hostname = "0.0.0.0"
app.http.server.configuration.port = 8080

app.get { _ in
    ["service": "kikko-vapor", "status": "ok"]
}

app.get("healthz") { _ in
    "ok"
}

try await app.execute()
try await app.asyncShutdown()
