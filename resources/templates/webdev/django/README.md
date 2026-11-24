# Python — Django 5 Starter (`django`)

## Copy into Writable Workspace

```bash
cp -R --no-preserve=mode /usr/share/kikko/templates/webdev/django ~/workspace/my-django-app
cd ~/workspace/my-django-app
```

## Run Inside Guest VM (`languages.python = true`)

```bash
uv run python manage.py migrate
uv run python manage.py runserver 0.0.0.0:8000
# Listening on http://0.0.0.0:8000 (GET / and GET /healthz)
```
