# guests/ai/default.nix
/**
  AI, Computer Vision, Machine Learning, Neural Network, Reinforcement Learning, and Local LLM
  Guest VM definition (`guests.ai` / `guests.ml`: Ollama, `llama.cpp`, PyTorch, Torchvision,
  OpenCV, Scikit-Learn, Gymnasium, Transformers, Safetensors, ONNX Runtime, JupyterLab, TensorBoard).

  # Type

  ```nix
  { vmLib :: AttrSet, ... } -> VmFunctor
  ```
*/
{ vmLib, ... }:
vmLib.mkVm {
  base  = vmLib.mergeVmDicts vmLib.defaultVmDict vmLib.mixins.minimalGui;
  delta = vmLib.mixins.ai // {
    name          = "ai";
    description   = "AI, CV, ML, NN, RL & Local LLM VM (Ollama, llama.cpp, PyTorch, OpenCV, Gymnasium, ONNX, JupyterLab)";
    diskSizeGiB   = 128;
    maxRamPercent = 85;
  };
}
