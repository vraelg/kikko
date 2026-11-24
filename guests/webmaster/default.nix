# guests/webmaster/default.nix
/**
  Webmaster synthetic uptime/TLS/DNS monitoring, reverse-proxy, and SMTP email alerting Guest VM
  definition (`guests.webmaster`: Prometheus + Blackbox Exporter + Alertmanager, Gatus, Uptime Kuma,
  `msmtp`, `swaks`, Mailpit, Caddy, Nginx, `step-cli`, Certbot, GoAccess, Lychee, `hey`, `siege`).

  # Type

  ```nix
  { vmLib :: AttrSet, ... } -> VmFunctor
  ```
*/
{ vmLib, ... }:
vmLib.mkVm {
  base  = vmLib.mergeVmDicts vmLib.defaultVmDict vmLib.mixins.minimal;
  delta = vmLib.mixins.webmaster // {
    name        = "webmaster";
    description = "Webmaster Monitoring & Alerting VM (Prometheus/Blackbox/Alertmanager, Gatus, Uptime Kuma, msmtp/Mailpit, Caddy)";
  };
}
