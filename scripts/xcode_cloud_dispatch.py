#!/usr/bin/env python3
"""Dispatch trusted Muesli CI / Merge Queue runs to Xcode Cloud and report status.

Runs exclusively from refs/heads/main inside the protected `xcode-cloud-dispatch`
GitHub environment. Never checks out or executes pull request code.
"""

from __future__ import annotations

import base64
from dataclasses import dataclass
import json
import os
import re
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
from typing import Any, Callable

REPOSITORY = "Muesli-HQ/muesli"
MAINTAINER = "pHequals7"
WORKFLOW_PATH = ".github/workflows/ci.yml"
WAITING_JOB_NAME = "macOS build and tests (Xcode Cloud)"
STATUS_CONTEXT = "Xcode Cloud runner result"
STATUS_CREATOR = "github-actions[bot]"
ASC_BASE_URL = "https://api.appstoreconnect.apple.com"
GH_BASE_URL = "https://api.github.com"

SHA_RE = re.compile(r"^[0-9a-f]{40}$")
RUN_ID_RE = re.compile(r"^[0-9]+$")
QUEUE_BRANCH_RE = re.compile(r"^gh-readonly-queue/main/[A-Za-z0-9._/-]+$")
VERIFY_STEP_RE = re.compile(r"^Verify merge ([0-9a-f]{40})(?: \((release|debug)\))?$")
TRANSIENT_HTTP_STATUSES = (429, 500, 502, 503, 504)

JOB_WAIT_POLLS = 40
QUEUED_JOB_WAIT_POLLS = 120
JOB_WAIT_INTERVAL_SECONDS = 10
GIT_REF_SYNC_POLLS = 36
GIT_REF_SYNC_INTERVAL_SECONDS = 5
TRIGGER_RETRY_ATTEMPTS = 3
BUILD_POLLS = 264
BUILD_POLL_INTERVAL_SECONDS = 20
CANCEL_CHECK_EVERY = 3
MAX_GIT_REF_PAGES = 50
HTTP_TIMEOUT_SECONDS = 30
HTTP_RETRY_ATTEMPTS = 4
JWT_TTL_SECONDS = 900
JWT_REFRESH_MARGIN_SECONDS = 120


class DispatchError(RuntimeError):
    """Raised when an eligible dispatch fails closed."""


class HttpError(RuntimeError):
    """HTTP response error with parsed status code, body, and optional Retry-After."""

    def __init__(
        self,
        status: int,
        url: str,
        body: str,
        retry_after: float | None = None,
    ) -> None:
        super().__init__(f"HTTP {status} for {url}: {body[:500]}")
        self.status = status
        self.url = url
        self.body = body
        self.retry_after = retry_after


