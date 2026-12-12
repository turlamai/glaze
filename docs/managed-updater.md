# Experimental managed updater

Use `glaze/managed-update` for an application-owned, observable check and
download controller. This is an experimental narrow module, not part of the
stable or legacy facade. It delegates signed manifest authentication, package
format selection and artifact verification to `glaze/update`, and bounded
transport to Waybill. No second feed format or signing implementation.

```racket
(require glaze/update glaze/managed-update)

(define updater
  (make-managed-updater config manifest-url download-path
                        #:installer 'msi))
(managed-updater-start-check! updater)
(managed-updater-wait updater 40)
(managed-updater-state updater)
;; Once phase is "available":
(managed-updater-start-download! updater)
;; Poll state on the application's own schedule; never wait on a UI callback.
```

The constructor accepts an existing `updater-config`, HTTPS manifest URL,
and a caller-owned destination path (resolved once at construction). Optional
`#:component` selects exactly `'app`, `'cli`, or `'tool'`; the default is `'app`. Each artifact must declare its component in the signed manifest. `#:installer` selects the installed format without fallback; omit it only if
there is one matching installer. Ambiguous selection fails closed. Optional
`#:trusted-ca-file` supplies scoped CA trust for both operations. Keep the
configuration, pinned key and destination under trusted backend ownership.
Never accept these values directly from a web page or remote command.

Transfer limits are fixed per controller, validated at construction, and
forwarded to the existing transport without a second watchdog:

| Keyword | Default |
| --- | --- |
| `#:maximum-manifest-bytes` | 1 MiB |
| `#:connect-timeout-seconds` | 10 s (both operations) |
| `#:check-stall-timeout-seconds` | 10 s |
| `#:check-total-timeout-seconds` | 30 s |
| `#:download-stall-timeout-seconds` | 60 s |
| `#:download-total-timeout-seconds` | 1800 s |

All deadlines must be finite positive real numbers; the manifest size limit
must be an exact positive integer. Transfer deadlines do not interrupt
synchronous signature verification. The timeout of `managed-updater-wait`
only bounds the caller's wait and does not cancel the worker.

| Procedure | Contract |
| --- | --- |
| `managed-updater?` | Recognize a controller. |
| `managed-updater-start-check!` | Reserve an operation, clear any old candidate, start a worker; return void. |
| `managed-updater-start-download!` | Require a selected authenticated candidate, reserve an operation, start a worker; return void. |
| `managed-updater-state` | Immutable snapshot with symbol keys and JSON-compatible values. |
| `managed-updater-cancel!` | Return true when a request is posted to the active operation, false when idle. |
| `managed-updater-wait` | Wait for the operation active at entry; optional timeout in seconds, false for no timeout. Return true on termination, false on timeout. Not a success result. |

Only one operation may be active per controller; conflicting starts raise.
The caller must coordinate all other writers to the download destination.
The worker is owned by the starting thread's custodian. If externally
terminated, the controller reports an error when queried or waited on;
this does not prove filesystem cleanup after forced termination.

State keys: `phase`, `percent`, `availableVersion`, `downloadedPath`,
`error`. Phases are `idle`, `checking`, `available`, `up-to-date`,
`downloading`, `downloaded`, `cancelled`, and `error`. The version and path
are strings or false. Progress is cumulative, 0–99 until authenticated
publication succeeds; only then is it 100. Error is false or a reason string
from Waybill, `update-failed`, or `worker-terminated`. Raw exception text is
not exposed to the UI. The snapshot never conveys installation success.

Cancellation is a request, not a promise: successful artifact publication
wins over a late cancellation. An operation cancelled during checking cannot
publish a new candidate. A failed check clears the previous selection;
a failed/cancelled download can be retried with the selected candidate.
Applications should recheck the feed when freshness is required.

This first slice does **not** run installers, apply directory transactions,
restart a process, persist recovery state, rotate trust roots, or add a CLI. Those are separate acceptance
gates. Existing low-level `glaze/update` procedures remain available.
