# guests/robotics/default.nix
/**
  Robotics simulation, kinematics, point-cloud perception, and DDS/Zenoh middleware Guest VM
  definition (`guests.robotics`: MuJoCo, Bullet/PyBullet, Eigen, PCL, OpenCV, URDF, PyMAVLink, Zenoh, `can-utils`).

  # Type

  ```nix
  { vmLib :: AttrSet, ... } -> VmFunctor
  ```
*/
{ vmLib, ... }:
vmLib.mkVm {
  base  = vmLib.mergeVmDicts vmLib.defaultVmDict vmLib.mixins.minimalGui;
  delta = vmLib.mixins.robotics // {
    name        = "robotics";
    description = "Robotics & Control Systems VM (MuJoCo, Bullet/PyBullet, Eigen, PCL, OpenCV, URDF, PyMAVLink, Zenoh)";
  };
}