def _b64url(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode("ascii")


def _read_der_length(data: bytes, offset: int) -> tuple[int, int]:
    if offset >= len(data):
        raise ValueError("Truncated ASN.1 DER length")
    first = data[offset]
    offset += 1
    if first < 0x80:
        return first, offset
    count = first & 0x7F
    if count == 0 or count > 4 or offset + count > len(data):
        raise ValueError("Unsupported or truncated ASN.1 DER length")
    length = int.from_bytes(data[offset : offset + count], "big")
    if length < 0x80:
        raise ValueError("Non-canonical ASN.1 DER length")
    return length, offset + count


def _read_der_integer(data: bytes, offset: int) -> tuple[int, int]:
    if offset >= len(data) or data[offset] != 0x02:
        raise ValueError("Expected ASN.1 DER INTEGER tag")
    length, offset = _read_der_length(data, offset + 1)
    if length == 0 or offset + length > len(data):
        raise ValueError("Invalid ASN.1 DER INTEGER length")
    raw = data[offset : offset + length]
    if raw[0] & 0x80:
        raise ValueError("Negative ASN.1 DER INTEGER is invalid for ECDSA signature")
    if length > 1 and raw[0] == 0x00 and not (raw[1] & 0x80):
        raise ValueError("Non-canonical ASN.1 DER INTEGER padding")
    return int.from_bytes(raw, "big"), offset + length


def der_ecdsa_to_p1363(der: bytes, coordinate_size: int = 32) -> bytes:
    """Convert an ASN.1 DER ECDSA signature to fixed-width raw r || s bytes."""
    if not der or der[0] != 0x30:
        raise ValueError("Expected ASN.1 DER SEQUENCE tag")
    seq_len, offset = _read_der_length(der, 1)
    seq_end = offset + seq_len
    if seq_end != len(der):
        raise ValueError("Trailing bytes or length mismatch in ASN.1 DER SEQUENCE")
    r_val, offset = _read_der_integer(der, offset)
    s_val, offset = _read_der_integer(der, offset)
    if offset != seq_end:
        raise ValueError("Unexpected trailing elements in ASN.1 DER SEQUENCE")
    try:
        r_bytes = r_val.to_bytes(coordinate_size, "big")
        s_bytes = s_val.to_bytes(coordinate_size, "big")
    except OverflowError as exc:
        raise ValueError("ECDSA signature integer exceeds coordinate width") from exc
    return r_bytes + s_bytes


def sign_asc_jwt(
    key_id: str,
    issuer_id: str,
    private_key_pem: str,
    now: int | None = None,
    ttl_seconds: int = JWT_TTL_SECONDS,
) -> tuple[str, int]:
    """Create an ES256 App Store Connect JWT using the openssl CLI.

    Returns (token, expiration_epoch_seconds).
    """
    if not key_id or not issuer_id or not private_key_pem:
        raise ValueError("key_id, issuer_id, and private_key_pem are required")
    if ttl_seconds <= 0 or ttl_seconds > 1200:
        raise ValueError("ttl_seconds must be between 1 and 1200 for App Store Connect")
    issued_at = int(time.time()) if now is None else int(now)
    expires_at = issued_at + ttl_seconds
    header = {"alg": "ES256", "kid": key_id, "typ": "JWT"}
    payload = {
        "iss": issuer_id,
        "iat": issued_at,
        "exp": expires_at,
        "aud": "appstoreconnect-v1",
    }
    signing_input = (
        f"{_b64url(json.dumps(header, separators=(',', ':')).encode('utf-8'))}."
        f"{_b64url(json.dumps(payload, separators=(',', ':')).encode('utf-8'))}"
    ).encode("ascii")

    normalized_pem = private_key_pem.replace("\r\n", "\n").replace("\r", "\n")
    if not normalized_pem.endswith("\n"):
        normalized_pem += "\n"

    fd, key_path = tempfile.mkstemp(prefix="asc-key-", suffix=".p8")
    try:
        os.fchmod(fd, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            handle.write(normalized_pem)
        proc = subprocess.run(
            ["openssl", "dgst", "-sha256", "-sign", key_path],
            input=signing_input,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            check=False,
        )
        if proc.returncode != 0:
            err = proc.stderr.decode("utf-8", errors="replace").strip()
            raise RuntimeError(f"openssl signing failed (exit {proc.returncode}): {err}")
        raw_sig = der_ecdsa_to_p1363(proc.stdout, coordinate_size=32)
    finally:
        try:
            os.unlink(key_path)
        except OSError:
            pass

    token = f"{signing_input.decode('ascii')}.{_b64url(raw_sig)}"
    return token, expires_at


def _parse_retry_after(headers: Any) -> float | None:
    raw = headers.get("Retry-After") if headers is not None else None
    if raw:
        try:
            delay = float(raw.strip())
            if delay >= 0:
                return min(delay, 60.0)
        except ValueError:
            pass
    return None


def _retry_after_seconds(headers: Any, default_delay: float) -> float:
    parsed = _parse_retry_after(headers)
    return parsed if parsed is not None else default_delay


def _http_json(
    method: str,
    url: str,
    headers: dict[str, str],
    payload: dict[str, Any] | None = None,
    sleep_fn: Callable[[float], None] = time.sleep,
    retry_on_error: bool = True,
) -> dict[str, Any] | list[Any] | None:
    data = json.dumps(payload).encode("utf-8") if payload is not None else None
    req_headers = dict(headers)
    if data is not None:
        req_headers["Content-Type"] = "application/json"

    attempts = HTTP_RETRY_ATTEMPTS if retry_on_error else 1
    for attempt in range(attempts):
        request = urllib.request.Request(url, data=data, headers=req_headers, method=method)
        try:
            with urllib.request.urlopen(request, timeout=HTTP_TIMEOUT_SECONDS) as response:
                raw = response.read()
                if not raw:
                    return None
                return json.loads(raw.decode("utf-8"))
        except urllib.error.HTTPError as exc:
            body = exc.read().decode("utf-8", errors="replace")
            retry_after = _parse_retry_after(exc.headers)
            if exc.code in TRANSIENT_HTTP_STATUSES and attempt + 1 < attempts:
                delay = retry_after if retry_after is not None else float(2 ** attempt)
                sleep_fn(delay)
                continue
            raise HttpError(exc.code, url, body, retry_after=retry_after) from exc
        except urllib.error.URLError as exc:
            if attempt + 1 < attempts:
                sleep_fn(float(2 ** attempt))
                continue
            raise DispatchError(f"Network error calling {url}: {exc}") from exc
    raise DispatchError(f"Exhausted HTTP retries for {url}")


def _encode_ref_path(branch: str) -> str:
    return urllib.parse.quote(branch, safe="/")


class GitHubClient:
    def __init__(
        self,
        token: str,
        repo: str = REPOSITORY,
        base_url: str = GH_BASE_URL,
        sleep_fn: Callable[[float], None] = time.sleep,
    ) -> None:
        self._token = token
        self._repo = repo
        self._base_url = base_url.rstrip("/")
        self._sleep = sleep_fn

    def _request(
        self,
        method: str,
        path: str,
        payload: dict[str, Any] | None = None,
    ) -> Any:
        headers = {
            "Authorization": f"Bearer {self._token}",
            "Accept": "application/vnd.github+json",
            "X-GitHub-Api-Version": "2022-11-28",
            "User-Agent": "muesli-xcode-cloud-dispatch",
        }
        return _http_json(method, f"{self._base_url}{path}", headers, payload, self._sleep)

    def get_run(self, run_id: str) -> dict[str, Any]:
        return self._request("GET", f"/repos/{self._repo}/actions/runs/{run_id}")

    def get_pull(self, pr_number: int) -> dict[str, Any]:
        return self._request("GET", f"/repos/{self._repo}/pulls/{pr_number}")

    def list_attempt_jobs(self, run_id: str, attempt: int) -> list[dict[str, Any]]:
        data = self._request(
            "GET",
            f"/repos/{self._repo}/actions/runs/{run_id}/attempts/{attempt}/jobs?per_page=100",
        )
        return list((data or {}).get("jobs") or [])

    def get_commit(self, sha: str) -> dict[str, Any]:
        return self._request("GET", f"/repos/{self._repo}/git/commits/{sha}")

    def get_ref_sha(self, ref_suffix: str) -> str:
        encoded = _encode_ref_path(ref_suffix)
        data = self._request("GET", f"/repos/{self._repo}/git/ref/{encoded}")
        return str(data["object"]["sha"])

    def create_ref(self, canonical_ref: str, sha: str) -> None:
        self._request(
            "POST",
            f"/repos/{self._repo}/git/refs",
            payload={"ref": canonical_ref, "sha": sha},
        )

    def delete_ref(self, branch: str) -> None:
        encoded = _encode_ref_path(branch)
        try:
            self._request("DELETE", f"/repos/{self._repo}/git/refs/heads/{encoded}")
        except HttpError as exc:
            if exc.status in (404, 422):
                return
            raise

    def post_status(
        self,
        sha: str,
        state: str,
        context: str,
        target_url: str,
        description: str = "",
    ) -> None:
        payload: dict[str, Any] = {
            "state": state,
            "context": context,
            "target_url": target_url,
        }
        if description:
            payload["description"] = description[:140]
        self._request("POST", f"/repos/{self._repo}/statuses/{sha}", payload=payload)


class AscClient:
    def __init__(
        self,
        key_id: str,
        issuer_id: str,
        private_key_pem: str,
        base_url: str = ASC_BASE_URL,
        time_fn: Callable[[], float] = time.time,
        sleep_fn: Callable[[float], None] = time.sleep,
        signer: Callable[..., tuple[str, int]] = sign_asc_jwt,
    ) -> None:
        self._key_id = key_id
        self._issuer_id = issuer_id
        self._private_key_pem = private_key_pem
        self._base_url = base_url.rstrip("/")
        self._time = time_fn
        self._sleep = sleep_fn
        self._signer = signer
        self._token: str | None = None
        self._token_exp: int = 0

    def _bearer_token(self) -> str:
        now = int(self._time())
        if self._token is None or now >= self._token_exp - JWT_REFRESH_MARGIN_SECONDS:
            self._token, self._token_exp = self._signer(
                self._key_id,
                self._issuer_id,
                self._private_key_pem,
                now=now,
                ttl_seconds=JWT_TTL_SECONDS,
            )
        return self._token

    def _request(
        self,
        method: str,
        path_or_url: str,
        payload: dict[str, Any] | None = None,
        retry_on_error: bool = True,
    ) -> Any:
        url = (
            path_or_url
            if path_or_url.startswith("http://") or path_or_url.startswith("https://")
            else f"{self._base_url}{path_or_url}"
        )
        headers = {
            "Authorization": f"Bearer {self._bearer_token()}",
            "Accept": "application/json",
            "User-Agent": "muesli-xcode-cloud-dispatch",
        }
        return _http_json(
            method, url, headers, payload, self._sleep, retry_on_error=retry_on_error
        )

    def get_workflow_repository_id(self, workflow_id: str) -> str:
        data = self._request("GET", f"/v1/ciWorkflows/{workflow_id}/repository")
        repo_id = ((data or {}).get("data") or {}).get("id")
        if not repo_id:
            raise DispatchError(f"Xcode Cloud workflow {workflow_id} has no associated repository")
        return str(repo_id)

    def list_workflow_build_runs(self, workflow_id: str, limit: int = 50) -> dict[str, Any]:
        return self._request(
            "GET",
            f"/v1/ciWorkflows/{workflow_id}/buildRuns?include=sourceBranchOrTag&limit={limit}",
        ) or {}

    def find_git_reference_id(self, repository_id: str, canonical_ref: str) -> str | None:
        url: str | None = (
            f"/v1/scmRepositories/{repository_id}/gitReferences"
            "?limit=200&fields[scmGitReferences]=name,canonicalName,kind,isDeleted"
        )
        for _ in range(MAX_GIT_REF_PAGES):
            if not url:
                return None
            page = self._request("GET", url) or {}
            for item in page.get("data") or []:
                attrs = item.get("attributes") or {}
                if (
                    attrs.get("canonicalName") == canonical_ref
                    and not attrs.get("isDeleted", False)
                ):
                    return str(item["id"])
            next_link = (page.get("links") or {}).get("next")
            url = str(next_link) if next_link else None
        raise DispatchError(
            f"Exceeded {MAX_GIT_REF_PAGES} pages searching gitReferences for {canonical_ref}"
        )

    def trigger_build_run(self, workflow_id: str, git_reference_id: str) -> dict[str, Any]:
        payload = {
            "data": {
                "type": "ciBuildRuns",
                "relationships": {
                    "workflow": {"data": {"type": "ciWorkflows", "id": workflow_id}},
                    "sourceBranchOrTag": {
                        "data": {"type": "scmGitReferences", "id": git_reference_id}
                    },
                },
            }
        }
        # Never blindly retry POST /v1/ciBuildRuns; caller checks existing runs first.
        return self._request("POST", "/v1/ciBuildRuns", payload=payload, retry_on_error=False) or {}

    def get_build_run(self, build_run_id: str) -> dict[str, Any]:
        return self._request("GET", f"/v1/ciBuildRuns/{build_run_id}") or {}

    def get_build_run_actions(self, build_run_id: str) -> list[dict[str, Any]]:
        data = self._request("GET", f"/v1/ciBuildRuns/{build_run_id}/actions") or {}
        return list(data.get("data") or [])


@dataclass(frozen=True)
class DispatchConfig:
    repo: str
    server_url: str
    run_id: str
    m5_ci_enabled: bool
    m5_merge_queue_enabled: bool
    xcode_cloud_merge_queue_enabled: bool
    asc_key_id: str
    asc_issuer_id: str
    asc_private_key: str
    workflow_id: str
    repository_id: str = ""

    @classmethod
    def from_env(cls, env: dict[str, str] | None = None) -> "DispatchConfig":
        source = os.environ if env is None else env
        return cls(
            repo=source.get("GITHUB_REPOSITORY", REPOSITORY),
            server_url=source.get("GITHUB_SERVER_URL", "https://github.com").rstrip("/"),
            run_id=source.get("RUN", "").strip(),
            m5_ci_enabled=_env_bool(source.get("M5_CI_ENABLED")),
            m5_merge_queue_enabled=_env_bool(source.get("M5_MERGE_QUEUE_ENABLED")),
            xcode_cloud_merge_queue_enabled=_env_bool(
                source.get("XCODE_CLOUD_MERGE_QUEUE_ENABLED")
            ),
            asc_key_id=source.get("ASC_KEY_ID", "").strip(),
            asc_issuer_id=source.get("ASC_ISSUER_ID", "").strip(),
            asc_private_key=source.get("ASC_PRIVATE_KEY", ""),
            workflow_id=source.get("XCODE_CLOUD_WORKFLOW_ID", "").strip(),
            repository_id=source.get("XCODE_CLOUD_REPOSITORY_ID", "").strip(),
        )


def _env_bool(raw: str | None) -> bool:
    return (raw or "").strip().lower() == "true"


def _find_waiting_job(jobs: list[dict[str, Any]]) -> tuple[str, str] | None:
    """Return (status, revision_step_name) for the Xcode Cloud waiting job."""
    for job in jobs:
        if job.get("name") == WAITING_JOB_NAME:
            status = str(job.get("status") or "")
            step_name = ""
            for step in job.get("steps") or []:
                name = str(step.get("name") or "")
                if name.startswith("Verify merge "):
                    step_name = name
                    break
            return status, step_name
    return None


def _find_existing_build_run(
    build_runs_payload: dict[str, Any],
    canonical_ref: str,
    merge_sha: str,
) -> dict[str, Any] | None:
    included_refs: dict[str, dict[str, Any]] = {}
    for item in build_runs_payload.get("included") or []:
        if item.get("type") == "scmGitReferences":
            included_refs[str(item.get("id"))] = item.get("attributes") or {}

    for run in build_runs_payload.get("data") or []:
        rel = ((run.get("relationships") or {}).get("sourceBranchOrTag") or {}).get("data")
        if not rel:
            continue
        ref_attrs = included_refs.get(str(rel.get("id")))
        if not ref_attrs or ref_attrs.get("canonicalName") != canonical_ref:
            continue
        source_commit = ((run.get("attributes") or {}).get("sourceCommit") or {}).get("commitSha")
        if source_commit and str(source_commit) != merge_sha:
            raise DispatchError(
                f"Existing Xcode Cloud build run on {canonical_ref} targets commit "
                f"{source_commit}, expected {merge_sha}"
            )
        return run
    return None


def _log_failing_actions(asc: AscClient, build_run_id: str) -> None:
    try:
        actions = asc.get_build_run_actions(build_run_id)
    except Exception as exc:  # best-effort diagnostic logging
        print(f"::warning::Unable to fetch Xcode Cloud build actions: {exc}", flush=True)
        return
    for action in actions:
        attrs = action.get("attributes") or {}
        status = attrs.get("completionStatus")
        if status and status != "SUCCEEDED":
            name = attrs.get("name") or action.get("id")
            issues = attrs.get("issueCounts") or {}
            print(
                f"Xcode Cloud action '{name}' finished with status={status}, issues={issues}",
                flush=True,
            )


def _is_waiting_job_completed(gh: GitHubClient, run_id: str, attempt: int) -> bool:
    try:
        jobs = gh.list_attempt_jobs(run_id, attempt)
    except Exception as exc:
        print(f"::warning::Unable to check waiting job state: {exc}", flush=True)
        return False
    found = _find_waiting_job(jobs)
    if found is None:
        return False
    status, _ = found
    return status == "completed"


def _find_job_status(jobs: list[dict[str, Any]], name: str) -> str | None:
    for job in jobs:
        if job.get("name") == name:
            return str(job.get("status") or "")
    return None


def _ensure_ephemeral_branch(gh: GitHubClient, branch: str, canonical_ref: str, sha: str) -> bool:
    """Create the ephemeral branch at sha, or verify an existing one matches sha."""
    try:
        gh.create_ref(canonical_ref, sha)
        return True
    except HttpError as exc:
        if exc.status != 422:
            raise
        existing_sha = gh.get_ref_sha(f"heads/{branch}")
        if existing_sha != sha:
            raise DispatchError(
                f"Ref {canonical_ref} already exists at {existing_sha}, expected {sha}"
            ) from exc
        return True


def _claim_existing_ephemeral_branch(gh: GitHubClient, branch: str, merge_sha: str) -> bool:
    """Verify an existing ephemeral branch still matches merge_sha so cleanup can delete it."""
    try:
        existing_sha = gh.get_ref_sha(f"heads/{branch}")
    except HttpError as exc:
        if exc.status == 404:
            return False
        raise
    if existing_sha != merge_sha:
        raise DispatchError(
            f"Ref refs/heads/{branch} already exists at {existing_sha}, expected {merge_sha}"
        )
    return True


def _trigger_or_attach_build_run(
    asc: AscClient,
    workflow_id: str,
    git_ref_id: str,
    canonical_ref: str,
    merge_sha: str,
    sleep_fn: Callable[[float], None],
) -> dict[str, Any]:
    """Trigger a build run once; after transient errors check existing runs before retrying."""
    for attempt in range(TRIGGER_RETRY_ATTEMPTS):
        try:
            triggered = asc.trigger_build_run(workflow_id, git_ref_id)
            return triggered.get("data") or {}
        except (HttpError, DispatchError) as exc:
            if isinstance(exc, HttpError) and exc.status not in TRANSIENT_HTTP_STATUSES:
                raise
            if attempt + 1 >= TRIGGER_RETRY_ATTEMPTS:
                # One final check in case Apple accepted the last POST before responding with an error.
                existing_runs = asc.list_workflow_build_runs(workflow_id)
                existing = _find_existing_build_run(existing_runs, canonical_ref, merge_sha)
                if existing is not None:
                    return existing
                raise
            delay = (
                exc.retry_after
                if isinstance(exc, HttpError) and exc.retry_after is not None
                else float(2 ** attempt)
            )
            sleep_fn(delay)
            existing_runs = asc.list_workflow_build_runs(workflow_id)
            existing = _find_existing_build_run(existing_runs, canonical_ref, merge_sha)
            if existing is not None:
                return existing
    raise DispatchError(f"Exhausted trigger retries for {canonical_ref}")


def _validate_run_eligibility(
    config: DispatchConfig,
    gh: GitHubClient,
) -> tuple[str, int, str, int | None, str] | None:
    """Return (event, attempt, head_sha, pr_number_or_none, mode) or None to no-op."""
    if not RUN_ID_RE.match(config.run_id):
        raise DispatchError(f"Invalid CI run ID: {config.run_id!r}")

    run = gh.get_run(config.run_id)
    if run.get("path") != WORKFLOW_PATH:
        return None
    event = run.get("event")
    if event not in ("pull_request", "merge_group"):
        return None
    if (run.get("actor") or {}).get("login") != MAINTAINER:
        return None
    if (run.get("triggering_actor") or {}).get("login") != MAINTAINER:
        return None
    if (run.get("head_repository") or {}).get("full_name") != config.repo:
        return None

    attempt = int(run["run_attempt"])
    if event == "pull_request":
        pull_requests = run.get("pull_requests") or []
        if len(pull_requests) != 1:
            return None
        pr_number = int(pull_requests[0]["number"])
        pr = gh.get_pull(pr_number)
        labels = {str(item.get("name")) for item in (pr.get("labels") or [])}
        run_head = str(run.get("head_sha") or "")
        pr_head = str(((pr.get("head") or {}).get("sha")) or "")
        if (
            pr.get("state") != "open"
            or (pr.get("base") or {}).get("ref") != "main"
            or (pr.get("user") or {}).get("login") != MAINTAINER
            or ((pr.get("head") or {}).get("repo") or {}).get("full_name") != config.repo
            or pr_head != run_head
            or "ci:xcode-cloud" not in labels
            or "ci:blacksmith" in labels
            or (config.m5_ci_enabled and "self-host" in labels)
        ):
            return None
        release_check = (not bool(pr.get("draft"))) and ("ci:release-check" in labels)
        mode = "pr-release" if release_check else "pr"
        return event, attempt, pr_head, pr_number, mode

    # merge_group
    if not config.xcode_cloud_merge_queue_enabled:
        return None
    if config.m5_ci_enabled and config.m5_merge_queue_enabled:
        return None
    head_branch = str(run.get("head_branch") or "")
    head_sha = str(run.get("head_sha") or "")
    if not QUEUE_BRANCH_RE.match(head_branch) or ".." in head_branch:
        return None
    if not SHA_RE.match(head_sha):
        return None
    return event, attempt, head_sha, None, f"mq|{head_branch}"


def dispatch(
    config: DispatchConfig,
    gh: GitHubClient,
    asc: AscClient | None = None,
    sleep_fn: Callable[[float], None] = time.sleep,
    asc_factory: Callable[[DispatchConfig], AscClient] | None = None,
) -> int:
    """Execute one Xcode Cloud dispatch cycle. Returns process exit code."""
    eligibility = _validate_run_eligibility(config, gh)
    if eligibility is None:
        return 0
    event, attempt, head_sha, pr_number, mode_info = eligibility
    if event == "merge_group":
        mode, head_branch = mode_info.split("|", 1)
    else:
        mode, head_branch = mode_info, ""

    # Wait for the public waiting job to become active with its Verify merge step.
    job_status = ""
    revision_step = ""
    waiting_job_seen = False
    changes_completed_polls = 0
    poll_index = 0
    while poll_index < (QUEUED_JOB_WAIT_POLLS if waiting_job_seen else JOB_WAIT_POLLS):
        jobs = gh.list_attempt_jobs(config.run_id, attempt)
        found = _find_waiting_job(jobs)
        if found is not None:
            waiting_job_seen = True
            job_status, revision_step = found
            if job_status == "completed":
                return 0
            if job_status == "in_progress" and VERIFY_STEP_RE.match(revision_step):
                break
        else:
            changes_status = _find_job_status(jobs, "changes")
            if changes_status == "completed":
                changes_completed_polls += 1
                if changes_completed_polls >= 2:
                    return 0
            else:
                run_state = gh.get_run(config.run_id)
                if str(run_state.get("status") or "") == "completed":
                    return 0
        poll_index += 1
        sleep_fn(JOB_WAIT_INTERVAL_SECONDS)

    step_match = VERIFY_STEP_RE.match(revision_step) if job_status == "in_progress" else None
    if step_match is None:
        if waiting_job_seen:
            raise DispatchError("Timed out waiting for Xcode Cloud waiting job to start")
        return 0

    merge_sha = step_match.group(1)
    step_mode = step_match.group(2)
    if event == "pull_request":
        if step_mode == "release":
            mode = "pr-release"
        elif step_mode == "debug":
            mode = "pr"

    attempt_url = f"{config.server_url}/{config.repo}/actions/runs/{config.run_id}/attempts/{attempt}"

    def post_status(state: str, description: str = "") -> None:
        gh.post_status(merge_sha, state, STATUS_CONTEXT, attempt_url, description)

    # Validate merge_sha ownership before posting ANY commit status.
    if event == "merge_group":
        if merge_sha != head_sha:
            raise DispatchError(
                f"merge_group step SHA {merge_sha} does not match run head_sha {head_sha}"
            )
        current_ref_sha = gh.get_ref_sha(f"heads/{head_branch}")
        if current_ref_sha != merge_sha:
            post_status("failure", "Merge queue branch no longer matches verified commit")
            return 1
    else:
        assert pr_number is not None
        commit = gh.get_commit(merge_sha)
        parents = commit.get("parents") or []
        if len(parents) < 2 or str(parents[1].get("sha")) != head_sha:
            raise DispatchError(
                f"Merge commit {merge_sha} second parent does not match PR head {head_sha}"
            )
        current_merge = gh.get_ref_sha(f"pull/{pr_number}/merge")
        if current_merge != merge_sha:
            post_status("failure", "Pull request merge ref is stale")
            return 1

    branch = f"ci/xcode-cloud/{mode}-{config.run_id}-{attempt}-{merge_sha}"
    canonical_ref = f"refs/heads/{branch}"
    branch_owned = False
    terminal_posted = False
    externally_completed = False

    try:
        missing = [
            name
            for name, val in (
                ("ASC_KEY_ID", config.asc_key_id),
                ("ASC_ISSUER_ID", config.asc_issuer_id),
                ("ASC_PRIVATE_KEY", config.asc_private_key),
                ("XCODE_CLOUD_WORKFLOW_ID", config.workflow_id),
            )
            if not val
        ]
        if missing:
            post_status("failure", f"Missing Xcode Cloud config: {', '.join(missing)}")
            terminal_posted = True
            return 1

        if asc is None:
            if asc_factory is not None:
                asc = asc_factory(config)
            else:
                asc = AscClient(
                    config.asc_key_id,
                    config.asc_issuer_id,
                    config.asc_private_key,
                    sleep_fn=sleep_fn,
                )

        post_status("pending", f"Dispatching Xcode Cloud build ({mode})")

        existing_runs = asc.list_workflow_build_runs(config.workflow_id)
        build_run = _find_existing_build_run(existing_runs, canonical_ref, merge_sha)

        if build_run is not None:
            branch_owned = _claim_existing_ephemeral_branch(gh, branch, merge_sha)
        else:
            branch_owned = _ensure_ephemeral_branch(gh, branch, canonical_ref, merge_sha)
            repository_id = config.repository_id or asc.get_workflow_repository_id(
                config.workflow_id
            )
            git_ref_id: str | None = None
            for _ in range(GIT_REF_SYNC_POLLS):
                # Recheck existing build runs in case a concurrent dispatch raced us.
                existing_runs = asc.list_workflow_build_runs(config.workflow_id)
                build_run = _find_existing_build_run(existing_runs, canonical_ref, merge_sha)
                if build_run is not None:
                    break
                git_ref_id = asc.find_git_reference_id(repository_id, canonical_ref)
                if git_ref_id is not None:
                    break
                sleep_fn(GIT_REF_SYNC_INTERVAL_SECONDS)

            if build_run is None:
                if git_ref_id is None:
                    post_status("failure", "Timed out waiting for Xcode Cloud to sync branch ref")
                    terminal_posted = True
                    return 1
                build_run = _trigger_or_attach_build_run(
                    asc,
                    config.workflow_id,
                    git_ref_id,
                    canonical_ref,
                    merge_sha,
                    sleep_fn,
                )

        build_run_id = str(build_run.get("id") or "")
        if not build_run_id:
            post_status("failure", "Xcode Cloud did not return a build run ID")
            terminal_posted = True
            return 1
        print(f"Tracking Xcode Cloud build run {build_run_id} for {canonical_ref}", flush=True)

        for poll_index in range(BUILD_POLLS):
            if poll_index > 0 and poll_index % CANCEL_CHECK_EVERY == 0:
                if _is_waiting_job_completed(gh, config.run_id, attempt):
                    print(
                        "Public waiting job is already completed; stopping poll and cleaning up.",
                        flush=True,
                    )
                    externally_completed = True
                    return 0

            run_data = (asc.get_build_run(build_run_id) or {}).get("data") or {}
            attrs = run_data.get("attributes") or {}
            progress = str(attrs.get("executionProgress") or "")
            completion = str(attrs.get("completionStatus") or "")
            number = attrs.get("number")
            source_commit = str(((attrs.get("sourceCommit") or {}).get("commitSha")) or "")

            if progress == "COMPLETE":
                if source_commit and source_commit != merge_sha:
                    post_status("failure", "Xcode Cloud commit SHA mismatch")
                    terminal_posted = True
                    return 1
                label = f"Xcode Cloud build #{number}" if number is not None else "Xcode Cloud build"
                if completion == "SUCCEEDED":
                    post_status("success", f"{label} succeeded")
                    terminal_posted = True
                    return 0
                _log_failing_actions(asc, build_run_id)
                status_text = completion.lower() if completion else "failed"
                post_status("failure", f"{label} {status_text}")
                terminal_posted = True
                return 1

            sleep_fn(BUILD_POLL_INTERVAL_SECONDS)

        post_status("failure", "Timed out waiting for Xcode Cloud build")
        terminal_posted = True
        return 1
    except Exception as exc:
        print(f"::error::Xcode Cloud dispatch failed: {exc}", flush=True)
        if not terminal_posted and not externally_completed:
            try:
                post_status("failure", f"Xcode Cloud dispatch error: {exc}")
                terminal_posted = True
            except Exception as status_exc:
                print(
                    f"::warning::Failed to post failure commit status: {status_exc}",
                    flush=True,
                )
        return 1
    finally:
        if branch_owned:
            try:
                gh.delete_ref(branch)
            except Exception as cleanup_exc:
                print(
                    f"::warning::Failed to delete ephemeral branch {branch}: {cleanup_exc}",
                    flush=True,
                )


def main() -> int:
    token = os.environ.get("GH_TOKEN", "").strip()
    if not token:
        print("::error::GH_TOKEN is required", file=sys.stderr)
        return 1
    config = DispatchConfig.from_env()
    gh = GitHubClient(token=token, repo=config.repo)
    try:
        return dispatch(config, gh)
    except DispatchError as exc:
        print(f"::error::{exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
