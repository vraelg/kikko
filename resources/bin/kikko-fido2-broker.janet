#!/usr/bin/env janet
# resources/bin/kikko-fido2-broker.janet
# =============================================================================
# Kikko Host CTAPHID / FIDO2 Security-Key Broker (`fido2.enable = true`)
# =============================================================================
# Compiled at Nix build time with `resources/c/kikko-fido2-broker-main.c` and
# static `musl` `libjanet.a` into a single self-contained static-PIE `musl`
# binary (`kikko-fido2-broker`):
#   - Authenticates peer Guest `AF_VSOCK` `svm_cid` (`KIKKO_EXPECTED_CID`).
#   - Opens strictly `/dev/hidraw*` nodes whose HID report descriptor contains
#     the FIDO Alliance usage page (`\x06\xd0\xf1\x09\x01`).
#   - Isolates per-session CTAPHID Channel IDs (`owned-cids` + `CTAPHID_INIT`
#     nonce binding) so shared `/dev/hidraw*` broadcast frames from the Host or
#     sibling VMs are never leaked or spoofed across realms.
#   - Blocks `authenticatorReset` (`0x07`), `CredentialManagement` (`0x0A`),
#     `BioEnrollment` (`0x09`), `AuthenticatorConfig` (`0x0D`), and vendor cmds.
#   - Prompts on Host Hyprland via monochrome `fuzzel --dmenu` before every
#     `MakeCredential`, `GetAssertion`, `ClientPIN`, and `U2F` ceremony.
# =============================================================================

(def- ctaphid-packet-len 64)
(def- ctaphid-broadcast-cid "\xff\xff\xff\xff")
(def- ctaphid-ping 0x01)
(def- ctaphid-msg 0x03)
(def- ctaphid-lock 0x04)
(def- ctaphid-init 0x06)
(def- ctaphid-wink 0x08)
(def- ctaphid-cbor 0x10)
(def- ctaphid-cancel 0x11)
(def- ctaphid-error 0x3F)
(def- ctaphid-err-invalid-cmd 0x01)
(def- ctaphid-err-invalid-len 0x03)
(def- ctaphid-err-invalid-channel 0x0B)
(def- ctaphid-err-other 0x7F)
(def- ctap2-err-op-denied 0x2D)

(def- allowed-ctaphid-cmds
  {ctaphid-ping true
   ctaphid-msg true
   ctaphid-lock true
   ctaphid-init true
   ctaphid-wink true
   ctaphid-cbor true
   ctaphid-cancel true})

(def- pin-grace-ceremonies
  {"ClientPIN" true
   "MakeCredential (Register Passkey)" true
   "GetAssertion (Sign In with Passkey)" true})

(def- fido-usage-sig "\x06\xd0\xf1\x09\x01")

(defn- pad-pkt64
  [prefix]
  (def b (buffer/new-filled ctaphid-packet-len 0))
  (buffer/blit b prefix 0 0 (min (length prefix) ctaphid-packet-len))
  (string b))

(defn build-ctaphid-error
  [cid4 err-code]
  (def hdr (buffer/new 8))
  (buffer/blit hdr cid4 0 0 4)
  (buffer/push-byte hdr (bor 0x80 ctaphid-error) 0x00 0x01 err-code)
  (pad-pkt64 hdr))

(defn build-ctaphid-cbor-status
  [cid4 status-code]
  (def hdr (buffer/new 8))
  (buffer/blit hdr cid4 0 0 4)
  (buffer/push-byte hdr (bor 0x80 ctaphid-cbor) 0x00 0x01 status-code)
  (pad-pkt64 hdr))

