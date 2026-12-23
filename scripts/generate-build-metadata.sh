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
IPV4_RE = re.compile(
    r"(?<![0-9])(?<![0-9]\.)(?:(?:25[0-5]|2[0-4][0-9]|1?[0-9]?[0-9])\.){3}"
    r"(?:25[0-5]|2[0-4][0-9]|1?[0-9]?[0-9])(?![0-9])(?!\.[0-9])"
)
LOCAL_PATH_RE = re.compile(
    r"(?:(?<=^)|(?<=[\s(\"'`=:,;]))(?:/(?:Users|home|private|var|tmp|Volumes)/[^\s)\"'`,;]+|[A-Za-z]:\\[^\s)\"'`,;]+)"
)
CREDENTIAL_ASSIGN_RE = re.compile(
    r"(?i)\b(password|passphrase|passwd|secret|token|api[_-]?key|psk)\b(\s*[:=]\s*)([^\s,;\"']+|\"[^\"]*\"|'[^']*')"
)
ALERT_MARKER_RE = re.compile(r"^\[!(?:NOTE|TIP|IMPORTANT|WARNING|CAUTION)\]\s*$", re.IGNORECASE)
TRAILING_PR_RE = re.compile(r"\s*\(#([0-9]{1,10})\)\s*$")
MD_LINK_RE = re.compile(r"\[([^\]]+)\]\([^)]+\)")
MD_BOLD_RE = re.compile(r"\*\*([^*]+)\*\*")
RELEASE_HEADER_RE = re.compile(r"^## \[([^\]]+)\](?:\s*-\s*([0-9]{4}-[0-9]{2}-[0-9]{2}))?\s*$")
DEFAULT_REPOSITORY = "littledog-inds/stagecam"
MAX_RECENT_COMMITS = 25
MAX_CHANGELOG_RELEASES = 6
MAX_CHANGELOG_SECTIONS = 8
MAX_CHANGELOG_ITEMS = 25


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

def sanitize_prose(value: Optional[str], max_len: int = 2000) -> Optional[str]:
    if not value:
        return None
    cleaned = "".join(ch for ch in value if 0x20 <= ord(ch) != 0x7F).strip()
    if not cleaned:
        return None
    cleaned = MD_LINK_RE.sub(r"\1", cleaned)
    cleaned = MD_BOLD_RE.sub(r"\1", cleaned)
    cleaned = cleaned.replace("`", "")
    cleaned = CREDENTIAL_ASSIGN_RE.sub(r"\1\2[redacted]", cleaned)
    cleaned = LOCAL_PATH_RE.sub("[redacted-path]", cleaned)
    cleaned = IPV4_RE.sub("[redacted-ip]", cleaned)
    cleaned = re.sub(r"\s+", " ", cleaned).strip()
    if not cleaned:
        return None
    return cleaned[:max_len]


def collect_recent_commits() -> tuple[Optional[str], list[dict]]:
    if not in_own_git_repo:
        return None, []

    # Determine the baseline release tag so tagged builds still show changes since the previous tag.
    exact_tag = run_own_git("describe", "--tags", "--exact-match", "HEAD")
    if exact_tag:
        last_tag_raw = run_own_git("describe", "--tags", "--abbrev=0", "--match", "v*", "HEAD^")
        if not last_tag_raw:
            last_tag_raw = run_own_git("describe", "--tags", "--abbrev=0", "HEAD^")
    else:
        last_tag_raw = run_own_git("describe", "--tags", "--abbrev=0", "--match", "v*")
        if not last_tag_raw:
            last_tag_raw = run_own_git("describe", "--tags", "--abbrev=0")

    last_release_tag = sanitize_text(last_tag_raw, max_len=64)
    log_range = f"{last_release_tag}..HEAD" if last_release_tag else "HEAD"

    raw_log = run_own_git(
        "log",
        "--first-parent",
        f"-n{MAX_RECENT_COMMITS}",
        "--format=%H%x1f%h%x1f%ct%x1f%s%x1e",
        log_range,
    )
    if not raw_log and last_release_tag:
        # Fallback if the tag range returned no commits (e.g. shallow clone).
        raw_log = run_own_git(
            "log",
            "--first-parent",
            f"-n{MAX_RECENT_COMMITS}",
            "--format=%H%x1f%h%x1f%ct%x1f%s%x1e",
            "HEAD",
        )
    if not raw_log:
        return last_release_tag, []

    commits: list[dict] = []
    for record in raw_log.split("\x1e"):
        record = record.strip()
        if not record:
            continue
        parts = record.split("\x1f")
        if len(parts) != 4:
            continue
        full_sha_raw, short_sha_raw, ts_raw, subject_raw = parts
        full_sha_raw = full_sha_raw.strip()
        short_sha_raw = short_sha_raw.strip()
        if not FULL_SHA_RE.fullmatch(full_sha_raw):
            continue
        full_sha = full_sha_raw.lower()
        short_sha = short_sha_raw.lower() if SHORT_SHA_RE.fullmatch(short_sha_raw) else full_sha[:7]

        date_utc = ""
        if DIGITS_RE.fullmatch(ts_raw.strip()):
            try:
                dt = datetime.datetime.fromtimestamp(int(ts_raw.strip()), tz=datetime.timezone.utc)
                date_utc = dt.strftime("%Y-%m-%d")
            except (ValueError, OverflowError, OSError):
                date_utc = ""

        pr_number: Optional[str] = None
        pr_match = TRAILING_PR_RE.search(subject_raw)
        if pr_match:
            pr_number = sanitize_digits(pr_match.group(1), max_len=10)
            subject_raw = subject_raw[: pr_match.start()]

        subject = sanitize_prose(subject_raw, max_len=160)
        if not subject:
            continue

        commits.append(
            {
                "dateUTC": date_utc,
                "fullSHA": full_sha,
                "prNumber": pr_number,
                "shortSHA": short_sha,
                "subject": subject,
            }
        )
        if len(commits) >= MAX_RECENT_COMMITS:
            break

    return last_release_tag, commits


