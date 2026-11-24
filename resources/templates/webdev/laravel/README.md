# PHP — Laravel 12 Web Starter (`laravel`)

## Copy into Writable Workspace

```bash
cp -R --no-preserve=mode /usr/share/kikko/templates/webdev/laravel ~/workspace/my-laravel-app
cd ~/workspace/my-laravel-app
```

## Run Inside Guest VM (`languages.php = true`)

```bash
composer install
php artisan serve --host=0.0.0.0 --port=8000
# Listening on http://0.0.0.0:8000 (GET / and GET /healthz)
```
