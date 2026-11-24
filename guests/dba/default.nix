# guests/dba/default.nix
/**
  Database Administration Guest VM definition (`guests.dba`: PostgreSQL, MariaDB, SQLite,
  Valkey/Redis, DuckDB, ClickHouse, `pgcli`, `mycli`, `litecli`, `usql`, `lazysql`, `harlequin`, `sqlfluff`, `dbmate`, `atlas`).

  # Type

  ```nix
  { vmLib :: AttrSet, ... } -> VmFunctor
  ```
*/
{ vmLib, ... }:
vmLib.mkVm {
  base  = vmLib.mergeVmDicts vmLib.defaultVmDict vmLib.mixins.minimal;
  delta = vmLib.mixins.dba // {
    name        = "dba";
    description = "Database Administration VM (PostgreSQL, MariaDB, Valkey, DuckDB, ClickHouse, usql, lazysql, dbmate)";
  };
}
