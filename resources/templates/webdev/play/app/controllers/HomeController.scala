package controllers

import javax.inject.*
import play.api.libs.json.Json
import play.api.mvc.*

@Singleton
class HomeController @Inject()(val controllerComponents: ControllerComponents) extends BaseController:
  def index(): Action[AnyContent] = Action {
    Ok(Json.obj("service" -> "kikko-play", "status" -> "ok"))
  }

  def healthz(): Action[AnyContent] = Action {
    Ok("ok")
  }
