# kikko-app

> Launch compartmentalized desktop GUI applications (e.g. Firefox, LibreOffice) inside isolated App VMs over `waypipe` AF_VSOCK.

- Launch compartmentalized Firefox on the Host Wayland desktop:

`kikko-app firefox {{https://nixos.org}}`

- Open a document inside the compartmentalized LibreOffice App VM:

`kikko-app libreoffice {{path/to/document.odt}}`
