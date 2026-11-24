# bcachefs

> Copy-on-write Linux filesystem management utility (`bcachefs-tools`).

- Show filesystem capacity, compression, and replica usage:

`bcachefs fs usage {{/}}`

- Inspect superblock geometry, block size, checksums, and features on a device:

`bcachefs show-super {{/dev/mapper/crypted-root}}`

- Create a new subvolume or read-only snapshot:

`bcachefs subvolume snapshot {{-r}} {{/var/lib/ai-vms/sandbox.alpha}} {{/.snapshots/sandbox.alpha-snap}}`

- Run an offline filesystem consistency check on an unmounted device:

`bcachefs fsck -y {{/dev/mapper/crypted-root}}`
