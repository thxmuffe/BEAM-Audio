# Device consent

Consent is Device-local and shared across Sessions. Session admission and
privileges do not grant microphone, playback or Inspect access. UI commands
use the shared Device configuration and request/approval path.

Current owners are ba_device_config (choices and grants), ba_device_permission
(execution checks/tokens) and the resource-owning audio workers. Native code
executes media operations. A missing/stale permission view must not authorize work.

## Validation limits

Do not infer physical silence from an Erlang acknowledgement, or treat local
ETS/token checks as protection against arbitrary compromised code in the same VM.
Registry failure, pending asynchronous work and native cleanup need the
[OTP ownership review](OTP_OWNERSHIP.md). Hardware/crash-path claims require
matching-platform tests. Current startup restores configured grants; the older
claim that every permission-owner restart forces all grants OFF is not current.

The earlier audit of removed PCM helpers, GStreamer/LibWebRTC paths, native
ACK protocols and speculative isolation/ledger designs is
[archived](old-stuff/2026-12-07/CONSENT_ENFORCEMENT.md), not current coverage.
