# Ruby — Ruby on Rails 8 + SQLite3 + Hotwire Starter (`rails`)

A full-stack Ruby on Rails 8 starter with ActiveRecord + SQLite3, Propshaft,
Importmap, Hotwire (Turbo Streams + Stimulus), HTML views, `/healthz`, and Minitest coverage.

## Copy into Writable Workspace

```bash
cp -r /usr/share/kikko/templates/webdev/rails ~/workspace/my-rails-app
chmod -R u+w ~/workspace/my-rails-app
cd ~/workspace/my-rails-app
```

## Run Inside Guest VM (`languages.ruby = true`)

```bash
bundle install
bundle exec bin/rails db:prepare
bundle exec bin/rails test
bundle exec bin/rails server -b 0.0.0.0 -p 3000
# Listening on http://0.0.0.0:3000 (GET /, POST/DELETE /notes, GET /healthz)
```

## Optional Localhost Browser Preview

Expose port `3000` on your Rails Sandbox VM via `forwardPorts` and attach
`vmLib.mixins.devPreviewPorts [ 3000 ]` to `app-firefox` in `kikko.nix`
so `http://localhost:3000` works natively over kernel-authenticated `AF_VSOCK`
while keeping `app-firefox` network-isolated from Host loopback.
