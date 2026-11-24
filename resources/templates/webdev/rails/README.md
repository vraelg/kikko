# Ruby — Ruby on Rails 8 Starter (`rails`)

## Copy into Writable Workspace

```bash
cp -R --no-preserve=mode /usr/share/kikko/templates/webdev/rails ~/workspace/my-rails-app
cd ~/workspace/my-rails-app
```

## Run Inside Guest VM (`languages.ruby = true`)

```bash
bundle install
bundle exec puma -b tcp://0.0.0.0:3000 config.ru
# Listening on http://0.0.0.0:3000 (GET / and GET /healthz)
```
