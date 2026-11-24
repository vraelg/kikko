# Go — Hugo Static Site Starter (`hugo`)

## Copy into Writable Workspace

```bash
cp -R --no-preserve=mode /usr/share/kikko/templates/webdev/hugo ~/workspace/my-hugo-site
cd ~/workspace/my-hugo-site
```

## Run Inside Guest VM (`domains.webdev = true`)

```bash
hugo server --bind 0.0.0.0 --port 1313
# Build static output into ./public:
hugo --minify
```
