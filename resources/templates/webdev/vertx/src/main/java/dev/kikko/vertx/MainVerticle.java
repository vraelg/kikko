package dev.kikko.vertx;

import io.vertx.core.AbstractVerticle;
import io.vertx.core.Promise;
import io.vertx.core.Vertx;
import io.vertx.core.json.JsonObject;
import io.vertx.ext.web.Router;

public class MainVerticle extends AbstractVerticle {
  public static void main(String[] args) {
    Vertx.vertx().deployVerticle(new MainVerticle());
  }

  @Override
  public void start(Promise<Void> startPromise) {
    Router router = Router.router(vertx);
    router.get("/").handler(ctx ->
      ctx.response()
        .putHeader("content-type", "application/json")
        .end(new JsonObject().put("service", "kikko-vertx").put("status", "ok").encode())
    );
    router.get("/healthz").handler(ctx -> ctx.response().end("ok"));

    vertx.createHttpServer()
      .requestHandler(router)
      .listen(8888, "0.0.0.0")
      .<Void>mapEmpty()
      .onComplete(startPromise);
  }
}
