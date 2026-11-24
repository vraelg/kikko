var builder = WebApplication.CreateBuilder(args);
var app = builder.Build();

app.MapGet("/", () => Results.Ok(new {
    service = "kikko-aspnet-core",
    status = "ok"
}));

app.MapGet("/healthz", () => Results.Text("ok"));

app.Run("http://0.0.0.0:8080");
