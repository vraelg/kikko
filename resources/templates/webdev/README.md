# Kikko Vendored Webdev Project Templates (`/usr/share/kikko/templates/webdev`)

When `domains.webdev = true` (enabled via `guests.webdev` or `vmLib.mixins.webdev`), Kikko mounts **23 Nix-vendored web framework starter templates** across **18 language ecosystems** at `/usr/share/kikko/templates/webdev/<stack>` inside the isolated Guest VM.

Because `/usr/share/kikko/templates/webdev` points into the read-only Guest `/nix/store`, copy any starter into your writable `~/workspace` using `--no-preserve=mode`:

```bash
cp -R --no-preserve=mode /usr/share/kikko/templates/webdev/<stack> ~/workspace/my-app
cd ~/workspace/my-app
```

---

## Catalog of Vendored Starter Stacks (23 Frameworks)

| Language | Stack Directory | Framework | Default Port | Starter Entrypoint |
| :--- | :--- | :--- | :---: | :--- |
| **C#** | [`aspnet-core/`](./aspnet-core/README.md) | ASP.NET Core Minimal API (`.NET 9`) | `8080` | `dotnet run` |
| **Dart** | [`jaspr/`](./jaspr/README.md) | Jaspr (`jaspr`) | `8080` | `dart pub get && dart run lib/main.dart` |
| **Elixir** | [`phoenix/`](./phoenix/README.md) | Phoenix (`Bandit` + `Phoenix.Endpoint`) | `4000` | `mix deps.get && mix phx.server` |
| **F#** | [`falco/`](./falco/README.md) | Falco (`Falco` on Kestrel) | `8080` | `dotnet run` |
| **Gleam** | [`wisp/`](./wisp/README.md) | Wisp + Mist (`BEAM`) | `8000` | `gleam run` |
| **Go** | [`hugo/`](./hugo/README.md) | Hugo Static Site Generator | `1313` | `hugo server --bind 0.0.0.0` |
| **Java** | [`spring-boot/`](./spring-boot/README.md) | Spring Boot 3 (`Maven` / `JDK 25`) | `8080` | `mvn spring-boot:run` |
| **Java** | [`vertx/`](./vertx/README.md) | Eclipse Vert.x 4 (`Maven` / `JDK 25`) | `8888` | `mvn compile exec:java` |
| **JS / TS** | [`astro/`](./astro/README.md) | Astro 5 (`TypeScript`) | `4321` | `pnpm install && pnpm dev --host 0.0.0.0` |
| **JS / TS** | [`nextjs/`](./nextjs/README.md) | Next.js 15 App Router (`TypeScript`) | `3000` | `pnpm install && pnpm dev --hostname 0.0.0.0` |
| **Julia** | [`genie/`](./genie/README.md) | Genie.jl (`Julia`) | `8000` | `julia --project=. app.jl` |
| **Lua** | [`lapis/`](./lapis/README.md) | Lapis (`LuaRocks` + `OpenResty` / `cqueues`) | `8080` | `luarocks install --local lapis && ~/.luarocks/bin/lapis server` |
| **OCaml** | [`dream/`](./dream/README.md) | Dream (`Opam` + `Dune`) | `8080` | `opam switch create . 5.2.1 --deps-only -y && opam exec -- dune exec kikko_dream_app` |
| **Perl** | [`mojolicious/`](./mojolicious/README.md) | Mojolicious (`Mojolicious::Lite`) | `3000` | `morbo app.pl` |
| **PHP** | [`laravel/`](./laravel/README.md) | Laravel (`PHP 8.4` + `Composer`) | `8000` | `composer install && php artisan serve --host=0.0.0.0` |
| **Python** | [`django/`](./django/README.md) | Django 5 (`uv` / `Python 3`) | `8000` | `uv run python manage.py runserver 0.0.0.0:8000` |
| **Python** | [`fastapi/`](./fastapi/README.md) | FastAPI + Uvicorn (`uv` / `Python 3`) | `8000` | `uv run uvicorn app.main:app --host 0.0.0.0 --port 8000` |
| **Ruby** | [`rails/`](./rails/README.md) | Ruby on Rails 8 (`Bundler` + `Puma`) | `3000` | `bundle install && bundle exec puma -b tcp://0.0.0.0:3000 config.ru` |
| **Rust** | [`axum/`](./axum/README.md) | Axum + Tokio (`Cargo`) | `3000` | `cargo run` |
| **Rust** | [`actix-web/`](./actix-web/README.md) | Actix Web 4 (`Cargo`) | `8080` | `cargo run` |
| **Scala** | [`play/`](./play/README.md) | Play Framework 3 (`sbt` / `Scala 3`) | `9000` | `sbt run` |
| **Scala** | [`zio-http/`](./zio-http/README.md) | ZIO HTTP (`sbt` / `Scala 3`) | `8080` | `sbt run` |
| **Swift** | [`vapor/`](./vapor/README.md) | Vapor 4 (`SwiftPM`) | `8080` | `swift run App serve --hostname 0.0.0.0 --port 8080` |

---

## Forwarding Guest Ports to Host `127.0.0.1` & Inspecting `http://localhost:<port>` in `app-firefox`

Expose only explicit Guest HTTP ports to Host `127.0.0.1` on your webdev Sandbox, and opt in those exact ports on `app-firefox` via `vmLib.mixins.devPreviewPorts` so `http://localhost:3000` works natively inside compartmentalized Firefox (preserving browser `localhost` Secure Contexts & OAuth callbacks over kernel-authenticated `AF_VSOCK` without exposing general Host loopback services):

```nix
vms = {
  web = guests.webdev {
    network.forwardPorts = [
      { host = 3000; guest = 3000; }
      { host = 8000; guest = 8000; }
      { host = 8080; guest = 8080; }
    ];
  };
};

appVms = {
  firefox = guests.app-firefox [
    (vmLib.mixins.devPreviewPorts [ 3000 8000 8080 ])
  ];
};
```
