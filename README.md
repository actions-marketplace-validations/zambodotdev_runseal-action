# Runseal Verify

[![Test: good receipt passes](https://github.com/zambodotdev/runseal-action/actions/workflows/test-pass.yml/badge.svg)](https://github.com/zambodotdev/runseal-action/actions/workflows/test-pass.yml)

Verify [Runseal](https://runseal.tech) AER-1 receipts in CI, so a tampered, incomplete or unverifiable eval run fails the build instead of shipping quietly. The action can also seal a run in CI: give it a program with the `run` input and it executes the program as one sealed Runseal run, verifies the fresh receipt in the same job, and uploads the receipt as a workflow artifact.

Every Runseal run seals a verifiable receipt: a record that binds the code, the inputs, the environment and the outputs of the run, with an Ed25519 signature over the canonical bytes. This action checks those receipts with the same verifier anyone can run offline (`runseal verify` from the [runsealtech](https://pypi.org/project/runsealtech/) package), and fails the job when a receipt does not check out.

Author: Brennan Zambo

## What it does

- Seal mode: executes one program (Python or JavaScript) as a sealed Runseal run in the job, verifies the fresh receipt, and uploads it as a workflow artifact.
- Verifies one receipt, a directory of receipts, or a whole evidence pack.
- With a pre-registered run manifest, it proves completeness: the pack must cover exactly the runs that were committed to before anything ran, no gaps and no extras.
- Writes a verdict table to the job summary: every target, its receipt id and its PASS or FAIL verdict. For a pack it also prints the per receipt grade tally from `runseal verify-pack --tally`.
- Sets a `verdict` output (`PASS` or `FAIL`) for downstream steps.

## Runner requirements for a sealing job (read this first)

Verifying a receipt or a pack works on a stock runner with no special setup. Sealing a new run in CI does not. A job that runs `runseal run` on a stock GitHub hosted Ubuntu runner needs both steps below. They are required, not optional tuning. The verify job does not need them, because it never enters the sealed environment.

1. Allow unprivileged namespaces. Ubuntu 24.04 and later runners block unprivileged user namespaces through AppArmor. Without this step the sealed run refuses and prints no verdict:

```yaml
      - name: Allow unprivileged namespaces for the sealed run
        run: sudo sysctl -w kernel.apparmor_restrict_unprivileged_userns=0
```

Failure signature without it: the run step fails with `namespaces_unavailable` and no `VERDICT` line is printed. No receipt is written, so no pack is built and the verify job is skipped.

2. Use the system Python, not the setup-python toolcache Python. The toolcache Python library is not visible inside the sealed environment. A guest run under it dies instead of producing a receipt:

Failure signature without it: the guest exits with exit code 127 and no receipt is written.

Install the system Python and run Runseal from a venv built on it, exactly as the gate workflow below does. Do not use `actions/setup-python` in a sealing job. The action's verify mode uses setup-python safely, because verifying never enters the sealed environment; its seal mode installs the system Python shape itself, so a workflow that uses the action needs neither step in its own YAML.

These two steps assume a GitHub hosted Ubuntu runner with `sudo`. On a self hosted runner, make sure the same two conditions hold by whatever means that runner allows: unprivileged user namespaces permitted, and a system Python whose library stays visible inside the sealed environment.

## Gate a merge on the evidence pack

### What the gate does

Every Runseal run seals its work into a verifiable receipt. An evidence pack collects those receipts into one file that anyone can recheck offline.

This action verifies the pack in CI. It recomputes the pack hash and the merkle root, rechecks every receipt inside it, and prints a per receipt grade tally with `runseal verify-pack --tally`. If any check fails, the verdict is FAIL.

Put the verify job on a pull request and make it a required status check, and the rule is simple:

A run that does not seal does not merge.

A genuine pack passes and the pull request can merge. A tampered pack, a missing run, or a run whose output was edited after sealing fails the check and the merge stays blocked until the run is fixed and sealed again.

Live proof from this repository: a genuine pack check passed and a tampered pack check failed. The run links are on the Runseal pricing page at https://runseal.tech/sandbox-pricing-compared

### Minimal workflow

One job runs the eval and uploads the evidence pack as an artifact. A second job downloads it and verifies it with the action. Save this as a workflow file under `.github/workflows/` in your repository. Change the eval command and the receipt path to match your own suite. Everything else stays the same, including the two required runner steps.

Your suite needs an entry file the sealed run executes, here `evals/score.py`. The `--grader` argument is optional: keep it if you have a separate grader file such as `evals/grade.py`, and drop it if you do not. Guest code runs with no network access.

Two small files are enough to start. `evals/score.py` is the program the sealed run executes; it prints its result to stdout:

```python
# evals/score.py
print("47")
```

`evals/grade.py` is the grader. It runs on the host after the sealed run finishes, in a directory that holds `guest_result.json` (the run exit code, stdout and stderr), `guest_stdout.txt`, `guest_stderr.txt` and any files the run wrote, under `outputs/`:

```python
# evals/grade.py
import json, sys
with open("guest_result.json") as f:
    result = json.load(f)
passed = "47" in result["stdout"]
print("PASS" if passed else "FAIL")
sys.exit(0 if passed else 1)
```

The convention the gate reads is the grader exit code: exit 0 seals as grade PASS and any other exit code seals as grade FAIL. The printed word is for the log; the exit code is the verdict that lands in the verifiable receipt and in the pack tally.

```yaml
name: Gate merge on the evidence pack

on:
  pull_request:

permissions:
  contents: read

jobs:
  evals:
    name: Run evals and build the evidence pack
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - name: Allow unprivileged namespaces for the sealed run
        run: sudo sysctl -w kernel.apparmor_restrict_unprivileged_userns=0
      - name: Install system Python
        run: sudo apt-get update && sudo apt-get install -y python3 python3-venv
      - name: Install Runseal
        run: python3 -m venv .venv && .venv/bin/python -m pip install "runsealtech>=0.6.0"
      - name: Run the eval suite (produces a receipt)
        run: mkdir -p receipts && .venv/bin/runseal run evals/score.py --grader evals/grade.py --out receipts/score-receipt.json
      - name: Build the evidence pack from the receipt
        run: .venv/bin/runseal evidence-pack receipts/score-receipt.json --out evidence-pack.json
      - name: Upload the evidence pack
        uses: actions/upload-artifact@v4
        with:
          name: evidence-pack
          path: evidence-pack.json

  verify:
    name: Verify the evidence pack
    needs: evals
    runs-on: ubuntu-latest
    steps:
      - name: Download the evidence pack
        uses: actions/download-artifact@v4
        with:
          name: evidence-pack
          path: .
      - name: Verify the evidence pack and gate the merge
        uses: zambodotdev/runseal-action@v2
        with:
          pack: evidence-pack.json
          fail-on: any
```

The full example also ships in this repository as `examples/gate.yml`.

Notes on this workflow:

- The `mkdir -p receipts` prefix is kept on purpose. Versions before 0.6.0 did not create the output directory for `--out`. Current versions create it, and the prefix stays harmless.
- If the evals job fails, the verify job is skipped because it needs the evals job. A skipped required check still blocks the merge. Fix the evals failure first. The log of the evals job holds the reason.
- The verify job downloads the pack to the repository root, which is why its `pack` input is `evidence-pack.json` with no directory prefix. If you download to a different path, change the input to match.

### The free taste cap and CI

Sealing is capped. Verification is not.

- The free package seals your first 25 runs per `RUNSEAL_HOME`. Run 26 refuses before executing, with exit code 2, and writes no receipt.
- Verification is never capped: `verify`, `verify-pack` and this action check any number of receipts and packs on any plan, including no plan.
- Every CI job starts with a fresh `RUNSEAL_HOME`, so every job gets its own 25 run taste. The workflow above seals one run per job and never reaches the cap.
- A job that seals more than 25 runs in a single job, for example one sealed run per test case across a large suite, reaches the cap inside that job. That job needs a license. Store the license file contents as a repository secret named RUNSEAL_LICENSE, keep the file itself out of the repository, write it to license.json from the secret, and activate it before the run step:

```yaml
      - name: Write the license file from the secret
        env:
          RUNSEAL_LICENSE: ${{ secrets.RUNSEAL_LICENSE }}
        run: printf '%s' "$RUNSEAL_LICENSE" > license.json
      - name: Activate the Runseal license
        run: .venv/bin/runseal activate license.json
```

License allowances: Starter 500 sealed runs a month, Pro 5,000 a month, Eval unlimited. Plans and prices: https://runseal.tech/sandbox-pricing-compared. Getting a license takes four steps: pay for the plan on the pricing page (Starter $12/mo, Pro $49/mo, Pro annual $490 pay once, Eval $299/mo), claim your license on the claim page https://runseal.tech/claim in the same visit (enter your plan, the email you paid with, the amount, and the transaction ID on your PayPal receipt; the license file downloads there), save the file as license.json, and activate it as above. Watched-record trial: a project's first 25 receipts can be watched free for 72 hours from enrollment, ending at 72 hours or the 25th enrolled receipt, whichever comes first; enroll by email to rambozambo@muse.ai with the subject Runseal trial enrollment; no card.
- Local runs share one persistent `RUNSEAL_HOME`, so a suite can pass in CI and later refuse locally once the local count passes 25. That difference is the cap, not a CI fault.

The gate itself is not limited to one plan. Any repository can use this action to verify a pack. What a plan changes is how many runs a single sealing job or a local install can seal before a license is needed.

### Make the verify job a required status check

A workflow on its own only reports. Branch protection is what turns the report into a gate. Do this once per repository. You need admin access to the repository.

1. Open one test pull request first and let the workflow run once. The check only appears in the search in step 7 after the workflow has run at least once on a pull request.
2. Open the repository on GitHub and go to Settings.
3. Open Branches.
4. Under Branch protection rules, choose Add classic branch protection rule, or edit the rule that already covers your default branch. If your repository uses rulesets instead, open Settings, then Rules, then Rulesets, and add the same required check there.
5. Set Branch name pattern to your default branch name, for example `main`.
6. Turn on Require status checks to pass before merging.
7. In the status checks search box, search for `Verify the evidence pack` and add that check. Require only that check for the gate. Do not require `Run evals and build the evidence pack` instead: the evals job can pass while the pack is tampered, because only the verify job checks the pack.
8. Save the rule with Save changes.

From then on, GitHub blocks the merge button on any pull request where that check is red, and allows the merge when it is green.

### The fail-on input

`fail-on` controls what a FAIL verdict does to the job:

* `fail-on: any` is the default and the gate setting. If any receipt or the pack itself fails verification, the job fails, the check goes red, and a required check blocks the merge.
* `fail-on: never` only reports. The job writes the verdict and the tally to the step summary and finishes green even on a FAIL verdict. Use it while you are rolling the gate out, or on a workflow that should warn without blocking. Do not use it on the required check, because a required check that never fails blocks nothing.

## Seal a run in CI

Seal mode runs one program as a sealed Runseal run inside the job. The action sets up the system Python shape a sealed run needs (including the AppArmor step from the runner requirements below), seals the run, verifies the fresh receipt in the same job, and uploads the receipt as a workflow artifact under the `artifact-name` input:

```yaml
name: Seal the eval run

on:
  pull_request:

permissions:
  contents: read

jobs:
  sealed-eval:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - name: Seal the eval run
        id: seal
        uses: zambodotdev/runseal-action@v2
        with:
          run: evals/score.py
          grader: evals/grade.py
          inputs: '{"suite": "nightly"}'
          out: receipts/score-receipt.json
```

The `grader` and `inputs` inputs are optional. The step sets the `verdict` output and a `receipt` output carrying the receipt path, so a later step or a gate job can build an evidence pack from exactly the receipt this job produced. A complete example lives in [examples/seal.yml](examples/seal.yml), and [examples/gate.yml](examples/gate.yml) shows the same sealing done step by step with the receipt gated by a separate verify job.

The guest program's own exit code is recorded in the receipt and is not by itself an action failure: a failing program still seals an authentic receipt, and the record states the failure. The job fails under `fail-on: any` when the run produces no receipt at all, or when the fresh receipt does not verify.

Sealing counts against the same taste as every Runseal surface: the first 25 runs sealed in one RUNSEAL_HOME are free, and every CI job starts with a fresh home, so one sealed run per job never needs a license. A job that seals more than 25 runs needs one; see the free taste cap section under the gate walkthrough.

## Verify receipts without sealing in CI

If receipts already exist, for example committed to the repository or produced outside CI, a single verify job is enough and neither runner requirement above applies:

```yaml
name: Verify eval receipts

on:
  pull_request:

permissions:
  contents: read

jobs:
  verify:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - name: Verify the eval receipts
        uses: zambodotdev/runseal-action@v2
        with:
          receipt: receipts
```

The receipt input takes a directory of receipt JSON files; the receipts directory must exist in your repository (commit your receipts, or produce them in an earlier job and pass its path).

A complete verify only example lives in [examples/verify.yml](examples/verify.yml). Use [examples/gate.yml](examples/gate.yml) when CI must also seal the run and gate the merge. Use the verify only example when CI only checks receipts that already exist.

To verify receipts against a manifest you registered before the run:

```yaml
      - name: Verify the eval receipts against the manifest
        uses: zambodotdev/runseal-action@v2
        with:
          receipt: receipts
          manifest: run-manifest.json
```

Create the manifest before the runs it covers with `runseal manifest create` (default output `run-manifest.json`), and seal each covered run with `runseal run --manifest run-manifest.json --task N`, where `N` is that run's task index in the manifest. A run sealed without those flags does not count toward manifest coverage. With a manifest, the pack must cover the manifest exactly, so a missing run or an extra run fails as well.

## Inputs

| Input | Required | Default | Description |
| --- | --- | --- | --- |
| `receipt` | No | | Path to a receipt JSON file, or to a directory of receipt JSON files. Every receipt found is verified. |
| `pack` | No | | Path to a Runseal evidence pack JSON file, verified with `runseal verify-pack`. |
| `manifest` | No | | Path to a pre-registered run manifest JSON. With receipts, an evidence pack is built against the manifest so a missing or extra run fails. With a pack, the pack must embed this manifest. |
| `run` | No | | Seal mode: path to a program file (Python or JavaScript) to execute as one sealed Runseal run in this job. The receipt is verified in the same job and uploaded as a workflow artifact. Give either the verify inputs (`receipt`, `pack`) or this one, not both. |
| `language` | No | | Seal mode: the program's language, `python` or `javascript`. Inferred from the file extension when empty. |
| `inputs` | No | | Seal mode: a JSON object passed to the sealed run as its recorded inputs. |
| `grader` | No | | Seal mode: path to a grader program file. The grader runs host-side after the guest finishes and its record is sealed into the receipt (implies the sealed-eval profile). |
| `out` | No | `runseal-receipt.json` | Seal mode: where the receipt JSON is written, relative to the workspace. |
| `artifact-name` | No | `runseal-receipt` | Seal mode: name of the workflow artifact the receipt is uploaded as. Empty disables the upload. |
| `fail-on` | No | `any` | When to fail the job. `any` fails the job if any receipt or pack fails verification, or (seal mode) if the run produces no receipt or the fresh receipt fails verification. `never` reports the verdict without failing. For a required status check, use `any`. |

At least one of `receipt`, `pack` or `run` is required.

## Outputs

| Output | Description |
| --- | --- |
| `verdict` | The overall verdict: `PASS` or `FAIL`. |
| `receipt` | Seal mode: path to the sealed receipt JSON written by this job. |

## How verification works

The action installs `runsealtech>=0.6.0` and runs its verifier. Nothing is uploaded anywhere: the receipt carries its own proof (canonical bytes, field hashes, an Ed25519 signature and a transparency log anchor), and the verifier recomputes all of it locally. Change one byte of a receipt and the verdict is FAIL.

## Troubleshooting

| What you see | What it means | Fix |
| --- | --- | --- |
| Run step fails with `namespaces_unavailable` and no verdict | The runner blocks unprivileged user namespaces | Add the sysctl step at the top of the sealing job |
| Guest exits with code 127 and no receipt is written | The sealing job used the toolcache Python, which the sealed environment cannot see | Use the system Python and venv steps from the gate workflow |
| Run refuses at run 26 with exit code 2 | The 25 run free taste for this `RUNSEAL_HOME` is used up | Activate a license before the run step, or seal fewer runs in that job |
| The verify check never appears in the branch protection search | The workflow has not run on a pull request yet | Open one test pull request and let it finish, then search again |
| The required check stays pending and the verify job shows as skipped | The evals job failed, so the verify job did not run | Open the evals job log and fix that failure first |
| The check is green even though the pack is tampered | The wrong job was required, or the verify job uses `fail-on: never` | Require `Verify the evidence pack` and set `fail-on: any` on it |

## Links

- Runseal: https://runseal.tech
- The package: https://pypi.org/project/runsealtech/
- The sandbox repo: https://github.com/zambodotdev/runseal

## Credit

Built by Brennan Zambo, creator of Runseal and of the AER-1 receipt format (draft-zambo-aer1-26).

## License

Apache-2.0. See [LICENSE](LICENSE).
