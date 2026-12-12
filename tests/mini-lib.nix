# tests/mini-lib.nix
/**
  Self-contained pure-Nix subset of `nixpkgs.lib` used by `tests/eval.nix` when
  evaluating Kikko offline or inside sandboxes without a fetched `nixpkgs` tree.

  When `nixpkgs` is available, callers may pass `--arg lib '(import <nixpkgs/lib>)'`
  to `tests/eval.nix` to run the exact same assertions against upstream `nixpkgs.lib`.

  # Type

  ```nix
  AttrSet
  ```
*/
let
  asciiUpper = "ABCDEFGHIJKLMNOPQRSTUVWXYZ";
  asciiLower = "abcdefghijklmnopqrstuvwxyz";
  lowerMap = builtins.listToAttrs (
    builtins.genList (i: {
      name  = builtins.substring i 1 asciiUpper;
      value = builtins.substring i 1 asciiLower;
    }) 26
  );
  upperMap = builtins.listToAttrs (
    builtins.genList (i: {
      name  = builtins.substring i 1 asciiLower;
      value = builtins.substring i 1 asciiUpper;
    }) 26
  );

  regexSpecials = [ "\\" "[" "{" "(" ")" "^" "$" "?" "*" "+" "|" "." ];
in
rec {
  all = builtins.all;
  any = builtins.any;

  attrByPath = path: default: set:
    if path == [] then
      set
    else
      let
        head = builtins.head path;
        tail = builtins.tail path;
      in
      if builtins.isAttrs set && (set ? ${head}) then
        attrByPath tail default set.${head}
      else
        default;

  boolToString = b: if b then "true" else "false";

  concatMap = builtins.concatMap;
  concatMapAttrs = f: v:
    builtins.foldl' (acc: k: acc // (f k v.${k})) {} (builtins.attrNames v);
  concatStrings = builtins.concatStringsSep "";
  concatStringsSep = builtins.concatStringsSep;
  concatMapStringsSep = sep: fn: list:
    builtins.concatStringsSep sep (map fn list);
  concatMapStrings = fn: list:
    builtins.concatStringsSep "" (map fn list);

  escapeRegex = s:
    builtins.replaceStrings regexSpecials (map (c: "\\${c}") regexSpecials) s;

  escapeShellArg = arg:
    "'${builtins.replaceStrings [ "'" ] [ "'\\''" ] (toString arg)}'";

  escapeShellArgs = args:
    builtins.concatStringsSep " " (map escapeShellArg args);

  filter = builtins.filter;
  filterAttrs = pred: set:
    builtins.listToAttrs (
      builtins.concatMap (
        name:
          let v = set.${name}; in
          if pred name v then [ { inherit name; value = v; } ] else []
      ) (builtins.attrNames set)
    );

  findFirst = pred: default: list:
    let
      len = builtins.length list;
      go = i:
        if i >= len then default
        else
          let el = builtins.elemAt list i; in
          if pred el then el else go (i + 1);
    in
    go 0;

  flatten = x:
    if builtins.isList x then builtins.concatMap flatten x else [ x ];

  foldl' = builtins.foldl';

  genAttrs = names: f:
    builtins.listToAttrs (map (name: { inherit name; value = f name; }) names);

  getBin = p: p.bin or p.out or p;
  getDev = p: p.dev or p.out or p;
  getLib = p: p.lib or p.out or p;

  hasInfix = needle: hay:
    builtins.length (splitString needle hay) > 1;

  hasPrefix = pref: str:
    let
      lenP = builtins.stringLength pref;
      lenS = builtins.stringLength str;
    in
    lenS >= lenP && builtins.substring 0 lenP str == pref;

  hasSuffix = suf: str:
    let
      lenP = builtins.stringLength suf;
      lenS = builtins.stringLength str;
    in
    lenS >= lenP && builtins.substring (lenS - lenP) lenP str == suf;

  hiPrio = drv: drv;
  lowPrio = drv: drv;

  imap0 = f: list:
    builtins.genList (i: f i (builtins.elemAt list i)) (builtins.length list);

  isDerivation = x:
    builtins.isAttrs x && (x.type or null) == "derivation";

  isFunction = x:
    builtins.isFunction x || (builtins.isAttrs x && (x ? __functor));

  kernel = {
    yes      = { tristate = "y"; optional = false; };
    no       = { tristate = "n"; optional = false; };
    module   = { tristate = "m"; optional = false; };
    unset    = { tristate = null; optional = false; };
    freeform = v: { freeform = v; optional = false; };
    option   = x: x // { optional = true; };
  };

  last = list:
    let len = builtins.length list; in
    if len == 0 then throw "miniLib.last: empty list"
    else builtins.elemAt list (len - 1);

  makeBinPath = pkgsList:
    builtins.concatStringsSep ":" (
      map (p: "${toString p}/bin") (builtins.filter (x: x != null) pkgsList)
    );

  mapAttrs = builtins.mapAttrs;

  mapAttrsToList = f: set:
    map (name: f name set.${name}) (builtins.attrNames set);

  mkAfter      = content: { _type = "override"; priority = 1500; inherit content; };
  mkDefault    = content: { _type = "override"; priority = 1000; inherit content; };
  mkForce      = content: { _type = "override"; priority = 50;   inherit content; };
  mkVMOverride = content: { _type = "override"; priority = 10;   inherit content; };
  mkOverride   = priority: content: { _type = "override"; inherit priority content; };
  mkIf         = condition: content: { _type = "if"; inherit condition content; };
  mkMerge =
    let
      isIf       = v: builtins.isAttrs v && (v._type or null) == "if";
      isOverride = v: builtins.isAttrs v && (v._type or null) == "override";
      isPlainSet = v: builtins.isAttrs v && !(isDerivation v) && !(isIf v) && !(isOverride v);
      prioOf     = v: if isOverride v then (v.priority or 100) else 100;
      valOf      = v: if isOverride v then v.content else v;
      unwrapIfs  = xs:
        builtins.concatMap (
          x:
            if isIf x then
              (if x.condition then unwrapIfs [ x.content ] else [])
            else
              [ x ]
        ) xs;
      mergeValues = rawList:
        let
          items = unwrapIfs rawList;
        in
        if items == [] then {}
        else
          let
            minPrio = builtins.foldl' (acc: x: let p = prioOf x; in if p < acc then p else acc) 999999 items;
            winners = map valOf (builtins.filter (x: prioOf x == minPrio) items);
          in
          if builtins.all builtins.isList winners then
            builtins.concatLists winners
          else if builtins.all isPlainSet winners then
            let
              allKeys = unique (builtins.concatMap builtins.attrNames winners);
            in
            builtins.listToAttrs (
              map (
                k:
                  let
                    defs = builtins.concatMap (s: if s ? ${k} then [ s.${k} ] else []) winners;
                  in
                  { name = k; value = mergeValues defs; }
              ) allKeys
            )
          else
            last winners;
    in
    mergeValues;
  mkOption     = attrs: { _type = "option"; } // attrs;
  mkRenamedOptionModule = from: to: { _type = "renamed-option-module"; inherit from to; };

  mod = base: int: base - (int * (builtins.div base int));

  optional      = cond: elem:  if cond then [ elem ] else [];
  optionalAttrs = cond: as:    if cond then as else {};
  optionals     = cond: elems: if cond then elems else [];
  optionalString = cond: str:  if cond then str else "";

  recursiveUpdateUntil = pred: lhs: rhs:
    let
      f = attrPath:
        builtins.zipAttrsWith (
          n: values:
            if builtins.tail values == [] then
              builtins.head values
            else if pred (attrPath ++ [ n ]) (builtins.elemAt values 1) (builtins.head values) then
              builtins.head values
            else
              f (attrPath ++ [ n ]) values
        );
    in
    f [] [ rhs lhs ];

  recursiveUpdate = lhs: rhs:
    recursiveUpdateUntil (
      _path: l: r:
        !(builtins.isAttrs l && builtins.isAttrs r && !(isDerivation l) && !(isDerivation r))
    ) lhs rhs;

  removePrefix = pref: str:
    if hasPrefix pref str then
      builtins.substring (builtins.stringLength pref) (builtins.stringLength str) str
    else
      str;

  removeSuffix = suf: str:
    if hasSuffix suf str then
      builtins.substring 0 ((builtins.stringLength str) - (builtins.stringLength suf)) str
    else
      str;

  runTests = tests:
    builtins.concatMap (
      name:
        let t = tests.${name}; in
        if t.expr == t.expected then
          []
        else
          [ { inherit name; expected = t.expected; result = t.expr; } ]
    ) (builtins.attrNames tests);

  splitString = sep: s:
    if sep == "" then
      stringToCharacters (toString s)
    else
      builtins.filter builtins.isString (builtins.split (escapeRegex (toString sep)) (toString s));

  splitVersion = v:
    builtins.filter (p: p != "") (
      builtins.concatMap (p: if builtins.isList p then [] else [ p ]) (builtins.split "[.-]" v)
    );

  stringAfter = deps: text: { inherit deps text; };

  stringToCharacters = s:
    builtins.genList (i: builtins.substring i 1 s) (builtins.stringLength s);

  toIntBase10 = s:
    let
      stripped =
        let
          chars = stringToCharacters s;
          dropZeros = cs:
            if cs == [] then [ "0" ]
            else if builtins.head cs == "0" && builtins.tail cs != [] then dropZeros (builtins.tail cs)
            else cs;
        in
        builtins.concatStringsSep "" (dropZeros chars);
    in
    builtins.fromJSON stripped;

  toLower = s:
    builtins.concatStringsSep "" (
      map (c: lowerMap.${c} or c) (stringToCharacters s)
    );

  toUpper = s:
    builtins.concatStringsSep "" (
      map (c: upperMap.${c} or c) (stringToCharacters s)
    );

  types = {
    str     = { _type = "option-type"; name = "str";     check = builtins.isString; };
    int     = { _type = "option-type"; name = "int";     check = builtins.isInt; };
    bool    = { _type = "option-type"; name = "bool";    check = builtins.isBool; };
    package = { _type = "option-type"; name = "package"; check = isDerivation; };
    attrs   = { _type = "option-type"; name = "attrs";   check = builtins.isAttrs; };
    raw     = { _type = "option-type"; name = "raw";     check = _v: true; };
    nullOr  = elemType: {
      _type = "option-type";
      name  = "nullOr";
      inherit elemType;
      check = v: v == null || elemType.check v;
    };
    enum = values: {
      _type = "option-type";
      name  = "enum";
      inherit values;
      check = v: builtins.elem v values;
    };
    either = t1: t2: {
      _type = "option-type";
      name  = "either";
      check = v: t1.check v || t2.check v;
    };
    functionTo = elemType: {
      _type = "option-type";
      name  = "functionTo";
      inherit elemType;
      check = builtins.isFunction;
    };
    listOf  = elemType: {
      _type = "option-type";
      name  = "listOf";
      inherit elemType;
      check = v: builtins.isList v && builtins.all elemType.check v;
    };
    attrsOf = elemType: {
      _type = "option-type";
      name  = "attrsOf";
      inherit elemType;
      check = v: builtins.isAttrs v && builtins.all (k: elemType.check v.${k}) (builtins.attrNames v);
    };
    lazyAttrsOf = elemType: {
      _type = "option-type";
      name  = "lazyAttrsOf";
      inherit elemType;
      check = v: builtins.isAttrs v && builtins.all (k: elemType.check v.${k}) (builtins.attrNames v);
    };
    submodule = modSpec:
      let
        spec    = if builtins.isFunction modSpec then modSpec { inherit types; } else modSpec;
        subOpts = spec.options or {};
        hasFreeform = spec ? freeformType;
      in
      {
        _type = "option-type";
        name  = "submodule";
        options = subOpts;
        check = v:
          builtins.isAttrs v
          && (hasFreeform || builtins.all (k: subOpts ? ${k}) (builtins.attrNames v))
          && builtins.all (k:
            if !(v ? ${k}) then true
            else subOpts.${k}.type.check v.${k}
          ) (builtins.attrNames subOpts);
      };
  };

  unique = list:
    builtins.foldl' (
      acc: x: if builtins.elem x acc then acc else acc ++ [ x ]
    ) [] list;

  versionAtLeast = a: b:
    builtins.compareVersions a b >= 0;
}