(defn classify-ctaphid-packet
  [pkt64]
  (if (or (nil? pkt64) (not= (length pkt64) ctaphid-packet-len))
    [:invalid nil]
    (do
      (def b4 (get pkt64 4))
      (if (= (band b4 0x80) 0)
        [:cont nil]
        (do
          (def cmd (band b4 0x7F))
          (cond
            (not (get allowed-ctaphid-cmds cmd))
            [:deny-cmd cmd]

            (= cmd ctaphid-msg)
            [:ceremony "U2F / FIDO1 Authenticate-Register"]

            (= cmd ctaphid-cbor)
            (let [bcnt (bor (blshift (get pkt64 5) 8) (get pkt64 6))]
              (if (< bcnt 1)
                [:deny-cbor 0x00]
                (let [cbor-cmd (get pkt64 7)]
                  (case cbor-cmd
                    0x01 [:ceremony "MakeCredential (Register Passkey)"]
                    0x02 [:ceremony "GetAssertion (Sign In with Passkey)"]
                    0x04 [:allow "GetInfo"]
                    0x06 [:ceremony "ClientPIN"]
                    0x08 [:ceremony "GetNextAssertion"]
                    0x0B [:allow "Selection"]
                    # Block authenticatorReset (0x07), BioEnrollment (0x09),
                    # CredentialManagement (0x0A), LargeBlobs (0x0C),
                    # AuthenticatorConfig (0x0D), and vendor CBOR (0x40..0xFF)
                    [:deny-cbor cbor-cmd]))))

            [:allow (string/format "CTAPHID 0x%02X" cmd)]))))))

(defn guest-tx-cid-allowed?
  "Enforce per-session CTAPHID Channel ID capability ownership on Guest -> Host frames."
  [owned-cids active-tx-cid pkt64]
  (if (or (nil? pkt64) (not= (length pkt64) ctaphid-packet-len))
    false
    (let [cid4 (string/slice pkt64 0 4)
          b4 (get pkt64 4)]
      (if (= (band b4 0x80) 0)
        # Continuation frame must match an active, owned transaction CID
        (truthy? (and active-tx-cid (= cid4 active-tx-cid) (get owned-cids cid4)))
        (let [cmd (band b4 0x7F)]
          (if (= cid4 ctaphid-broadcast-cid)
            (= cmd ctaphid-init)
            (truthy? (get owned-cids cid4))))))))

(defn record-guest-init-nonce
  "If `pkt64` is a valid `CTAPHID_INIT` request, record its 8-byte nonce in `pending-nonces`."
  [pending-nonces pkt64]
  (def b4 (get pkt64 4))
  (def bcnt (bor (blshift (get pkt64 5) 8) (get pkt64 6)))
  (if (and (not= (band b4 0x80) 0)
           (= (band b4 0x7F) ctaphid-init)
           (>= bcnt 8))
    (let [nonce (string/slice pkt64 7 15)]
      (put pending-nonces nonce true)
      true)
    false))

(defn filter-hid-rx-packet
  "Filter `/dev/hidraw*` broadcast input reports down strictly to this VM's owned CIDs."
  [owned-cids pending-nonces hpkt64]
  (if (or (nil? hpkt64) (not= (length hpkt64) ctaphid-packet-len))
    false
    (let [rcid (string/slice hpkt64 0 4)]
      (if (= rcid ctaphid-broadcast-cid)
        (let [b4 (get hpkt64 4)
              bcnt (bor (blshift (get hpkt64 5) 8) (get hpkt64 6))]
          (if (and (= b4 (bor 0x80 ctaphid-init)) (>= bcnt 17))
            (let [rnonce (string/slice hpkt64 7 15)
                  alloc-cid (string/slice hpkt64 15 19)]
              (if (get pending-nonces rnonce)
                (do
                  (put pending-nonces rnonce nil)
                  (when (not= alloc-cid ctaphid-broadcast-cid)
                    (put owned-cids alloc-cid true))
                  true)
                false))
            false))
        (truthy? (get owned-cids rcid))))))

(defn has-fido-usage-page?
  [rd-bytes]
  (and (not (nil? rd-bytes))
       (truthy? (string/find fido-usage-sig rd-bytes))))

