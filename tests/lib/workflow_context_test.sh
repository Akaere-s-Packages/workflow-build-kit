#!/usr/bin/env bash
set -euo pipefail

# Static checks for GitHub Actions reusable workflows and caller contracts:
# 1. No `secrets` context inside job-level or step-level `if:` expressions.
# 2. No `shellcheck --rcfile` (unsupported on Ubuntu 24.04's ShellCheck 0.9.0).
# 3. `deb-repo.yml` never requests `write` permissions directly (so fork PR
#    callers with read-only GITHUB_TOKEN are not rejected at startup).
# 4. Full YAML validation of job/step `if:` contexts, `needs.*.outputs.*`,
#    `steps.*`, and `workflow_call` caller/callee input types & permissions.

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

bad="$(awk '
  /^[[:space:]]*if:[[:space:]]*(>-|>|\|-|\|)?[[:space:]]*$/ {
    in_if = 1
    if_indent = match($0, /[^[:space:]]/) - 1
    next
  }
  in_if {
    cur_indent = match($0, /[^[:space:]]/) - 1
    if ($0 ~ /^[[:space:]]*$/ || cur_indent > if_indent) {
      if ($0 ~ /(^|[^A-Za-z0-9_.-])secrets\./) {
        printf "%s:%d: %s\n", FILENAME, FNR, $0
      }
      next
    }
    in_if = 0
  }
  /^[[:space:]]*if:[[:space:]]/ {
    if ($0 ~ /(^|[^A-Za-z0-9_.-])secrets\./) {
      printf "%s:%d: %s\n", FILENAME, FNR, $0
    }
  }
' "$repo_root"/.github/workflows/*.yml)"

if [[ -n "$bad" ]]; then
  echo "FAIL: disallowed 'secrets.' context in workflow 'if:' expression:" >&2
  echo "$bad" >&2
  exit 1
fi

# Ubuntu 24.04 GitHub Actions runners ship ShellCheck 0.9.0, which does not
# support `--rcfile` (added in ShellCheck 0.10.0). Guard against reintroducing
# `--rcfile` in workflows or scripts.
self_rel="tests/lib/workflow_context_test.sh"
bad_rcfile="$(
  grep -rn -- '--rcfile' \
    "$repo_root/.github/workflows" \
    "$repo_root/backends" \
    "$repo_root/scripts" \
    "$repo_root/tests" 2>/dev/null |
    grep -vF "$repo_root/$self_rel:" || true
)"
if [[ -n "$bad_rcfile" ]]; then
  echo "FAIL: disallowed 'shellcheck --rcfile' flag (unsupported on Ubuntu 24.04 ShellCheck 0.9.0):" >&2
  echo "$bad_rcfile" >&2
  exit 1
fi

# deb-repo.yml must not declare `: write` permissions inside the reusable
# workflow itself, or GitHub Actions rejects read-only `pull_request` callers
# from external forks before evaluating job `if:` conditions.
if grep -nE '^[[:space:]]*(contents|id-token|attestations|pull-requests|issues|packages):[[:space:]]*write' \
  "$repo_root/.github/workflows/deb-repo.yml" >/dev/null; then
  echo "FAIL: deb-repo.yml must inherit write permissions from the caller rather than declaring ': write' directly (breaks fork pull_request callers)" >&2
  exit 1
fi

if command -v python3 >/dev/null 2>&1 && python3 -c 'import yaml' >/dev/null 2>&1; then
  python3 - "$repo_root" <<'PY'
import glob
import os
import re
import sys
import yaml

kit_root = sys.argv[1]
kit = {}
for p in sorted(glob.glob(os.path.join(kit_root, ".github/workflows/*.yml"))):
    with open(p) as f:
        kit[os.path.basename(p)] = yaml.safe_load(f)

errors = []

def check_workflow_doc(label, doc):
    jobs = doc.get("jobs") or {}
    for jname, job in jobs.items():
        needs = job.get("needs") or []
        if isinstance(needs, str):
            needs = [needs]
        j_if = str(job.get("if") or "")
        for bad_ctx in [r"secrets\.", r"steps\.", r"hashFiles\(", r"matrix\.", r"runner\."]:
            if re.search(r"(?<![A-Za-z0-9_.-])" + bad_ctx, j_if):
                errors.append(f"{label}: job '{jname}' if: uses disallowed context /{bad_ctx}/: {j_if}")
        job_str = yaml.dump(job)
        for m in re.finditer(r"needs\.([A-Za-z0-9_-]+)\.(outputs\.([A-Za-z0-9_-]+)|result)", job_str):
            dep_job, _, out_key = m.group(1), m.group(2), m.group(3)
            if dep_job not in needs:
                errors.append(f"{label}: job '{jname}' references needs.{dep_job} not in needs={needs}")
            elif out_key:
                dep_outputs = (jobs.get(dep_job) or {}).get("outputs") or {}
                if out_key not in dep_outputs:
                    errors.append(f"{label}: job '{jname}' references undeclared needs.{dep_job}.outputs.{out_key}")
        step_ids = set()
        for idx, step in enumerate(job.get("steps") or []):
            s_if = str(step.get("if") or "")
            if re.search(r"(?<![A-Za-z0-9_.-])secrets\.", s_if):
                errors.append(f"{label}: job '{jname}' step #{idx} if: uses disallowed secrets.*: {s_if}")
            for m in re.finditer(r"steps\.([A-Za-z0-9_-]+)\.(outputs|outcome|conclusion)", yaml.dump(step)):
                if m.group(1) not in step_ids:
                    errors.append(f"{label}: job '{jname}' step #{idx} references steps.{m.group(1)} before definition")
            if "id" in step:
                step_ids.add(step["id"])

