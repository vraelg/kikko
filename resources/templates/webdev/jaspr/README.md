# Dart — Jaspr Web Starter (`jaspr`)

## Copy into Writable Workspace

```bash
cp -R --no-preserve=mode /usr/share/kikko/templates/webdev/jaspr ~/workspace/my-jaspr-app
cd ~/workspace/my-jaspr-app
```

## Run Inside Guest VM (`languages.dart = true`)

```bash
dart pub get
dart run lib/main.dart
# Or with jaspr_cli: dart pub global activate jaspr_cli && jaspr serve
```