(def- hidraw-name-peg
  (peg/compile '(* "hidraw" (some :d) -1)))

(defn- hidraw-index
  [name]
  (or (scan-number (string/slice name 6)) 999999))

(defn find-all-host-fido-hidraws
  [&opt sys-root]
  (default sys-root (or (os/getenv "KIKKO_SYS_HIDRAW_DIR") "/sys/class/hidraw"))
  (def override-dev (os/getenv "KIKKO_FIDO2_HIDRAW"))
  (if (and override-dev (not= override-dev "") (os/stat override-dev))
    @[override-dev]
    (do
      (def raw-entries (try (os/dir sys-root) ([_] @[])))
      (def entries
        (sorted-by hidraw-index
                   (filter |(truthy? (peg/match hidraw-name-peg $)) raw-entries)))
      (def matches @[])
      (each name entries
        (def rd-path (string sys-root "/" name "/device/report_descriptor"))
        (def dev-path (string "/dev/" name))
        (def rd-bytes (try (slurp rd-path) ([_] nil)))
        (when (and rd-bytes (has-fido-usage-page? rd-bytes) (os/stat dev-path))
          (array/push matches dev-path)))
      matches)))

(defn find-host-fido-hidraw
  [&opt sys-root]
  (first (find-all-host-fido-hidraws sys-root)))

(defn verify-peer-vsock-cid
  "Verify peer CID: kernel `getpeername` `svm_cid` is authoritative whenever present."
  [expected kernel-cid verified-env]
  (if (or (nil? expected) (= expected ""))
    true
    (let [want (scan-number expected)]
      (if (or (nil? want) (not (int? want)) (< want 0))
        false
        (if (not (nil? kernel-cid))
          (= kernel-cid want)
          (if (and verified-env (not= verified-env ""))
            (= (scan-number verified-env) want)
            false))))))

(defn- sanitize-label
  [s]
  (def raw (or s "vm"))
  (def buf @"")
  (each b raw
    (when (and (< (length buf) 64)
               (or (and (>= b (chr "A")) (<= b (chr "Z")))
                   (and (>= b (chr "a")) (<= b (chr "z")))
                   (and (>= b (chr "0")) (<= b (chr "9")))
                   (= b (chr "."))
                   (= b (chr "_"))
                   (= b (chr "-"))))
      (buffer/push-byte buf b)))
  (if (= (length buf) 0) "vm" (string buf)))

(defn- prompt-ceremony-approval
  [sys vm-label ceremony-desc]
  (when (= (or (os/getenv "KIKKO_FIDO2_CONFIRM") "1") "0")
    (break true))
  (when (= (or (os/getenv "WAYLAND_DISPLAY") "") "")
    (break false))
  (def run-ui (get sys :run-ui-cmd))
  (when (nil? run-ui)
    (break false))
  (def fuzzel-bin (or (os/getenv "KIKKO_FUZZEL_BIN") "fuzzel"))
  (def notify-bin (or (os/getenv "KIKKO_NOTIFY_BIN") "notify-send"))
  (def menu
    (string "Allow FIDO2 Touch  │ [" vm-label "] " ceremony-desc "\n"
            "Deny Request       │ Block security-key access from " vm-label "\n"))
  (def out
    (run-ui [fuzzel-bin "--dmenu" "--width=78" "--lines=2"
             (string "--prompt=FIDO2 [" vm-label "] // ")]
            menu))
  (def choice (string/trim (or out "")))
  (if (string/has-prefix? "Allow FIDO2 Touch" choice)
    (do
      (run-ui [notify-bin
               (string "FIDO2 Ceremony Approved [" vm-label "]")
               (string ceremony-desc " — touch your hardware security key if blinking")]
              nil)
      true)
    false))

(defn- run-self-test
  [require-sys?]
  (def fido-rd "\x06\xd0\xf1\x09\x01\xa1\x01")
  (def kbd-rd "\x05\x01\x09\x06\xa1\x01")
  (assert (has-fido-usage-page? fido-rd) "failed FIDO usage detection")
  (assert (not (has-fido-usage-page? kbd-rd)) "falsely matched keyboard HID")

  # Verify hidraw name PEG + numeric ordering directly (catches PEG syntax regressions)
  (assert (truthy? (peg/match hidraw-name-peg "hidraw0")) "hidraw0 must match PEG")
  (assert (truthy? (peg/match hidraw-name-peg "hidraw12")) "hidraw12 must match PEG")
  (assert (not (peg/match hidraw-name-peg "hidraw")) "bare hidraw must not match PEG")
  (assert (not (peg/match hidraw-name-peg "hidraw1x")) "trailing junk must not match PEG")
  (assert (deep= (sorted-by hidraw-index @["hidraw10" "hidraw2" "hidraw1"])
                 @["hidraw1" "hidraw2" "hidraw10"])
          "hidraw numeric sort mismatch")

  (assert (verify-peer-vsock-cid nil nil nil) "empty expected CID must pass")
  (assert (verify-peer-vsock-cid "205" 205 nil) "matching kernel CID rejected")
  (assert (not (verify-peer-vsock-cid "205" 4 nil)) "mismatched kernel CID accepted")
  (assert (not (verify-peer-vsock-cid "205" 4 "205")) "kernel CID overridden by env")
  (assert (verify-peer-vsock-cid "205" nil "205") "verified env fallback failed")
  (assert (not (verify-peer-vsock-cid "205" nil nil)) "missing peer CID accepted")

  (def init-pkt (pad-pkt64 "\xff\xff\xff\xff\x86\x00\x08\xaa\xbb\xcc\xdd\x11\x22\x33\x44"))
  (def info-pkt (pad-pkt64 "\x12\x34\x56\x78\x90\x00\x01\x04"))
  (def assert-pkt (pad-pkt64 "\x12\x34\x56\x78\x90\x00\x01\x02"))
  (def pin-pkt (pad-pkt64 "\x12\x34\x56\x78\x90\x00\x01\x06"))
  (def reset-pkt (pad-pkt64 "\x12\x34\x56\x78\x90\x00\x01\x07"))
  (def credmgmt-pkt (pad-pkt64 "\x12\x34\x56\x78\x90\x00\x01\x0a"))
  (def vendor-cbor-pkt (pad-pkt64 "\x12\x34\x56\x78\x90\x00\x01\x40"))
  (def vendor-pkt (pad-pkt64 "\x12\x34\x56\x78\xc0\x00\x00"))
  (def cont-pkt (pad-pkt64 "\x12\x34\x56\x78\x00"))

  (assert (= (first (classify-ctaphid-packet init-pkt)) :allow) "INIT must allow")
  (assert (= (first (classify-ctaphid-packet info-pkt)) :allow) "GetInfo must allow")
  (let [[k lbl] (classify-ctaphid-packet assert-pkt)]
    (assert (and (= k :ceremony) (string/find "GetAssertion" lbl)) "GetAssertion ceremony mismatch"))
  (let [[k lbl] (classify-ctaphid-packet pin-pkt)]
    (assert (and (= k :ceremony) (= lbl "ClientPIN")) "ClientPIN ceremony mismatch"))
  (assert (= (first (classify-ctaphid-packet reset-pkt)) :deny-cbor) "authenticatorReset must deny")
  (assert (= (first (classify-ctaphid-packet credmgmt-pkt)) :deny-cbor) "CredentialManagement must deny")
  (assert (= (first (classify-ctaphid-packet vendor-cbor-pkt)) :deny-cbor) "vendor CBOR must deny")
  (assert (= (first (classify-ctaphid-packet vendor-pkt)) :deny-cmd) "vendor cmd must deny")
  (assert (= (first (classify-ctaphid-packet cont-pkt)) :cont) "continuation packet mismatch")

  # Verify cross-realm CTAPHID Channel ID isolation
  (def owned @{})
  (def nonces @{})
  (assert (guest-tx-cid-allowed? owned nil init-pkt) "broadcast INIT must be allowed")
  (assert (not (guest-tx-cid-allowed? owned nil info-pkt)) "unallocated CID must be blocked")
  (assert (not (guest-tx-cid-allowed? owned nil cont-pkt)) "unowned continuation must be blocked")
  (assert (record-guest-init-nonce nonces init-pkt) "failed to record INIT nonce")
  # Foreign Host/VM INIT response with different nonce must be dropped
  (def foreign-init-resp
    (pad-pkt64 "\xff\xff\xff\xff\x86\x00\x11\x99\x99\x99\x99\x99\x99\x99\x99\xca\xfe\xba\xbe\x02"))
  (assert (not (filter-hid-rx-packet owned nonces foreign-init-resp)) "leaked foreign INIT response")
  (assert (not (get owned "\xca\xfe\xba\xbe")) "foreign CID polluted owned-cids")
  # Matching INIT response registers CID `\x12\x34\x56\x78`
  (def our-init-resp
    (pad-pkt64 "\xff\xff\xff\xff\x86\x00\x11\xaa\xbb\xcc\xdd\x11\x22\x33\x44\x12\x34\x56\x78\x02"))
  (assert (filter-hid-rx-packet owned nonces our-init-resp) "dropped matching INIT response")
  (assert (guest-tx-cid-allowed? owned "\x12\x34\x56\x78" info-pkt) "allocated CID rejected")
  (assert (guest-tx-cid-allowed? owned "\x12\x34\x56\x78" cont-pkt) "owned active continuation rejected")
  (assert (not (filter-hid-rx-packet owned nonces (pad-pkt64 "\xca\xfe\xba\xbe\x90\x00\x01\x00")))
          "leaked foreign CID response frame")
  (assert (filter-hid-rx-packet owned nonces (pad-pkt64 "\x12\x34\x56\x78\x90\x00\x01\x00"))
          "dropped owned CID response frame")

  (def err-frame (build-ctaphid-error "\xde\xad\xbe\xef" ctaphid-err-invalid-cmd))
  (assert (and (= (length err-frame) 64)
               (= (get err-frame 4) 0xBF)
               (= (get err-frame 7) ctaphid-err-invalid-cmd))
          "error frame encoding mismatch")

  (def sys (dyn :kikko-sys))
  (when require-sys?
    (assert (not (nil? sys)) "compiled kikko-fido2-broker missing :kikko-sys in fiber env"))
  (when sys
    (assert (cfunction? (get sys :peer-vsock-cid)) "missing C :peer-vsock-cid")
    (assert (cfunction? (get sys :poll-ctaphid)) "missing C :poll-ctaphid")
    (assert (cfunction? (get sys :read-hid-pkt)) "missing C :read-hid-pkt")
    (assert (cfunction? (get sys :write-hid-pkt)) "missing C :write-hid-pkt")
    (assert (cfunction? (get sys :run-ui-cmd)) "missing C :run-ui-cmd")
    (assert ((get sys :self-test-io)) "C HID packet framing round-trip failed")
    (when (os/stat "/bin/sh")
      (def ui-echo ((get sys :run-ui-cmd) ["/bin/sh" "-c" "cat"] "ALLOW_FIDO_OK\n"))
      (assert (= ui-echo "ALLOW_FIDO_OK\n") "C :run-ui-cmd pipe isolation round-trip failed")))

  (print "kikko-fido2-broker self-test ok")
  0)

(defn- run-broker
  []
  (def sys (dyn :kikko-sys))
  (when (nil? sys)
    (eprint "kikko-fido2-broker: must run via compiled static kikko-fido2-broker binary")
    (break 2))

  (def peer-cid ((get sys :peer-vsock-cid)))
  (when (not (verify-peer-vsock-cid
               (os/getenv "KIKKO_EXPECTED_CID")
               peer-cid
               (os/getenv "KIKKO_VERIFIED_PEER_CID")))
    (eprint "kikko-fido2-broker: rejected unauthorized AF_VSOCK peer CID")
    (break 1))

  (def vm-label (sanitize-label (os/getenv "KIKKO_VM_LABEL")))
  (def owned-cids @{})
  (def pending-nonces @{})
  (var hid-fd nil)
  (var active-tx-cid nil)
  (var pin-followup-until 0)
  (var pin-grace-remaining 0)

  (defn close-hid []
    (when hid-fd
      ((get sys :fd-close) hid-fd)
      (set hid-fd nil)))

  (defn ensure-hid []
    (if hid-fd
      true
      (if-let [dev (find-host-fido-hidraw)]
        (do
          (set hid-fd ((get sys :hidraw-open) dev))
          (not (nil? hid-fd)))
        false)))

  (defer (close-hid)
    (while true
      (def ev ((get sys :poll-ctaphid) (or hid-fd -1) 2000))

      (when (get ev :stdin)
        (def pkt ((get sys :read-stdin-pkt)))
        (when (or (= pkt :eof) (= pkt :short))
          (break))

        (def cid4 (string/slice pkt 0 4))
        (def [kind detail] (classify-ctaphid-packet pkt))

        (if (not (guest-tx-cid-allowed? owned-cids active-tx-cid pkt))
          (when (not= kind :cont)
            (set active-tx-cid nil)
            (when (not ((get sys :write-stdout) (build-ctaphid-error cid4 ctaphid-err-invalid-channel)))
              (break)))
          (case kind
            :deny-cmd
            (do
              (set active-tx-cid nil)
              (when (not ((get sys :write-stdout) (build-ctaphid-error cid4 ctaphid-err-invalid-cmd)))
                (break)))

            :deny-cbor
            (do
              (set active-tx-cid nil)
              (when (not ((get sys :write-stdout) (build-ctaphid-cbor-status cid4 ctap2-err-op-denied)))
                (break)))

            :ceremony
            (do
              (def now-before (os/clock :monotonic))
              (var approved false)
              (if (and (get pin-grace-ceremonies detail)
                       (<= now-before pin-followup-until)
                       (> pin-grace-remaining 0))
                (do
                  (if (= detail "ClientPIN")
                    (-- pin-grace-remaining)
                    (do
                      (set pin-followup-until 0)
                      (set pin-grace-remaining 0)))
                  (set approved true))
                (when (prompt-ceremony-approval sys vm-label detail)
                  (set approved true)
                  (def now-after (os/clock :monotonic))
                  (if (= detail "ClientPIN")
                    (do
                      (set pin-followup-until (+ now-after 10.0))
                      (set pin-grace-remaining 3))
                    (do
                      (set pin-followup-until 0)
                      (set pin-grace-remaining 0)))))

              (if (not approved)
                (do
                  (set active-tx-cid nil)
                  (def deny-pkt
                    (if (= (band (get pkt 4) 0x7F) ctaphid-cbor)
                      (build-ctaphid-cbor-status cid4 ctap2-err-op-denied)
                      (build-ctaphid-error cid4 ctaphid-err-other)))
                  (when (not ((get sys :write-stdout) deny-pkt))
                    (break)))
                (do
                  (set active-tx-cid cid4)
                  (if (or (not (ensure-hid)) (not ((get sys :write-hid-pkt) hid-fd pkt)))
                    (do
                      (set active-tx-cid nil)
                      (close-hid)
                      (when (not ((get sys :write-stdout) (build-ctaphid-error cid4 ctaphid-err-other)))
                        (break)))))))

            :allow
            (do
              (def is-init (= (band (get pkt 4) 0x7F) ctaphid-init))
              (if (and is-init (not (record-guest-init-nonce pending-nonces pkt)))
                (do
                  (set active-tx-cid nil)
                  (when (not ((get sys :write-stdout) (build-ctaphid-error cid4 ctaphid-err-invalid-len)))
                    (break)))
                (do
                  (set active-tx-cid (if (= cid4 ctaphid-broadcast-cid) nil cid4))
                  (if (or (not (ensure-hid)) (not ((get sys :write-hid-pkt) hid-fd pkt)))
                    (do
                      (set active-tx-cid nil)
                      (close-hid)
                      (when (not ((get sys :write-stdout) (build-ctaphid-error cid4 ctaphid-err-other)))
                        (break)))))))

            :cont
            (when (or (nil? hid-fd) (not ((get sys :write-hid-pkt) hid-fd pkt)))
              (set active-tx-cid nil)
              (close-hid)))))

      (when (and hid-fd (or (get ev :hid) (get ev :hid-err)))
        (var stdout-closed false)
        (while hid-fd
          (def hpkt ((get sys :read-hid-pkt) hid-fd))
          (cond
            (= hpkt :again) (break)
            (= hpkt :err) (do (close-hid) (break))
            (when (filter-hid-rx-packet owned-cids pending-nonces hpkt)
              (when (not ((get sys :write-stdout) hpkt))
                (set stdout-closed true)
                (break)))))
        (when (and hid-fd (get ev :hid-err))
          (close-hid))
        (when stdout-closed
          (break)))

      (when (and (get ev :stdin-hup) (not (get ev :stdin)))
        (break))))
  0)

(defn main
  [& args]
  (def arg1 (get args 1))
  (def require-sys? (truthy? (find |(= $ "--require-sys") args)))
  (def rc
    (if (= arg1 "--self-test")
      (run-self-test require-sys?)
      (run-broker)))
  (when (and (nil? (dyn :kikko-sys)) (not= rc 0))
    (os/exit rc))
  rc)
