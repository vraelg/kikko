# guests/qa/default.nix
/**
  QA, end-to-end browser, API, load, property-based, and vulnerability testing Guest VM
  definition (`guests.qa`: Playwright, k6, Vegeta, Locust, Hurl, Hypothesis, Bats, Hyperfine, Trivy).

  # Type

  ```nix
  { vmLib :: AttrSet, ... } -> VmFunctor
  ```
*/
{ vmLib, ... }:
vmLib.mkVm {
  base  = vmLib.mergeVmDicts vmLib.defaultVmDict vmLib.mixins.minimalGui;
  delta = vmLib.mixins.qa // {
    name        = "qa";
    description = "QA, Load, API & Vulnerability Testing VM (Playwright, k6, Vegeta, Locust, Hurl, Bats, Trivy)";
  };
}