def parse_changelog(changelog_path: str) -> list[dict]:
    if not os.path.isfile(changelog_path):
        return []
    try:
        with open(changelog_path, "r", encoding="utf-8") as fh:
            lines = fh.readlines()
    except OSError:
        return []

    releases: list[dict] = []
    current_release: Optional[dict] = None
    current_section: Optional[dict] = None
    summary_lines: list[str] = []

    def finalize_release() -> None:
        nonlocal current_release, current_section, summary_lines
        if current_release is None:
            return
        if (
            current_section
            and current_section["items"]
            and len(current_release["sections"]) < MAX_CHANGELOG_SECTIONS
        ):
            current_release["sections"].append(current_section)
        if summary_lines:
            joined = sanitize_prose(" ".join(summary_lines), max_len=1000)
            current_release["summary"] = joined
        if current_release["summary"] or current_release["sections"]:
            releases.append(current_release)
        current_release = None
        current_section = None
        summary_lines = []

    for raw_line in lines:
        line = raw_line.rstrip("\r\n")
        stripped = line.strip()

        # Stop before footer compare links like `[Unreleased]: https://...`
        if re.match(r"^\[[^\]]+\]:\s*https?://", stripped):
            break

        header_match = RELEASE_HEADER_RE.match(stripped)
        if header_match:
            finalize_release()
            if len(releases) >= MAX_CHANGELOG_RELEASES:
                break
            version = sanitize_text(header_match.group(1), max_len=40)
            date_str = sanitize_text(header_match.group(2), max_len=20)
            if not version:
                continue
            current_release = {
                "date": date_str,
                "sections": [],
                "summary": None,
                "version": version,
            }
            continue

        if current_release is None:
            continue

        if stripped.startswith("### "):
            if current_section and current_section["items"]:
                if len(current_release["sections"]) < MAX_CHANGELOG_SECTIONS:
                    current_release["sections"].append(current_section)
            title = sanitize_text(stripped[4:], max_len=40)
            current_section = {"items": [], "title": title} if title else None
            continue

        if current_section is not None:
            if stripped.startswith("- ") or stripped.startswith("* "):
                if len(current_section["items"]) < MAX_CHANGELOG_ITEMS:
                    item = sanitize_prose(stripped[2:], max_len=2000)
                    if item:
                        current_section["items"].append(item)
            elif stripped and current_section["items"] and (line.startswith("  ") or line.startswith("\t")):
                # Continuation line of previous bullet
                merged = sanitize_prose(f"{current_section['items'][-1]} {stripped}", max_len=2000)
                if merged:
                    current_section["items"][-1] = merged
        else:
            # Optional summary paragraph and migration warnings (e.g. `> [!IMPORTANT]` body) before the first `### ` section.
            if not stripped:
                continue
            if stripped.startswith(">"):
                quote_body = stripped.lstrip(">").strip()
                if not quote_body or ALERT_MARKER_RE.match(quote_body):
                    continue
                summary_lines.append(quote_body)
            else:
                summary_lines.append(stripped)

    finalize_release()
    return releases[:MAX_CHANGELOG_RELEASES]


# 6. Non-secret change history (recent commits since last tag + CHANGELOG.md releases)
last_release_tag, recent_commits = collect_recent_commits()
changelog_releases = parse_changelog(os.path.join(repo_root, "CHANGELOG.md"))

metadata = {
    "buildSource": build_source,
    "buildTimestampUTC": build_timestamp_utc,
    "changelogReleases": changelog_releases,
    "gitBranch": git_branch,
    "gitCommitFull": git_commit_full,
    "gitCommitShort": git_commit_short,
    "gitDirty": git_dirty,
    "githubRepository": github_repository,
    "githubRunID": github_run_id,
    "githubRunNumber": github_run_number,
    "githubWorkflow": github_workflow,
    "lastReleaseTag": last_release_tag,
    "recentCommits": recent_commits,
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
