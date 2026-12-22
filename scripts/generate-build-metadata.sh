#!/usr/bin/env bash
# Generates non-secret Git and GitHub Actions build metadata JSON into the compiled app bundle
# (or an explicit output path passed as $1). Never modifies tracked git files and never embeds
# local usernames, hostnames, absolute paths, Team IDs, or secrets.
#
# Usage:
#   scripts/generate-build-metadata.sh [output_json_path]
set -euo pipefail

repo_root="$(cd "$(dirname "$0")/.." && pwd)"

if [[ $# -ge 1 && -n "${1:-}" ]]; then
  output_path="$1"
elif [[ -n "${TARGET_BUILD_DIR:-}" && -n "${UNLOCALIZED_RESOURCES_FOLDER_PATH:-}" ]]; then
  output_path="${TARGET_BUILD_DIR}/${UNLOCALIZED_RESOURCES_FOLDER_PATH}/BuildMetadata.json"
else
  echo "generate-build-metadata: pass an output path or run from an Xcode build phase" >&2
  exit 1
fi

mkdir -p "$(dirname "$output_path")"

python3 - "$repo_root" "$output_path" <<'PY'
import datetime
import json
import os
import re
import subprocess
import sys
import tempfile
from typing import Optional

repo_root = sys.argv[1]
output_path = sys.argv[2]

FULL_SHA_RE = re.compile(r"^[0-9a-fA-F]{40}$")
SHORT_SHA_RE = re.compile(r"^[0-9a-fA-F]{7,40}$")
DIGITS_RE = re.compile(r"^[0-9]{1,30}$")
OWNER_RE = re.compile(r"^[A-Za-z0-9](?:[A-Za-z0-9-]{0,37}[A-Za-z0-9])?$")
REPO_RE = re.compile(r"^[A-Za-z0-9._-]{1,100}$")
DEFAULT_REPOSITORY = "littledog-inds/stagecam"


def run_git(*args: str) -> Optional[str]:
    try:
        proc = subprocess.run(
            ["git", "-C", repo_root, *args],
            capture_output=True,
            text=True,
            timeout=5,
            check=False,
        )
    except (OSError, subprocess.TimeoutExpired):
        return None
    if proc.returncode != 0:
        return None
    return proc.stdout.strip()


def get_env(primary: str, fallback: str) -> Optional[str]:
    val = os.environ.get(primary)
    if val is not None and val.strip():
        return val
    return os.environ.get(fallback)


# Verify git's worktree root is repo_root itself so a source archive extracted inside an
# unrelated parent repository never embeds that parent repository's commit/branch/dirty state.
git_toplevel = run_git("rev-parse", "--show-toplevel")
in_own_git_repo = (
    git_toplevel is not None
    and os.path.realpath(git_toplevel) == os.path.realpath(repo_root)
)


def run_own_git(*args: str) -> Optional[str]:
    if not in_own_git_repo:
        return None
    return run_git(*args)


def sanitize_text(value: Optional[str], max_len: int = 128) -> Optional[str]:
    if not value:
        return None
    cleaned = "".join(ch for ch in value if 0x20 <= ord(ch) != 0x7F).strip()
    if not cleaned:
        return None
    # Guard against accidental local absolute path leakage.
    if cleaned.startswith("/") or cleaned.startswith("~") or re.match(r"^[A-Za-z]:[\\/]", cleaned):
        return None
    return cleaned[:max_len]


def sanitize_repository(value: Optional[str]) -> str:
    if not value:
        return DEFAULT_REPOSITORY
    candidate = value.strip()
    parts = candidate.split("/")
    if len(parts) != 2:
        return DEFAULT_REPOSITORY
    owner, repo = parts
    if not OWNER_RE.fullmatch(owner):
        return DEFAULT_REPOSITORY
    if not REPO_RE.fullmatch(repo) or repo in {".", ".."} or ".." in repo:
        return DEFAULT_REPOSITORY
    return f"{owner}/{repo}"


def sanitize_digits(value: Optional[str], max_len: int = 30) -> Optional[str]:
    if not value:
        return None
    candidate = value.strip()
    if len(candidate) > max_len or not DIGITS_RE.fullmatch(candidate):
        return None
    return candidate


# 1. Commit SHA (prefer validated GITHUB_SHA, else local git HEAD)
env_sha = (get_env("STAGECAM_GITHUB_SHA", "GITHUB_SHA") or "").strip()
git_commit_full: Optional[str] = None
git_commit_short: Optional[str] = None

if FULL_SHA_RE.fullmatch(env_sha):
    git_commit_full = env_sha.lower()
    resolved_short = run_own_git("rev-parse", "--short", git_commit_full)
    if resolved_short and SHORT_SHA_RE.fullmatch(resolved_short):
        git_commit_short = resolved_short.lower()
    else:
        git_commit_short = git_commit_full[:7]
else:
    head_full = run_own_git("rev-parse", "--verify", "HEAD")
    if head_full and FULL_SHA_RE.fullmatch(head_full):
        git_commit_full = head_full.lower()
    head_short = run_own_git("rev-parse", "--short", "HEAD")
    if head_short and SHORT_SHA_RE.fullmatch(head_short):
        git_commit_short = head_short.lower()
    elif git_commit_full:
        git_commit_short = git_commit_full[:7]

# 2. Branch or exact tag (prefer GITHUB_REF_NAME, else git symbolic-ref / describe, else "detached")
git_branch = sanitize_text(get_env("STAGECAM_GITHUB_REF_NAME", "GITHUB_REF_NAME"), max_len=128)
if not git_branch:
    git_branch = sanitize_text(run_own_git("symbolic-ref", "--short", "-q", "HEAD"), max_len=128)
if not git_branch:
    git_branch = sanitize_text(run_own_git("describe", "--tags", "--exact-match", "HEAD"), max_len=128)
if not git_branch:
    git_branch = "detached"

# 3. Working-tree dirty state (tracked changes + untracked build inputs under App/StageCamKit/Config/etc.;
# always false in clean CI checkouts)
is_github_actions = (get_env("STAGECAM_GITHUB_ACTIONS", "GITHUB_ACTIONS") or "").strip().lower() == "true"
tracked_porcelain = run_own_git("status", "--porcelain", "--untracked-files=no")
untracked_inputs = run_own_git(
    "status",
    "--porcelain",
    "--untracked-files=normal",
    "--",
    "App",
    "Config",
    "StageCamKit",
    "StageCam.xcodeproj",
    "scripts",
)
git_dirty = bool(tracked_porcelain) or bool(untracked_inputs)

# 4. UTC build timestamp (ISO-8601; supports numeric SOURCE_DATE_EPOCH for reproducible builds)
epoch_raw = (get_env("STAGECAM_SOURCE_DATE_EPOCH", "SOURCE_DATE_EPOCH") or "").strip()
now_utc: Optional[datetime.datetime] = None
if epoch_raw and DIGITS_RE.fullmatch(epoch_raw):
    try:
        now_utc = datetime.datetime.fromtimestamp(int(epoch_raw), tz=datetime.timezone.utc)
    except (ValueError, OverflowError, OSError):
        now_utc = None
if now_utc is None:
    now_utc = datetime.datetime.now(datetime.timezone.utc)
build_timestamp_utc = now_utc.strftime("%Y-%m-%dT%H:%M:%SZ")

# 5. Non-secret GitHub Actions metadata
github_repository = sanitize_repository(get_env("STAGECAM_GITHUB_REPOSITORY", "GITHUB_REPOSITORY"))
github_run_number = sanitize_digits(get_env("STAGECAM_GITHUB_RUN_NUMBER", "GITHUB_RUN_NUMBER"), max_len=20)
github_run_id = sanitize_digits(get_env("STAGECAM_GITHUB_RUN_ID", "GITHUB_RUN_ID"), max_len=30)
github_workflow = sanitize_text(get_env("STAGECAM_GITHUB_WORKFLOW", "GITHUB_WORKFLOW"), max_len=120)
build_source = "github-actions" if is_github_actions else "local"

metadata = {
    "buildSource": build_source,
    "buildTimestampUTC": build_timestamp_utc,
    "gitBranch": git_branch,
    "gitCommitFull": git_commit_full,
    "gitCommitShort": git_commit_short,
    "gitDirty": git_dirty,
    "githubRepository": github_repository,
    "githubRunID": github_run_id,
    "githubRunNumber": github_run_number,
    "githubWorkflow": github_workflow,
}

payload = json.dumps(metadata, indent=2, sort_keys=True) + "\n"

# Atomic write in destination directory so concurrent/interrupted builds never see partial JSON.
out_dir = os.path.dirname(os.path.abspath(output_path))
fd, tmp_path = tempfile.mkstemp(prefix=".BuildMetadata.", suffix=".tmp", dir=out_dir)
try:
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        fh.write(payload)
    os.replace(tmp_path, output_path)
except Exception:
    try:
        os.unlink(tmp_path)
    except OSError:
        pass
    raise
PY