def check_caller_doc(label, doc, kit_map):
    on_block = doc.get(True) or doc.get("on") or {}
    triggers = list(on_block.keys()) if isinstance(on_block, dict) else list(on_block)
    wf_perms = doc.get("permissions") or {}
    out = []
    for jname, job in (doc.get("jobs") or {}).items():
        uses = job.get("uses", "")
        if "workflow-build-kit/.github/workflows/" not in uses:
            continue
        callee_name = uses.split(".github/workflows/")[1].split("@")[0]
        if callee_name not in kit_map:
            out.append(f"{label}: job '{jname}' calls missing workflow {callee_name}")
            continue
        callee = kit_map[callee_name]
        c_on = callee.get(True) or callee.get("on") or {}
        c_inputs = (c_on.get("workflow_call") or {}).get("inputs") or {}
        passed = job.get("with") or {}
        job_perms = job.get("permissions") or wf_perms

        if "pull_request" in triggers:
            for p, lvl in job_perms.items():
                if p in ("contents", "id-token", "attestations", "packages") and lvl == "write":
                    out.append(f"{label}: pull_request caller job '{jname}' requests '{p}: write', which fails on fork PRs")

        for k, val in passed.items():
            spec = c_inputs.get(k)
            if not spec:
                out.append(f"{label}: job '{jname}' passes unknown input '{k}' to {callee_name}")
                continue
            t = spec.get("type")
            sval = str(val)
            if t in ("boolean", "number") and "inputs." in sval and set(triggers) != {"workflow_dispatch"}:
                if "github.event_name" not in sval and "|| false" not in sval:
                    out.append(
                        f"{label}: job '{jname}' passes bare inputs.* to {t} input '{k}' on multi-trigger workflow {triggers}: {sval}"
                    )
        for k, spec in c_inputs.items():
            if spec.get("required") and k not in passed:
                out.append(f"{label}: job '{jname}' omits required input '{k}' for {callee_name}")

        callee_needed = {}
        for p, lvl in (callee.get("permissions") or {}).items():
            callee_needed[p] = lvl
        for _, cj in (callee.get("jobs") or {}).items():
            for p, lvl in (cj.get("permissions") or {}).items():
                if callee_needed.get(p) != "write":
                    callee_needed[p] = lvl
        for p, lvl in callee_needed.items():
            caller_lvl = job_perms.get(p)
            if lvl == "write" and caller_lvl != "write":
                out.append(f"{label}: job '{jname}' grants {p}={caller_lvl!r}, but {callee_name} requires 'write'")
    return out

for fname, doc in kit.items():
    check_workflow_doc(f"build-kit/{fname}", doc)

# Self-test: ensure check_caller_doc catches the exact bare boolean `inputs.force-rebuild` regression
bad_caller = yaml.safe_load("""
on:
  push: {}
  workflow_dispatch:
    inputs:
      force-rebuild:
        type: boolean
        default: false
jobs:
  deb-repo:
    permissions:
      contents: write
      id-token: write
      attestations: write
    uses: Akaere-s-Packages/workflow-build-kit/.github/workflows/deb-repo.yml@main
    with:
      force-rebuild: ${{ inputs.force-rebuild }}
""")
if not check_caller_doc("synthetic-bad-caller", bad_caller, kit):
    errors.append("validator self-test failed to flag bare inputs.force-rebuild on push+workflow_dispatch caller")

# Also validate sibling Registry / Packages-Registry workflows when checked out nearby
for cand in [
    os.environ.get("REGISTRY_ROOT", ""),
    os.path.join(os.path.dirname(kit_root), "Packages-Registry"),
    os.path.join(os.path.dirname(kit_root), "Registry"),
]:
    if cand and os.path.isdir(os.path.join(cand, ".github/workflows")):
        for p in sorted(glob.glob(os.path.join(cand, ".github/workflows/*.yml"))):
            with open(p) as f:
                doc = yaml.safe_load(f)
            lbl = f"Registry/{os.path.basename(p)}"
            check_workflow_doc(lbl, doc)
            errors.extend(check_caller_doc(lbl, doc, kit))
        break

if errors:
    for e in errors:
        print("FAIL:", e, file=sys.stderr)
    sys.exit(1)
PY
fi

if command -v shellcheck >/dev/null 2>&1; then
  (cd "$repo_root/backends/deb" && shellcheck -x ./*.sh)
  tmp_sc="$(mktemp -d)"
  mkdir -p "$tmp_sc/deb/packages/demo"
  cp "$repo_root/backends/deb/.shellcheckrc" "$tmp_sc/deb/.shellcheckrc"
  cat > "$tmp_sc/deb/packages/demo/package.sh" <<'EOF'
# shellcheck shell=bash
ARCHS=(amd64 arm64)
BRANCHES=("*")
RELEASE=1
TEST_CMD='out=$(demo --version); echo "$out" | grep -q 1.0'
prepare() { :; }
EOF
  (cd "$tmp_sc/deb" && shellcheck -x packages/*/*.sh)
  rm -rf "$tmp_sc"
fi

echo "workflow context checks passed"
