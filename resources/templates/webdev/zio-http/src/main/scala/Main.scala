import zio.*
import zio.http.*

object Main extends ZIOAppDefault:
  private val routes = Routes(
    Method.GET / Root -> handler(
      Response.json("{\"service\":\"kikko-zio-http\",\"status\":\"ok\"}")
    ),
    Method.GET / "healthz" -> handler(Response.text("ok")),
  )

  override val run: ZIO[Any, Throwable, Nothing] =
    Server.serve(routes).provide(Server.defaultWithPort(8080))
