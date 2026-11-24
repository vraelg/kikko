# cryptsetup

> Manage LUKS1 and LUKS2 encrypted disk volumes.

- Open an encrypted LUKS volume and map it to `/dev/mapper/<name>`:

`cryptsetup open {{/dev/disk/by-partlabel/disk-main-luks_root}} {{crypted-root}}`

- Inspect LUKS header, sector size, payload offset, and keyslots (never prints master key):

`cryptsetup luksDump {{/dev/disk/by-partlabel/disk-main-luks_root}}`

- Close an active LUKS mapping:

`cryptsetup close {{crypted-root}}`
