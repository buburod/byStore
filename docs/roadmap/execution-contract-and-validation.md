[Roadmap index](../ROADMAP.md) · [Previous](tasks-314-351.md) · [Execution batches](execution.md#recommended-implementation-batches)

## Future Codex execution contract

A scoped implementation request names exact BST task IDs. Follow this repeatable sequence:

1. Read the complete canonical task and its prerequisites, acceptance criteria, current status and validation gates.
2. Read its architecture/structure/decision contracts and verify exact named implementation outputs.
3. Recheck branch, HEAD, references, staged and unstaged changes, non-ignored untracked files, linked worktrees and
   pins. Before the first production or governance edit, create an external recovery snapshot with
   `scripts/recovery_snapshot.py create`, independently run `verify`, then run `verify-current` against the active
   repository immediately before accepting the baseline. Require artifact verification, the isolated recovery
   rehearsal performed by `create`, and current-state verification to pass. Avoid concurrent writers throughout this
   protected baseline-acceptance interval. Stop if relevant state is excluded, unsupported, incomplete or stale. Then
   implement only the task's concrete paths and behavior. Establish fixtures/oracles before specialized adaptation
   and repair unsafe paths before real use.
4. Run authorized applicable checks. Record exact inputs, commands, results, environment and concise acceptance
   evidence in the task's `implementation_and_validation_evidence` section under a stable evidence ID. Keep raw logs
   outside Git as external artifacts with relative paths and SHA-256 values; resolve their local parent through
   `BYSTORE_EVIDENCE_ROOT` rather than recording a workstation path.
5. When a task records external artifacts, set the root named by its evidence record and run
   `python3 scripts/check_task_index.py --check-external-evidence`. A changed or missing artifact invalidates the
   linked receipt and reopens only its claimed obligations; include the same flag when applying `--write` to
   materialize the recalculated state.
6. Update only the structured lifecycle receipt in `plan-governance.json`, pointing to the canonical task anchor and
   matching evidence ID. Before accepting closure, compare changed source and build inputs with previously delivered
   outputs and their receipts. Revalidate only receipts whose bound inputs changed, register current evidence for
   legitimate invalidations, and recalculate named-output availability and dependent implementation inputs. Inspect
   the first canonical READY task and report any unavailable provider/output with its exact cause. A passing checker
   or a completed task does not by itself establish downstream readiness; this check does not require unrelated tasks
   or future qualification gates to pass. Regenerate the task index/roadmap views, then run the integrity and regression
   checks.
7. Inspect the full diff and `git diff --check`. Never derive DONE from code delivery or a prose PASS claim alone.

### Lifecycle continuity across interventions

Before implementation, retain the immediate lifecycle baseline and identify the last independently accepted roadmap
checkpoint before the intervention. Verify each checkpoint's source and receipt identities with the canonical
lifecycle evaluator. A baseline containing earlier regressions cannot replace the accepted checkpoint. Compare the
complete final lifecycle against both baselines, including selected receipt generations, named-output availability,
qualification dependencies and materialized states.

For every previously passing obligation that no longer passes, record the first observed invalidation, changed
source or upstream receipt, affected dependent obligations and the disposition. Revalidate in dependency order and
publish a new receipt only for the exact validation actually executed. Record unavailable mandatory environments and
retain the corresponding blocked state. Supplementary runs cannot satisfy a pinned gate. Recheck the complete
comparison after regeneration and preserve historical receipts and legitimate external blockers.

### Authorized toolchain transitions

The active Apple toolchain is defined only by `scripts/tools.py`. The BST-IDN-0002 transition and its
recovery boundary are recorded in [ADR-010](../DECISIONS.md#adr-010). SDK and Simulator runtime builds are
separate identities. Preserve the environment, commands, source hashes and claims on historical receipts.
The transition record in `plan-governance.json` identifies the affected selected obligations and their first
eligible receipt generations. A later receipt must bind the current canonical toolchain digest, exact tested
sources and any upstream receipt generations. Earlier receipts remain inspectable and cannot qualify an
affected obligation under the new environment. A supplementary run acquires no mandatory status by relabeling.
Source-only and independently authorized real-use or distribution gates retain their own evidence rules.

### Active file-relocation reconciliation

When a current implementation legitimately moves a file named by an older delivery or active validation scope,
first establish the file's actual responsibility and confirm that the new location matches the product/owner structure.
Inventory every active reference, including expected-file declarations, named outputs, validation inputs, build
settings, tests, and source manifests. Preserve frozen historical task identity, expected files, delivery receipts,
digests, artifact paths, and historical outcomes. Update only authorized active contracts; do not create an alias or
placeholder at the old path.

If the canonical checker cannot represent the relationship, use an explicit, narrow reconciliation record that binds
the exact historical task/output/commit/path and immutable delivery-identity digest to the exact later task/output/path.
Verify the historical bytes from the recorded commit, require the old path to be absent, and verify the current file
against its current named-output receipt and current-source digest. Require fresh passing evidence for both the original
producer's local scope and the current file owner's target/responsibility scope, each covering the new path. Reject
missing or stale receipts, missing/unrelated destination files, ambiguous mappings, and any change to the historical
identity. The reconciliation may restore only derived implementation-output availability; it cannot change task
qualification, completion, or authorization.

After updating the active references, requalify every causally affected producer whose receipt inputs changed, then
regenerate canonical views. Re-evaluate the exact downstream dependency graph and named-output availability, including
the expected next implementation task and its pending inputs. Preserve unrelated qualification blockers and verify
the regenerated task index against the canonical evaluator. Do not reopen unrelated historical tasks or revalidate
unaffected producers.

For a reconciliation whose record names the exact currently selected passing validation receipts, refresh that
receipt mapping only after both required scopes have new passing evidence and the current destination is verified
against its current named-output receipt. Update the selected receipt IDs and destination digest together in one
governance edit, then rerun the canonical checker. Do not leave the reconciliation pointing to superseded receipts,
and do not change the historical source identity or weaken the required scopes to avoid a stale-receipt failure.

Use `BYSTORE_TASK_TMP_ROOT` for temporary build/test paths in recorded commands. Do not record machine-specific
checkout, temporary, archive or evidence-root paths. No task authorizes changing references, discovering real secrets,
contacting holders, Apple/device effects, signing/installing, commits, pushes or distribution unless that later request
provides the required authorization and gates.

#### Task-owned temporary workspaces and post-task cleanup

Before a task creates build, test, extraction or fixture output, configure the approved task temporary root and the
canonical protection roots in the current shell. Set `TMPDIR` for child processes, and pass an explicit output
path to tools such as Xcode and SwiftPM because they do not move all of their output when `TMPDIR` changes.

```sh
export BYSTORE_RECOVERY_SNAPSHOT_ROOT="${BYSTORE_RECOVERY_SNAPSHOT_ROOT:?Set the canonical recovery snapshot root}"
export BYSTORE_EVIDENCE_ROOT="${BYSTORE_EVIDENCE_ROOT:?Set the canonical evidence root}"
export BYSTORE_TASK_TMP_ROOT="${BYSTORE_TASK_TMP_ROOT:?Set the approved external task temporary root}"
export TMPDIR="$BYSTORE_TASK_TMP_ROOT"
python3 scripts/task_workspace.py inventory --preflight || exit $?
workspace_record=$(python3 scripts/task_workspace.py create --task-id "${TASK_ID:?Set the current BST task id}") || exit 1
task_workspace=$(python3 -c 'import json,sys; print(json.load(sys.stdin)["workspace"])' <<<"$workspace_record") || exit 1
export TMPDIR="$task_workspace/tmp"
mkdir -p "$TMPDIR" || exit 1
```

Save the creation receipt outside the workspace. Keep at least **30 GB (30,000,000,000 bytes)** immediately
available on every volume used for checkout, recovery, evidence publication and temporary work. The guard reads
`statvfs.f_bavail * statvfs.f_frsize`. It counts space available to the invoking user and reserves the planned
additional peak allocation before checking the floor.

Before each expensive build, test, extraction, recovery rehearsal or publication, record the peak bytes expected
from the selected lane and its output locations. Include concurrent writes, temporary copies and result bundles.
For a single task volume use `inventory --preflight --projected-peak-bytes "$bystore_peak_bytes"`. For multiple
locations use `preflight --volume PATH PEAK_BYTES`, repeating the pair for each relevant location. The preflight
combines concurrent allocations on the same filesystem and reports the projected available bytes. Use prior
measurements, known input sizes or the actual transfer plan to estimate the peak. Repeat the check when the plan
or available capacity changes. Exit 3 pauses the operation when projected capacity falls below the floor.
An inventory error requires investigation. Cleanup eligibility is evaluated independently of free space.

Isolate Xcode by SDK and build mode with `-derivedDataPath "$task_workspace/Build/$sdk"` and a separate
`-resultBundlePath`. Keep SwiftPM scratch, Rust target, native caches and all other disposable output inside
the workspace. Record every output path and any temporary Simulator's exact creation identity. Do not mix in a
checkout, shared build directory, persistent dependency store or canonical support storage.

After each lane and at closure, compare the recorded paths with
`python3 scripts/task_workspace.py inventory --workspace "$task_workspace"`. Account for all device, Simulator,
runtime, test, release, SwiftPM, Rust and native variants, including custom build roots. For partial cleanup,
publish and verify required outputs first. Audit references, process use, open handles and retention. Use
`prune --workspace "$task_workspace" --path "$relative_generated_directory"` with all required `--retain` paths.
Review each dry run before adding `--apply`. Save updated receipts, and use `resume-prune` for pending operations.
Candidates are hints only. Never remove shared caches, pinned native products, retained result bundles or active
outputs. Shut down and remove only a task-created Simulator after matching its creation receipt and collecting results.

After validation finishes, collect required diagnostics, publish and verify immutable evidence, regenerate the roadmap,
check current-source receipts, audit active evidence and recovery references, and identify artifacts needed for any
open qualification. Then run `scripts/task_workspace.py seal` with the matching closure flags and the observed task
outcome (`completed`, `failed` or `cancelled`). Run `cleanup` first without `--apply`; inspect its allocated-byte
estimate and safety result. Add `--apply` only when the dry run is correct. If a log or other required artifact remains
in the workspace, pass it with `--retain`; the tool then refuses to remove that workspace. Keep it until the artifact
has been separately preserved and the workspace can be reviewed again. If cleanup is interrupted, use the exact
`.bystore-task-cleanup-<uuid>.json` journal printed by the tool with `resume`, first in dry-run mode.
When retained diagnostics have subsequently been published and independently verified, record that revalidation with
`scripts/task_workspace.py release-retained --workspace "$task_workspace"` and the complete closure flags before
retrying cleanup. This records the released path list in the ownership manifest; it does not publish or verify the
external copy itself. Do not release a retained path until the canonical artifact, receipt and reference checks have
actually passed.

The tool only retires direct-child workspaces it created and marked with its versioned ownership manifest. It fails
closed for missing/malformed metadata, non-current ownership, externally hard-linked or mounted content, active/open
files, symlink traversal, protected roots (including the canonical support directory), incomplete closure checks,
retained artifacts, and uncertain deletion outcomes. Internal hard links are counted once and removed only when every
link is inside that same owned workspace.
It never cleans `/private/var/tmp`, arbitrary historical task directories, Xcode/Simulator storage, or the task root.
Classify legacy workspaces separately from their receipts and qualification state; absence of a process or an old mtime
does not establish that an artifact is disposable.

After cleanup, verify the journal, workspace absence, final checkout, recovery snapshot, archived evidence and
references again. Record allocated bytes removed separately from the observed free-space change and remaining capacity.

Keep each latest marker digest outside temporary storage. A changed device number fails normal ownership checks.
After a remount use `rebind --workspace "$task_workspace" --manifest-sha256 "$prior_receipt_digest"` only after
independent receipt and volume review. Inspect the dry run before applying. This updates device numbers only
on the same volume UUID, paths, owner, inodes and creation times with no pending operations or active use.
Preserve old and new receipts. Unknown volume identity, unbound legacy workspaces and interrupted cleanup remain
blocked. Never edit a recovery manifest to accommodate a remount. Rehearse the preserved snapshot, compare
all four worktrees and capture a fresh strict snapshot if live filesystem metadata changed.

### App-hosted execution for Portal qualification

For BST-POR-0009 and the affected app-hosted producer receipts, run the app's selected test plan with
`xcodebuild test` targeting the approved concrete Simulator. The app executable and test bundle must resolve the same
Swift package products. Read back the selected tests and their outcomes from the result bundle. A generic
build-for-testing proves compilation. In the reconciliation run, a generic app linked a static definition of the Domain
Failure metadata while the test bundle imported the dynamic package product. The simulator invocation from those
artifacts failed typed-error assertions. A destination-built test action linked the same product on both sides and
passed the same selected suite. Preserve the accepted host-only file-protection dispositions and the exact device
qualification gates. This execution rule requires no dependency, project or deployment-target change.

### Immutable external evidence publication

Write validation output to a fresh working file under `BYSTORE_TASK_TMP_ROOT`; do not redirect a command into a
receipt-referenced path. After the process has exited and closed that output, publish it with
`python3 scripts/publish_evidence.py`. Generate a run identity with a UUID rather than relying on a timestamp alone,
and include it in the relative destination. Pass the observed command exit code and `--validation-complete`. The tool
streams and verifies the finalized candidate, uses descriptor-relative no-follow traversal, stages in the destination
directory, and uses Darwin's `renameatx_np(RENAME_EXCL)` to promote the staged file without replacing an existing
name or retaining a staging hard-link alias. It synchronizes the staging directory entry, staged file, and parent
directory after promotion, then verifies the final inode, digest, and single-link state. An existing artifact is
reusable only when it is a regular single-link file with identical bytes and its state can be reverified; a conflicting
path, symlink, or unaccounted hard-link alias is rejected without changing existing bytes. If promotion occurred but
a required durability or final-identity check fails, publication is reported as uncertain and requires an exact retry
or operator reconciliation. Only the publisher's still-identical staging file may be removed automatically; residual
or ambiguous staging entries are left for inspection, never deleted by filename pattern. The result includes the
relative path, size, digest, publication disposition, and validation exit code. On hosts without the supported
descriptor-relative exclusive rename, the publisher fails closed.

For example, after setting the configured roots in the current shell:

```sh
run_id="$(python3 -c 'import uuid; print(uuid.uuid4())')"
candidate="$BYSTORE_TASK_TMP_ROOT/$run_id-domain-tests.log"
validation_exit_code=0
swift test --package-path Packages/ByStoreDomain >"$candidate" 2>&1 || validation_exit_code=$?
python3 scripts/publish_evidence.py \
  --candidate "$candidate" \
  --path "BST-CFG-XXXX/$run_id/domain-tests.log" \
  --validation-exit-code "$validation_exit_code" \
  --validation-complete
```

Record a nonzero validation exit as a failed result, never as PASS; the publisher reports `validation_result` as
`failed` and retains the command exit code. Publish artifacts before writing the canonical task record or structured
governance receipt; verify the returned digest and then run the external evidence checker. If
receipt creation fails, the immutable artifact may remain unreferenced and can be safely reused or referenced by a
later canonical update. This procedure prevents replacement through the repository publisher, not modification by
arbitrary external processes with write access to the evidence volume; the checker remains the tamper detector.

### Historical evidence compromise dispositions

An integrity exception is a separate, exact disposition record; it never edits or removes the original validation
receipt, artifact reference, or expected digest. The canonical checker accepts a disposition only when the exact
task, receipt generation, artifact ID, normalized relative path, expected digest, observed digest, incident, preserved
artifact and manifest, recovery investigation, approval scope, and replacement qualification all match. The active
allowlist is incident-specific and bounded in checker code as well as governance data. An approval record is evidence
of the supplied explicit authorization, not a cryptographic signature unless one is actually present. Any other
mismatch, missing artifact, invalid or broadened disposition, or compromised artifact used as active qualification
fails closed.

`VERIFIED` means the observed bytes match the original expected digest. `HISTORICALLY_COMPROMISED` means they do not
match, but a valid exact disposition accounts for the historical incident; it is never counted as verified and cannot
satisfy an active gate or named-output receipt. Current qualification must come from an independent current receipt
whose exact current-source tests and obligations verify. A disposition may preserve the incident and its uncertainty
without establishing byte recovery; the integrity report must expose both the accepted historical exception count and
the separate recovery-completeness state. No new mismatch inherits a prior approval.

#### BST-CFG-0023 evidence-integrity correction, 2026-11-29

The only authorized historical dispositions are for generation 2 of receipt
`BST-CFG-0023-20261129-CORRECTIVE-T01-T15`, incident
`BST-CFG-0023-evidence-integrity-20261129T115504Z-e4c52f0b`, under approval
`BST-CFG-0023-EXPLICIT-HISTORICAL-EVIDENCE-AUTH-20261129`:

| Artifact | Relative path | Original expected SHA-256 | Observed SHA-256 | Disposition |
| --- | --- | --- | --- | --- |
| `focused-domain` | `BST-CFG-0023/20261129-corrective/focused-domain.log` | `070ef3e109a8c310a3b43ae3008fdab9ec8218468debdfec3d1e63d013ec2e4b` | `f497dc39c523cc54728fccb5439bfb0607d9f117697d2fd217b10c24627d25af` | `BST-CFG-0023-G2-FOCUSED-DOMAIN-HISTORICALLY-COMPROMISED` |
| `domain-suite` | `BST-CFG-0023/20261129-corrective/domain-suite.log` | `5f82c3aae873a66965cb8e49796b3f97ca21fec255aa1ccbea2f6a95a94b94ad` | `bc5971d867af1a4adda611b4aa3e6db8132b8e45f97df06076acfff199595917` | `BST-CFG-0023-G2-DOMAIN-SUITE-HISTORICALLY-COMPROMISED` |

The original generation-2 receipt and its expected digests remain intact. The preserved incident bundle is
`BST-CFG-0023-evidence-integrity-20261129T115504Z-e4c52f0b` (manifest SHA-256
`5330d74217f18881ec4ec4c082ad8f7a72f781f27dc69f0bc697d8c54309fd1c1`); the analysis bundle is
`BST-CFG-0023-evidence-analysis-20261129T120321Z-e2a207ff` (manifest SHA-256
`3b7e7a7e7c9f45f2ce90aaf7c9a92635debdfa61ea591ae5ae1b39ebc431208a`); and the corrective preservation bundle is
`BST-CFG-0023-evidence-resolution-preservation-20261129T142558Z` (manifest SHA-256
`a84317201d583c17f8cb41d8c6656d5e92024ae811e59c97a255b14c8ed6814b`). The supplied authorization attachment SHA-256
is `febab78b8c1c25bec7709f6e370fd0bf83922c316bc5624c5f12423048bff51d`. The two original bytes were not recovered;
the cause remains unknown and historical byte recovery remains `INCOMPLETE`. The generation-2 Python artifact is not
dispositioned.

The prior publisher defect was reproduced only in an isolated disposable fixture using preserved publisher source
SHA-256 `b0d743ef4d72164599cc7b09c14513e1233568b5965c6c9ce1f2d160442940ec`. A destination with a fabricated
staging-looking alias and another outside hard link had link count 3; the old publisher incorrectly returned
`reused-identical` instead of raising `UnsafeEvidencePath`. Destination bytes before and after were the same
(`ffffa81bdd7c79b99ffd928cf9f62a518f344988e20a477c0584df5b60ac2d23`). The complete raw failing reproduction is
published at `BST-CFG-0023/evidence-integrity/1c799294-22d3-445c-be77-d960ff3b7e35/pre-fix-hardlink-regression.log`
(SHA-256 `d3a24cfa50409a5cec56487ba4dffb295a2fcea9e8c9e91af824b1507757662c`, expected reproducer exit 1).

The correction rejects any unaccounted multi-link destination, drops filename-pattern trust, and promotes a staged
file using Darwin descriptor-relative `renameatx_np(RENAME_EXCL)`. It syncs the stage directory entry, staged file,
and parent directory after promotion, then verifies destination inode, digest, and `nlink == 1`. Rename removes the
staging name atomically, so there is no persistent hard-link alias or post-removal sync gap. Pre-promotion cleanup
only removes the still-identical file created by that invocation and syncs the directory; ambiguous residual entries
are left for inspection. If post-promotion durability or identity is uncertain, the operation reports uncertainty;
an exact retry rechecks and syncs an identical destination. The implementation supports this no-replace operation on
Darwin and fails closed when unavailable. It does not prevent arbitrary external writers with volume access from
modifying files; the checker remains the detector.

The post-fix run's exact source identities were:

| Source | SHA-256 |
| --- | --- |
| `scripts/publish_evidence.py` | `7e42c107e46cf42c426238b70d9a16317201dd67c44653a01e4da66c58a349f5` |
| `scripts/tests/test_publish_evidence.py` | `b8f91e74fcd88663e3392d9f136c711dfc4b3a2ea6758f02ee054c930ced788e` |
| `scripts/evidence_integrity.py` | `29f6f41056ac2de448dd279bcd01046a2afb5bbfcc448da898ec05f04c0df3f0` |
| `scripts/tests/test_evidence_integrity.py` | `a575d505fae7f0a43f3a35395435161ae1450cc6b89f69eff4af58cbdc09236a` |
| `scripts/check_task_index.py` | `5d8ae24e5282e76ca7acd0c53ce8368f8f0ab9b18ebe544f168c85b418d98b95` |
| `scripts/tests/test_check_task_index.py` | `76592145f85f78e16009fef4872476b055b5beff858227955dd32a17a42582bd` |

The post-fix combined publisher and disposition regression command was
`python3 -m unittest -v scripts.tests.test_publish_evidence scripts.tests.test_evidence_integrity`: 40/40 passed.
Its raw log is `BST-CFG-0023/evidence-integrity/8cde2343-4cda-4d65-b1c0-007ef9c539e1/publisher-integrity-regressions.log`
(SHA-256 `61958556a75171f1ce183e3048e8241f719930a9a6a99921784a927dbd8f19ee`). The complete Python tooling suite
`python3 -m unittest discover -s scripts/tests -v` passed 189/189 when `BYSTORE_TASK_TMP_ROOT` was set to the approved
external task-temp root; its raw log is
`BST-CFG-0023/evidence-integrity/c0fa8944-cf0a-440a-a1bf-7230b048bab8/python-tooling-suite.log` (SHA-256
`3f719d1d2ae3030c0880ddccf2167062ca356d699c988171931374897b894625`). An earlier unconfigured attempt fell back to
the host temporary path and the recovery tests correctly rejected its symlinked path components; rerunning with the
supported external root passed without weakening no-follow checks.

The final `python3 scripts/check_task_index.py --write --check-external-evidence --json` audit exited 0 and verified
939 artifact references across 379 unique paths: 937 digest-verified and exactly two `HISTORICALLY_COMPROMISED`,
with zero missing artifacts, unresolved mismatches, invalid dispositions, invalid approvals, or compromised active
qualification artifacts. Integrity policy is `PASS`; historical byte recovery is `INCOMPLETE`. Independent current
receipt `BST-CFG-0023-20261129-CORRECTIVE-FINAL-T01-T15` verified all 19 artifacts and current-source bindings for
T01/T15. T14 remains blocked because `xcrun simctl list -j runtimes` returned zero runtimes. The final audit log is
`BST-CFG-0023/evidence-integrity/b44a22be-a841-4318-b4dd-5b5513a21436/final-audit.log` (SHA-256
`e60e0671a191c6ff9344ecce4b0a9c525c60bb0fea9ce30092e4e36ca2bc186f`). The 8/8 shelf check log is
`BST-CFG-0023/evidence-integrity/3682690d-7067-4278-ba53-6d560c28c0a1/shelf-archives.log` (SHA-256
`db42a3e1738c3e28c733dc1e57fb85586311f28a96d5de57f6245a3e8ea1f6b2`).

The tooling check remains 67/69 only for the established host mismatch (pinned macOS 27.2/build 26B123; observed
27.2.1/build 26B131); its raw JSON is
`BST-CFG-0023/evidence-integrity/2278ffb5-1956-4b83-a3ad-ff9ef1e66c0e/tool-check.json` (SHA-256
`ff5317438d9f23b000721a6e26406c05d09947c1154aa05d49430fac2040b9b7`). The runtime inventory is
`BST-CFG-0023/evidence-integrity/0959682b-a6cb-48bf-a963-af475de8bcf8/simulator-runtimes.json` (SHA-256
`aca2767cbe4904c2172e617846a8f94138acd1ed5ac91866ecbe3ef5ecfeca90`).

An intermediate audit correctly failed closed after a temporary attempt placed tooling evidence inside the preserved
BST-CFG-0023 task evidence array; that changed the historical evidence identity. The temporary record was removed,
the original three task evidence records remain intact, and the final audit above returned to `PASS`. The rejected
audit output remains preserved at `BST-CFG-0023/evidence-integrity/6ce85d19-577c-410d-8963-dc2c751f8210/final-audit.log`
(SHA-256 `f5ac9368d6acb65cea7239ec9f90461cf233e3c6ee7ad52d14b3196aa446c92e`, publisher recorded exit 1).

### Verified pre-change recovery snapshots

Before changing tracked files, task records, governance data or generated planning views, preserve the current state
outside the checkout. Review the exact branch, HEAD, staged and unstaged changes, and non-ignored untracked paths.
Do not stage, stash, reset, clean or overwrite existing work to prepare a snapshot. Review untracked names for
credentials or signing material; the recovery tool rejects common credential and key filenames without inspecting
file contents. Ignored files are excluded and only their count is recorded. Keep credentials, signing keys, caches and
external data outside the accepted snapshot scope. If excluded state is needed to recover the task, stop and resolve
the scope before modifying the checkout.

Set the external roots for the current shell, then use a new destination that does not already exist:

```sh
: "${BYSTORE_RECOVERY_SNAPSHOT_ROOT:?Set this to the approved external recovery-snapshot directory}"
: "${BYSTORE_TASK_TMP_ROOT:?Set this to the approved external task temporary directory}"
snapshot="$BYSTORE_RECOVERY_SNAPSHOT_ROOT/<task-id>-<unique-snapshot-id>"
python3 scripts/task_workspace.py preflight \
  --volume "$PWD" 0 \
  --volume "$BYSTORE_RECOVERY_SNAPSHOT_ROOT" "${bystore_snapshot_peak_bytes:?Estimate additional snapshot bytes}" \
  --volume "$BYSTORE_TASK_TMP_ROOT" "${bystore_rehearsal_peak_bytes:?Estimate additional restore bytes}" || exit $?
python3 scripts/recovery_snapshot.py create \
  --repository "$PWD" \
  --destination "$snapshot" \
  --rehearsal-parent "$BYSTORE_TASK_TMP_ROOT"
python3 scripts/recovery_snapshot.py verify --snapshot "$snapshot"
python3 scripts/recovery_snapshot.py verify-current \
  --snapshot "$snapshot" \
  --repository "$PWD"
```

`create` writes manifest format 2. It records the exact original Git reference names, object IDs and symbolic targets;
captures the repository bundle and every linked worktree; preserves each raw index, index entries and supported index
flags; captures separate staged and unstaged binary patches; and inventories actual tracked file bytes, type, mode
and symlink target as well as actual non-ignored untracked regular files and symlinks. Existing Git objects are used
when they reproduce the recorded physical state; otherwise the differing tracked bytes or symlink target are stored
as referenced payload artifacts. Safe replay configuration is recorded for supported checkout semantics. Null-
delimited Git output and encoded manifest paths preserve spaces, tabs, newlines, Unicode and leading hyphens. The
isolated rehearsal verifies exact reference fidelity, required object availability, index state, tracked and
untracked physical contents, staged and unstaged state, and Git status.

`verify` checks the manifest, checksum, permissions and every referenced artifact. `verify-current` additionally
compares a format-2 snapshot with the active repository identity, references, linked-worktree inventory, indexes,
patches, tracked physical contents and untracked state. A successful historical artifact verification does not prove
that the snapshot still describes the active repository. Format-1 snapshots remain readable as historical artifacts
and can be replayed under their recorded compatibility contract, but cannot pass `verify-current` because they have no
current-source fingerprint. Source fingerprint version 2 binds the captured Git directory path, approved replay
configuration, source index mode and shared-index filename as well as the existing repository state. Earlier format-2
snapshots without a fingerprint-version field retain their version-1 digest; `verify-current` checks their saved
replay configuration, index mode and shared-index filename directly instead of reinterpreting that digest. Do not
rewrite historical snapshots to make them current.

Recovery Git subprocesses remove Git directory, worktree, index and object-database redirectors, injected
configuration (`GIT_CONFIG`, `GIT_CONFIG_PARAMETERS`, `GIT_CONFIG_COUNT` and numbered key/value variables),
template selection, external attribute-source overrides and `GIT_DIFF_OPTS`, so patch rendering is stable across
caller environments. Replay ignores host global and system Git configuration,
replacement objects and system attributes. Clone explicitly uses the null device as an empty template, preventing
environment or default template hooks from entering the recovered repository. Source discovery still observes the
repository's effective local, global and system configuration for read-only inspection; only the explicit replay
configuration allowlist is persisted. External filter attributes remain a fail-closed source condition, evaluated
without an environment-selected attribute tree.

The tool detects state changes during capture, rehearsal and immediately before publication. It does not claim an
atomic filesystem snapshot, and no CLI sequence can prevent a concurrent writer from changing the repository after
the final current-state check. Avoid concurrent writers until the protected operation has crossed its own recovery
boundary; rerun `verify-current` immediately before baseline acceptance if time has elapsed or any writer may have
run. Unmerged indexes, intent-to-add entries, sparse checkout/index states, active external filter attributes,
Git-reported unsupported file types, credential-like paths, missing source files, unavailable descriptor-relative or
exclusive-publication primitives, or inconsistent state fail closed.
Supported assume-unchanged and skip-worktree states retain both their index flags and physical bytes. Git does not
enumerate every OS filesystem object (for example, a FIFO may be omitted); such objects are outside this Git-state
contract. If any such object carries task state, the baseline is incomplete and implementation must stop.

A final snapshot is published only after the manifest references every artifact, all content digests and sizes verify,
the Git bundle validates, and an isolated clone reconstructs each worktree's HEAD, branch, index entries, staged and
unstaged diffs, untracked contents, modes, symlinks and Git status. A private staging directory is published with an
exclusive descriptor-relative directory rename, so a destination created after preflight is rejected and left
untouched. The raw index digest is checked immediately after
restoration; later Git reads may refresh stat-cache bytes, so their semantic index, diffs and status are checked
independently. Failed and interrupted captures remain in a distinctly named `.incomplete-*` directory and cannot
pass `verify`. Never use hashes, status text, a diff summary or an unreferenced payload as a substitute for the actual
contents. A failed create, verify or rehearsal blocks implementation until a valid baseline is established.

The recoverable scope is Git state plus the listed untracked content and modes. It does not preserve ownership, ACLs,
extended attributes, timestamps, ignored files, credentials, signing keys or external data. A snapshot must remain
outside the active repository and use owner-only directory and artifact permissions. Keep snapshots under the
approved local recovery root; do not upload repository contents. Rehearsal must use a new isolated destination and
must never write over an active worktree.

#### BST-CFG-0021 recovery integrity correction

The prior procedure was an assistant-generated manual sequence, not a reusable repository utility. Its manifest
recorded SHA-256 values for the two untracked M16 files but did not bind those records to verified payload artifacts
or an actual recovery rehearsal. An isolated fixture reproduces the consequence: the hash-only check passes while
replay omits both untracked paths. The raw pre-fix reproduction is retained under
`BYSTORE_EVIDENCE_ROOT/BST-CFG-0021-recovery-snapshot/pre-fix-hash-only-reproduction-safe-20261127T170824Z`.
The original command transcript was not retained, so the fixture reproduces the identified manifest/rehearsal
omission rather than claiming to replay an unavailable command log.

The original corrective report said the pre-correction contents were absent. A bounded review found that the original
snapshot also held both exact files under its nested `worktree/` directory, although neither payload was referenced by
the manifest. Exact contents were recovered from that location and linked to the original manifest in the separate
artifact `BYSTORE_RECOVERY_SNAPSHOT_ROOT/BST-CFG-0021-historical-pre-correction-20261127T165443Z`:

| Original relative path | SHA-256 | Result |
| --- | --- | --- |
| `Packages/ByStoreDomain/Sources/Settings/M16Settings.swift` | `973321a708cfd74299e63583f73a79089e1080d8c65be63befce216818863f7b` | Exact digest match |
| `Packages/ByStoreDomain/Tests/BSTCFG0021Tests.swift` | `33a87e2b61fc45e0ff401fb0657d7d874d04692651073a4d39c24d2852bf68ae` | Exact digest match |

The original snapshot remains unchanged and was not retroactively marked complete. The all-worktree emergency
baseline created before changing this procedure is identified in
`BYSTORE_EVIDENCE_ROOT/BST-CFG-0021-recovery-snapshot/emergency-baseline.json`. The final current-source baseline
and its independent all-worktree rehearsal are recorded in
`BYSTORE_EVIDENCE_ROOT/BST-CFG-0021-recovery-snapshot/current-state-baseline.json`.

The snapshot tool's regressions live in `scripts/tests/test_recovery_snapshot.py`; run them with
`python3 -m unittest scripts.tests.test_recovery_snapshot` and the full tooling suite with
`python3 -m unittest discover -s scripts/tests`. This is documented workflow enforcement, not an automatic hook on
every possible file writer. `create`, `verify` and `verify-current` are explicit commands; they do not lock the
repository or block later writers.

Keep this roadmap as the only task authority. New evidence can refine private paths, add bounded remediation or
supersede a task with retained ID/replacement; it cannot delete parity, recycle IDs, silently alter contracts or create
extra planning documents. Update the same four authorities through established change control when a public invariant
changes. Recompute both crosswalks and DAG after dependency changes; preserve original IDs/status history and
distinguish new source facts from observations.

### Historical preserved issue work

The ADR-027 reconstruction set recorded an earlier recovery of positions 044–050 and 080. The current task
records and source-bound receipts carry the active obligations. The original registry and verifier are available
at Git revision `9034c6e978457ad60fbcc4f3b2f9ce588752208b`. Historical archive integrity and restoring the original
authoring tree remain distinct from the current recovery snapshot.

## Canonical roadmap validation

Use the [active readiness rules](planning-and-rules.md#production-readiness-and-evidence) and the
[canonical sequence](task-index.md#canonical-execution-sequence). A scoped implementation must produce its
declared output and local evidence before any consumer can use that receipt. Recheck exact scope, files and
artifact identity when the implementation starts. Do not substitute a delivered public port for a live
repository, an inventory for permission, a build for independent device readback, or declared readiness for PASS.

At the start of each execution or resumed run, require `python3 scripts/tools.py --check --json` to pass
before starting any project build or test. Record the successful check with the run evidence. Recheck after
a host or toolchain change. The current dependency authority admits checked-in
local Swift packages and the verified native inputs. A package lock alone cannot authorize a remote package.
Use `--disable-automatic-resolution` in SwiftPM and `-disableAutomaticPackageResolution`,
`-onlyUsePackageVersionsFromResolvedFile` and `-skipPackageUpdates` in Xcode. Verify native locks, patch inputs and
produced artifacts through their applicable provenance check. Run validation in a minimal environment, keep raw build
diagnostics private, and review the bounded structured results before publishing evidence.

Use `python3 scripts/check_task_index.py --obligations <task>` for the exact expected receipt scopes and current results.
Record real evidence before applying `--write`. The checker recalculates the original task's validation, DONE and
affected downstream readiness from the same obligations. It verifies canonical enrollment, position and stage
integrity, split acceptance transfer, current evidence, protected historical positions and terminal closure.
Run `python3 -m unittest discover -s scripts/tests` with isolated fixture roots and `git diff --check`.
Keep the host, app-hosted Simulator, device and distribution cells separate. One finalized execution may support
several exact claims when each one identifies the assertions that ran, the selected environment, and current input
digests. Keep the existing binding when the affected source or configuration closure is uncertain.

The test runner belongs to BST-APP-0014, unsigned variant inputs and original resources belong to BST-APP-0038,
and exact product namespace approval belongs to BST-APP-0030. BST-VAL-0049 provides the controlled build recipe.
An independently authorized QA cell can execute before final channel selection. Bind each result to the precise
target/capability/source/artifact distinction in the task. Re-run candidate-specific acceptance on exact release bytes.

## Physical-device validation

[BST-APP-0014](tasks-001-038.md#bst-app-0014) creates `ByStoreDeviceAcceptanceTests`, an iOS XCTest bundle with
`ByStore.app` as its test host. The shared `ByStoreDeviceAcceptance` scheme and
`Tests/TestPlans/ByStoreDeviceAcceptance.xctestplan` select only that test target. Inherit the app's supported
configuration, iOS 15 deployment floor and Swift 6 complete concurrency checks. Use serial execution and bounded
timeouts. Keep membership explicit in `project.pbxproj`. The runner does not become a dependency of any shipping
product. `ByStoreLocal` continues to select app-hosted `ByStoreIntegrationTests`, including fixture-driven
presentation tests under `Tests/UI/`. Package XCTest remains independent.

The pure preflight predicate in `Tests/Fixtures/DeviceAcceptancePreflight.swift` is shared between test bundles.
`BSTAPP0014Tests` checks it in the local plan. The device harness checks the requested cases, device/OS
and exact product configuration against the approved test cell before constructing any effectful adapters. Missing
or mismatched input refuses the run. Give each cell disposable isolated data and scoped accounts/teams,
companions and test subjects where required. Approval must cover the actual actions, including destructive steps
and cleanup. Use an externally supplied local configuration and the intended signed host and test bundle. Use
the exact product namespace and signed grants from the target evidence for continuity checks. An isolated
synthetic namespace can qualify only its own behavior. Keep account secrets and machine-specific identifiers out
of shared plans, fixtures and the roadmap.

Compile-only validation can use the generic iOS SDK with signing disabled. Test-plan listing confirms selection;
it cannot prove execution or availability on an iOS 15 device. Check effective `TEST_HOST`, `BUNDLE_LOADER`,
minimum OS, target settings, membership and the fixture preflight assertions independently.

```sh
xcodebuild -project ByStore.xcodeproj -scheme ByStoreDeviceAcceptance -showTestPlans
xcodebuild -project ByStore.xcodeproj -scheme ByStoreDeviceAcceptance \
  -testPlan ByStoreDeviceAcceptance -destination 'generic/platform=iOS' \
  build-for-testing CODE_SIGNING_ALLOWED=NO
```

For a signed run, first confirm the chosen Xcode/SDK supports the device OS, developer/trust state, authorized signing
configuration, installed companions, service reachability and applicable rights/ABI/security gates. Set the local
variables below for one approved cell. Use one case or a suite only when all selected cases are authorized. Use
a fresh result path outside the checkout. Do not use an unsigned compile product for execution.

```sh
xcodebuild -project ByStore.xcodeproj -scheme ByStoreDeviceAcceptance \
  -testPlan ByStoreDeviceAcceptance -configuration "$BST_ACCEPTANCE_CONFIGURATION" \
  -destination "platform=iOS,id=$BST_ACCEPTANCE_DEVICE_ID" \
  -only-testing:"ByStoreDeviceAcceptanceTests/$BST_ACCEPTANCE_TEST_FILTER" \
  -parallel-testing-enabled NO -resultBundlePath "$BST_ACCEPTANCE_RESULT_PATH" test
```

For a host-replacing, kill/reboot, system extension or external companion action, record the separately authorized
device procedure, before/after observations and subsequent launch or readback. A test process's disappearance
or pre-action success cannot qualify that step. G14 requires the exact retained iOS products under ADR-034.

### iOS 15 physical floor

For M04, the first device probe uses fixed synthetic ARM64 guests only. Test the DEP-053 build on stock
iOS 15, with a Personal Team and no debugger, JIT or special entitlement. Xcode 27.3 can target iOS 15
but its device support starts at 17. Require a separately approved compatible installation and observation
environment for the unchanged candidate. Record tool and artifact identity. No deployment pin change,
test runner substitution or authorization for real ADI follows from this probe.

Keep the deployed app, widget and helper floor at iOS 15.0. For every physical lane, derive the test runner floor
from the actual pinned device XCTest and XCTestSwiftSupport Mach-O slices and retain the member/SDK identity.
The current SDK libraries declare iOS 17.0. Use the existing isolated device XCTest plan on a compatible
approved runtime. For iOS 15, use the signed native observer lane below whenever the pinned runner cannot load.
Apply the same procedure to any separately enrolled older runtime with incompatible test libraries. Retain the native
device observations and distinct XCTest execution evidence for the compatible cells.

1. Before touching a device, authorize one fixed cell and its fixture or disposable state, case list, permitted
   actions, interruption/relaunch steps, observer, expiry, original owner and permitted cleanup. Bind the cell to
   the device identity, model/architecture, OS version/build, product role, configuration, approved signed
   namespace and grants, scopes/generations and artifact SHA-256. Use the bound old/new pair for G08. Keep
   identifying values and authorization proofs in restricted custody and use correlated redacted public labels.
2. Build the controlled product under [BST-VAL-0049](tasks-314-351.md#bst-val-0049). After authorized signing and
   before installation, independently inspect the exact candidate using the
   [BST-VAL-0048](tasks-314-351.md#bst-val-0048) verifier with its artifact manifest and selected receipts.
   Record archive digest, role bundles, executable and signature identities, expected profile/group or
   Keychain grants, minimum OS, excluded test code and protected-data exclusions. Verify the installed target
   and product identity through the authorized installation receipt and independent device readback.
3. **G01 · BST-VAL-0027.** On the approved iOS 15 floor device, install and cold-launch the exact product,
   observe the protected startup result and native navigation, exercise the enrolled availability branches,
   background/relaunch and observe widget/helper roles and behavior where selected. Exercise denied or
   unavailable inputs and assert actionable, redacted outcomes. Report device observations per artifact role and
   case. An app opening alone cannot qualify an enrolled widget, helper or feature.
4. **G08 · BST-VAL-0034.** On the same authorized subject, observe an explicitly created benign baseline under
   the old signed app's active namespace. Record canonical metadata, synthetic App Group and protected
   Keychain readback without exporting secrets. Apply only the specifically approved update mechanism; exercise
   interrupted handoff and approved kill/reboot/relaunch cases. Observe the exact new product and verify
   independent group, vault and metadata readback, preserved last-good state, rejected stale/replayed handoff
   and reconciliation without duplicate effects. If an enrolled case has no safe native observation surface,
   leave that case BLOCKED until its owner supplies independently verifiable evidence. Do not mark the entire
   gate from a subset of roles or cases.
5. For each case record the authorized cell and product identities, predicate, expected versus observed result,
   time, method, compatible-runner status and artifact/log/capture digests in the existing qualification
   receipt. Record PASS, FAIL, BLOCKED or applicable unsupported with reason. Keep the two device lanes
   separate and apply the existing G01/G08 stage rules before aggregate acceptance. Rerun candidate-specific
   observations against exact release bytes where required.

Use product-native interfaces and pre-existing independent owner readback. This procedure requires no QA
executable in Release and creates no separate permission or source of device truth. Applicable G12 iOS 15
Shortcut and BST-VAL-0047 physical accessibility cells use the same signed provenance and observed method,
with their own case requirements and tested runtime.

| Device suite and owner task                                                           | Requires live evidence                                                                                                                                    | Local deterministic coverage                                                                   |
|---------------------------------------------------------------------------------------|-----------------------------------------------------------------------------------------------------------------------------------------------------------|------------------------------------------------------------------------------------------------|
| `G01AcceptanceTests.swift` · [BST-VAL-0027](tasks-314-351.md#bst-val-0027)            | Signed launch on the iOS deployment floor and required OS/device/team cells.                                                                              | SDK compiles, target settings and availability predicates.                                     |
| `G02AcceptanceTests.swift` · [BST-VAL-0028](tasks-314-351.md#bst-val-0028)            | Authorized account/team session, each supported challenge/repair and applicable Apple service effects. Use the actual trusted-device path where required. | SRP/challenge/proof, stale answers, token rejection and typed failure.                         |
| `G03AcceptanceTests.swift` · [BST-VAL-0029](tasks-314-351.md#bst-val-0029)            | Qualified local execution on the intended device/ABI and each required real provider mode.                                                                | Provider protocol, transport, mode isolation and state corruption.                             |
| `G04AcceptanceTests.swift` · [BST-VAL-0030](tasks-314-351.md#bst-val-0030)            | Actual install and launch of independently verified signed output under the selected identity/grants.                                                     | P12/proof/cert/profile and nested code verification with synthetic vectors.                    |
| `G05AcceptanceTests.swift` · [BST-VAL-0031](tasks-314-351.md#bst-val-0031)            | Actual Wi-Fi WireGuard route and installed LocalDevVPN return, separate cellular results, peer, service, pairing, reboot, VPN and network changes. | Trust/consent, parser, readiness and state transitions with controlled peers.                  |
| `G06AcceptanceTests.swift` · [BST-VAL-0032](tasks-314-351.md#bst-val-0032)            | Exact backend artifact, selected device operations, IPA and bundle install, profile readback and teardown.                                                | Controlled peer faults, ABI/lifetime checks, short writes and independent result mapping.      |
| `G07AcceptanceTests.swift` · [BST-VAL-0033](tasks-314-351.md#bst-val-0033)            | Manual/all/background refresh, signer and device-observed main/extension profiles and expiry.                                                             | Profile-only vs full-resign separation, partial and missing receipt.                           |
| `G08AcceptanceTests.swift` · [BST-VAL-0034](tasks-314-351.md#bst-val-0034)            | Old/new signed product, App Group/Keychain continuity, relaunch/kill/reboot and actual metadata.                                                          | Handoff corruption/replay, reducer recovery and receipt integrity.                             |
| `G09AcceptanceTests.swift` · [BST-VAL-0035](tasks-314-351.md#bst-val-0035)            | Authorized helper launch, group/container behavior, restore/activate/deactivate and original reinstall.                                                   | Manifest confinement, nonce/receipt validation and interrupted copy.                           |
| `G10AcceptanceTests.swift` · [BST-VAL-0036](tasks-314-351.md#bst-val-0036)            | Selected hardware/OS image/personalization and independently observed target JIT result.                                                                  | Image/protocol/error fixtures and cancellation/drain.                                          |
| `G11AcceptanceTests.swift` · [BST-VAL-0037](tasks-314-351.md#bst-val-0037)            | Actual background/suspension/termination, expiration, permission and shortcut effects.                                                                    | Injected budget/deadline, denied permissions and once-only completion.                         |
| `G12AcceptanceTests.swift` · [BST-VAL-0038](tasks-314-351.md#bst-val-0038)            | OS widget/intent execution, actual group and iOS availability cells.                                                                                      | Versioned projection, selection/pagination and ingress replay.                                 |
| `G14AcceptanceTests.swift` · [BST-VAL-0040](tasks-314-351.md#bst-val-0040)            | Named platform/optional feature compatibility cells with qualified signed products. Rights and channel inspection remain separate evidence.               | Gate policies, inventory and unsupported-cell classification.                                  |
| `RemoteAnisetteAcceptanceTests.swift` · [BST-VAL-0044](tasks-314-351.md#bst-val-0044) | Selected authorized real provider/operator and native-free device client cell, independent of local ADI.                                                  | Controlled legacy/v3 requests, operator consent, denial, rotation and native-free link checks. |

G13 keeps its controlled input/security suite under `Tests/Integration`. A fixture can satisfy its bounded parser
or peer assertion. It cannot certify behavior that needs an exact signed, native or platform cell. Apply the same
evidence separation to final signed-artifact checks such as BST-VAL-0042.

Record the gate/task/case, redacted command and result-bundle location or digest, counts and skips, matrix revision,
hardware model/architecture, OS build, Xcode/Swift/SDK, artifact digest and target configuration, redacted
authorization/team/capability/route identities and required independent observations. Keep raw result bundles
protected and inspect them for secrets before sharing any evidence. A missing compatible signed host, device, service,
grant, observer, toolchain or operator authorization keeps that mandatory cell BLOCKED with the reason, owner and
required evidence. An XCTest skip or an empty filtered result cannot pass a required cell. Track compile, fixture,
signed execution and platform readback separately.

## Phase 2 planning validation record

Completed 2026-11-06. This is planning/documentation consistency evidence, not implementation, application tests, device
success or release clearance.

- Parsed every written task specification as JSON-compatible YAML and checked every preserved mandatory top-level schema
  field, independent statuses, concrete path expectations, nonempty scope/assertions/acceptance and exact predecessor
  references. No task is IMPLEMENTED or DONE; no task validation is PASS.
- Bidirectional allocation passes:179/179 FEAT,187/187 SET,42/42 WF,18/18 CON-M,26/26 ENT,20/20 P,26/26 ADR,16/16
  T,14/14 G,24/24 Q,10/10 DG,51/51 DEP,609/609 CRATE and10/10 BIN. No accepted requirement identifier is orphaned.
  Source-entry and audit-obligation crosswalks supplement these counts, not replace behavioral acceptance.
- Validated the actual written task DAG, batch membership/order and milestone references. Every task appears in exactly
  one recommended batch. Task-specific code, qualification and distribution edges remain distinct; owner decisions and
  unknown native rights do not become global code blockers. The final parity task requires all retained capability work
  and mandatory qualification, not a reduced initial configuration.
- Checked202 exact source catalog entries, including repository pin, current file hash and referenced symbol/line;1637
  task source references match those entries. Source location confirmation is not complete native/security/runtime
  verification. All14 immutable audits have concrete acceptance owners and197 scoped finding/limitation/evidence
  entries. Historical superseded licensing statements are not treated as current absence of a grant.
- Passed local path/anchor/source-line links, Markdown table columns, balanced code fences, unique task/requirement
  anchors and preservation of all1286 existing explicit IDs. External URLs were retained but not blanket
  HTTP-revalidated; no independent Mermaid renderer was run.
- All26 accepted ADR bodies and module dependency lists remain unchanged; component/license/provenance dispositions were
  preserved. Compared24 repository HEADs/statuses and15 immutable REF/audit hashes with the clean initial baseline. Only
  ARCHITECTURE.md,STRUCTURE.md,DECISIONS.md andROADMAP.md changed; no new repository files or untracked artifacts.
- No resolver, package install, application/native build, application test, opaque binary download/execution,
  credentials/Apple authentication, physical-device connection, signing/installing, holder contact, commit, push or
  deployment occurred. Pre-existing reference caches were left untouched.

Readiness is exhaustive allocation against the accepted pinned inventory. Unknown native internals, actual current
services/OS/device cells, precise component rights and release materials remain the explicit planned work above;
planning completeness never certifies their implementation or compatibility.

## Dependency integrity audit

Historical audit evidence below predates the active production restructuring.

<!-- roadmap-history-checkpoint: 30267b4b8fd6b1c1e00b5751282b4b5137a134e8 -->

For a planning edit, read dependencies and stages from the task records. Check that the full task DAG and its
batch grouping are acyclic. Order batches and their tasks by prerequisites, retaining the previous relative order
as the tie-breaker for otherwise eligible entries. Review the index, adjacency list, batch/milestone membership
and crosswalks together. Preserve the delivered prefix and compare the original records, validation evidence and
blockers against the review baseline. The checkpoint anchors the five-task delivery sequence in Git.

Verify each task appears once in the index, once in its batch and once in the adjacency view. Verify actual counts,
links, exact staged edges, producer paths and the final parity closure. Check the current required outputs and
evidence in a task before treating it as ready. Recheck immutable references, the planned change scope and
`git diff --check`.

### Findings and repairs

Phase 2's index at `fda42b3` had 266 reversed implementation edges. Phase 2.5 at `d8055d7` added the correct M17
contract edge and moved BATCH-012 before BATCH-007 in the batch table. It retained the older task index. The roadmap
split at `a0b97f5` retained that order again. Before this audit, the index placed BST-PST-0001 at 5 and BST-PST-0009
at 332. Across the catalog, 294
implementation edges affecting 228 consumers and 24 later-stage edges were reversed. The displayed batch order
already satisfied all declared edges. Stable batch IDs do not define row order.

CON-M17 and ADR-007/012 put the typed store boundary in Domain and private store mechanics in Infrastructure.
BST-PST-0009 must supply the typed schema, owner batches and receipts before the store, vault and file implementations
consume them. Its original input template called for its own outputs. The 18 public-port records now start from their
accepted contract, shared foundations and the specifically named predecessor outputs. The previous BST-PST-0001
blocker and all execution evidence are retained.

| Added implementation producer | Consumers                                                                                                      | Accepted output consumed                                                                                    |
|-------------------------------|----------------------------------------------------------------------------------------------------------------|-------------------------------------------------------------------------------------------------------------|
| BST-OPS-0001                  | BST-POR-0007, BST-IDN-0017, BST-ART-0022, BST-DEV-0028, BST-OPS-0025, BST-BAK-0019, BST-JIT-0008, BST-PST-0009 | Shared typed effect, observation and journal value baselines under ADR-019 and the relevant CON signatures. |
| BST-ACC-0012                  | BST-POR-0007, BST-IDN-0017, BST-PRV-0010, BST-PST-0009                                                         | Scoped SessionLease and the M03 owner-approved transfer value under CON-M03/05/06/07/17.                    |
| BST-ANI-0012                  | BST-PST-0009                                                                                                   | M04 owner-approved transfer value for CON-M17.                                                              |
| BST-IDN-0017                  | BST-ART-0022, BST-PST-0009                                                                                     | SigningLease and M06 owner-approved transfer value under CON-M06/08/17.                                     |
| BST-ART-0022                  | BST-CFG-0027, BST-CAT-0018                                                                                     | ArtifactRef and AcquisitionSpec in CON-M02/08/09 signatures.                                                |
| BST-DEV-0028                  | BST-JIT-0008                                                                                                   | Typed CapabilityRequest under CON-M10/13.                                                                   |
| BST-VAL-0009                  | BST-DEV-0037                                                                                                   | Recorded toolchain and generation pins required by the final artifact recipe.                               |

These edges carry Domain values or a named build input. Portal still receives a lease as a value, and M17 verifies
owner approvals without taking authority over the owners. The eight stage corrections move IDevice source and repair
outputs from qualification to implementation for BST-DEV-0037 (three), live product and G04/G06 receipts from
implementation to qualification for BST-BAK-0004 (three), and actual resource and composition evidence to
qualification for BST-VAL-0041 (two). The device ownership and fixture receipts for the final IDevice consumer ABI
check retain their qualification stages.

Fifteen unnecessary implementation edges were removed. The twelve scoped metadata or file repositories
BST-APP-0006, BST-CFG-0003, BST-POR-0001, BST-PRV-0001, BST-ART-0001, BST-CAT-0001, BST-OPS-0002,
BST-JIT-0001, BST-BGD-0001, BST-NTF-0001, BST-WGT-0001 and BST-DIA-0001 do not consume the concrete vault
implementation. BST-WGT-0001 also uses the protected projection file capability instead of the private store or
operation journal. BST-WGT-0005 retains the committed-event publication and wire encoding work. The separately built
interpreter in BST-ANI-0004 uses DEP-053 before repository integration in BST-ANI-0006.

**M04 execution stages.** The verified selection admits the controlled engine build at 131. Tests at 126–130
and 248 can use independent fixtures. At 249 the named implementation inputs and an exact authorized laboratory
product are both mandatory. A scoped product using the delivered engine, real protected staging interface and
owner-cleared synthetic images can test the actual loader, ABI and publication paths without a proprietary
artifact. A CPU probe alone is insufficient. Real ADI operations at 248/249/256/368/369 require the exact
position 35 authorization before the first applicable act. Physical and Apple service qualification belongs
to 369 after composition. Prove native-free remote operation independently at 305. Preserve both at 398.

Five test paths now follow their concrete adapter or workflow package. BST-CFG-0003 uses Infrastructure tests.
BST-CFG-0024, BST-CFG-0025, BST-CFG-0026 and BST-ART-0023 use Workflows tests. BST-CFG-0027 moves from
BATCH-003 to BATCH-004 after BST-ART-0022. The durable standalone sign/export task BST-ART-0023 moves from
MS-01 to MS-06 because it consumes the signer, export path and journal. Existing batch and milestone IDs remain stable.
Milestone completion still follows the transitive evidence at the stage named by each edge.

### Cross-milestone inputs

Using each task's first listed milestone, 18 direct inputs cross from a later numbered milestone into an earlier
one. One is an implementation input and 17 are qualification inputs. The task schedule respects the edges without
requiring an entire later milestone to finish first. The 53 tasks outside direct milestone lists remain in the
full-parity closure.

| Consumer milestone | Later producer milestone | Task handoffs                                                                                                       |
|--------------------|--------------------------|---------------------------------------------------------------------------------------------------------------------|
| MS-03              | MS-06                    | BST-VAL-0015 uses BST-ART-0018.                                                                                     |
| MS-04              | MS-05                    | BST-VAL-0028 uses BST-VAL-0031. BST-VAL-0030 uses BST-VAL-0032.                                                     |
| MS-04              | MS-06                    | BST-IDN-0014 uses BST-ART-0006 at implementation. BST-VAL-0030 uses BST-ART-0017 and BST-ART-0006 at qualification. |
| MS-05              | MS-06                    | BST-VAL-0032 uses BST-DEV-0026.                                                                                     |
| MS-06              | MS-09                    | BST-VAL-0033 uses BST-BGD-0004.                                                                                     |
| MS-06              | MS-10                    | BST-VAL-0034 uses BST-VAL-0027 and BST-APP-0030.                                                                    |
| MS-07              | MS-10                    | BST-BAK-0004 uses BST-APP-0030 for the real helper cell.                                                            |
| MS-08              | MS-11                    | BST-ANI-0006 uses BST-VAL-0006 for authorized ADI evidence.                                                         |
| MS-09              | MS-10                    | BST-VAL-0038 uses BST-APP-0030.                                                                                     |
| MS-10              | MS-11                    | BST-VAL-0041 uses BST-VAL-0005, BST-VAL-0008 and BST-VAL-0009. BST-VAL-0040 uses BST-VAL-0007 and BST-VAL-0010.     |

### Readiness and allocations identified by the prior audit

The audit parsed all 351 specifications, their planned paths and staged task edges. It compared the 18 typed port
and owner repository boundaries with accepted CON, ENT, P and ADR contracts. It also checked task, batch, milestone
and requirement links and reviewed the current workspace, package boundaries, test target and recorded evidence.
It found no duplicate task ID, dangling task edge, missing task specification or dependency cycle. The final parity
task still reaches all 350 other tasks through the task graph.

The old producer-blocker prose named already delivered outputs in 271 tasks, with 716 such references. It also
included qualification or distribution producers in 26 task records. The index now computes undelivered
implementation producers from the typed edges. The task records retain the historical prose and real blockers.
BATCH-001's missing simulator receipt and OPS-0001's downstream integration matrices still gate their validation.
They do not gate code that consumes their delivered local outputs. BST-VAL-0002 is the first unfinished task in the
corrected sequence with recorded READY status. Its scope is the source grant and notice inventory.

The audit identified missing producers for DecisionPort and the shared operation observation and recovery types,
an unresolved Domain placement for secret and export lease values, and no named runner for the physical-device
test suites. The stabilization below records their allocations. The exact emulator implementation and ADI evidence
remain gated by the existing rights, source, ABI and channel decisions. BST-ANI-0004 retains its conditional path.

### Audit verification

- The prior integrity check passed with 351 specifications, 156 batches and 2,298 task edges. That sequence satisfied
  all
  1,941 implementation, 292 qualification and 65 distribution edges. The longest staged chain has 22 tasks.
  The 1,707 task source references were checked against the 208 catalog IDs.
- The original index reproduced the 318 reversed edges and identified the BST-PST-0001 / BST-PST-0009 positions.
  All 16 Python tests passed, including that ordering regression, cycle and batch conflict diagnostics, evidence
  checks and the repository schedule test. Regeneration under two Python hash seeds produced identical views.
- Compared all task IDs, statuses, derived completion, evidence, gate records and blockers against the pre-audit
  worktree. All matched, including the existing BST-PST-0001 blocker and all five delivered records. The accepted
  authorities and allocation crosswalks matched their pre-audit contents. `git diff --check` passed.

## Architectural stabilization

Historical stabilization evidence below uses original planning positions and counts.

The [accepted allocations](../DECISIONS.md#stabilization-allocations) identify where each shared contract is
declared, which owners use it and which concrete implementation owns each effect. The complete Domain contracts
are in [Architecture](../ARCHITECTURE.md#shared-contract-vocabulary). The task records carry the exact code edges
and local acceptance tests. The [device validation arrangement](#physical-device-validation) carries the distinct
signed-cell evidence requirements.

| Missing or ambiguous handoff       | Resolved allocation                                                                                                                                                                                                                                                                                                                                                     |
|------------------------------------|-------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| Decisions and protected PIN        | APP-0031 publishes DecisionPort and AppScenePhase over the delivered decision types. ACC-0012 and DEV-0028 consume the port. APP-0005 composes it and APP-0015 supplies the scene broker used by APP-0032/0033. DEV-0028 separately declares the protected pairing challenge for DEV-0014/0015 and APP-0024/0033. The business owner validates and consumes the answer. |
| Operation observation and recovery | ART-0022 publishes the shared committed observation/recovery values over OPS-0001. OPS-0025, BAK-0019, JIT-0008 and PST-0009 consume them. PST-0004/0005 supply CAS, replay and fan-out. ART-0023, OPS-0003/0008, BAK-0015 and JIT-0002 implement their owner behavior.                                                                                                 |
| Shared protected values            | PST-0010 is the one new Domain task, in BATCH-003 and MS-01. ACC-0012, ANI-0012, IDN-0017, DEV-0028, BAK-0019, PST-0009 and DIA-0016 consume it. The full M17 port then takes the owner approval DTOs and precedes the store/vault/file implementations.                                                                                                                |
| Device test execution              | APP-0014 supplies the isolated test target, shared scheme and test plan. The fourteen device suites and T16 build validation use its workspace output. G13 remains in the local integration target. Signed/device/service authorization and exact observed outcomes remain separate gates.                                                                              |
| Other typed handoffs               | OPS-0025 owns SelectionContext used by BAK-0019 and consumes ART-0022, PRV-0010 and DEV-0028 for its frozen plan. ACC-0012 owns the transfer candidate returned by BAK-0019. M05/M06/M10 use the reducer's existing OperationEffectIntent. PST-0009 owns typed nontransfer storage payloads.                                                                            |
| Wire and platform boundaries       | BAK-0003 and WGT-0005 own wire codecs. BAK-0006, BGD-0009 and APP-0035 map the protected callback or widget data at the app boundary.                                                                                                                        |
| Compilation versus qualification   | The regression tasks that create app-hosted XCTest files require the workspace and name the interfaces or fixtures they compile against. Actual selected adapter, hardware and signed artifact evidence stays scoped to its qualifying cell.                                                                                                                            |

The first five positions retain the delivered history. BST-VAL-0002 has delivered its source-grant inventory; its
validation remains BLOCKED on exact historical attribution and release qualification. BST-VAL-0008 and BST-VAL-0009
have delivered their asset/IPA and build-input inventories; their release, provenance and simulator qualification
remains BLOCKED. BST-APP-0031 at position 009 is the next READY task: its three mandatory implementation producers
have delivered their outputs. Their simulator validation remains BLOCKED separately and does not block these
implementation edges. The new protected-value task follows APP-0031 and precedes the first consuming port.
BST-PST-0009 precedes
BST-PST-0001, which remains BLOCKED pending the full M17 contract. The catalog now has 352 tasks, 156 batches and
12 milestones. BST-VAL-0043 still reaches every other task through its staged dependencies.

The four planning gaps have allocated producers and acceptance criteria. Under DG-001 the project owner must choose
compatible public corresponding-source terms for covered reuse or a source-restricted profile using independently
implemented or separately permitted components, and select the delivery channel. The release remains gated by that
choice and exact grant/channel evidence. The emulator/ADI/C paths still require the scoped rights, source, ABI and
runtime evidence in ADR-025. Exact signed iOS product cells under G14 remain qualification work.
The next source inventory task can proceed independently.

### Stabilization verification

The temporary roadmap checks passed against all 352 records, 2,369 staged edges and 156 batches, including all
16 regression tests. Regeneration under two hash seeds produced identical index, graph and batch views. A separate
review reconciled the 12 milestones, confirmed all 351 parity predecessors, compared every prior status, gate,
blocker and evidence record, and checked 208 source catalog hashes and 1,710 source citations. The 27 reference Git
states and 15 immutable document hashes matched the starting snapshot. The five delivered records and BST-PST-0001
record matched exactly. After removal of the temporary checks and their invocation instructions, the independent
review and `git diff --check` passed again. A repository search found no remaining references or CI invocations.
This is planning evidence.
