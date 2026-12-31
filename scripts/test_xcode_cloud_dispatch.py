#!/usr/bin/env python3
"""Offline unit and producer/gate parity tests for Xcode Cloud CI dispatch."""

from __future__ import annotations

import base64
from copy import deepcopy
import io
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile
import unittest
import urllib.error
from unittest.mock import patch

import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
import xcode_cloud_dispatch as xcd

ROOT = Path(__file__).resolve().parents[1]
REPO = "Muesli-HQ/muesli"
MERGE_SHA = "a" * 40
HEAD_SHA = "b" * 40
OTHER_SHA = "c" * 40
RUN_ID = "42"
ATTEMPT = 3
ATTEMPT_URL = f"https://github.com/{REPO}/actions/runs/{RUN_ID}/attempts/{ATTEMPT}"
WORKFLOW_ID = "wf-1234"
REPO_ID = "repo-5678"
REF_ID = "ref-9999"
BUILD_RUN_ID = "br-7777"
WAITING_JOB_NAME = "macOS build and tests (Xcode Cloud)"


def _b64url_decode(segment: str) -> bytes:
    padding = "=" * ((4 - len(segment) % 4) % 4)
    return base64.urlsafe_b64decode(segment + padding)


def _p1363_to_der(raw: bytes) -> bytes:
    """Re-encode 64-byte raw r || s into ASN.1 DER for openssl verification."""
    assert len(raw) == 64

    def encode_int(chunk: bytes) -> bytes:
        stripped = chunk.lstrip(b"\x00") or b"\x00"
        if stripped[0] & 0x80:
            stripped = b"\x00" + stripped
        return bytes([0x02, len(stripped)]) + stripped

    body = encode_int(raw[:32]) + encode_int(raw[32:])
    return bytes([0x30, len(body)]) + body


def _extract_gate_step_script() -> str:
    ci_text = (ROOT / ".github/workflows/ci.yml").read_text(encoding="utf-8")
    job = re.search(
        r"^  xcode-cloud-tests:\n(.*?)(?=^  [\w-]+:|\Z)",
        ci_text,
        re.M | re.S,
    )
    assert job is not None, "xcode-cloud-tests job not found in ci.yml"
    run_match = re.search(
        r"        run: \|\n((?:          .+\n)+)",
        job.group(1),
    )
    assert run_match is not None, "Verify merge step run block not found"
    lines = [line[10:] for line in run_match.group(1).splitlines()]
    return "\n".join(lines) + "\n"


def _run_gate_step(statuses: list[dict]) -> int:
    script = _extract_gate_step_script()
    shim = """
sleep() { exit 81; }
gh() {
  if [[ "$1 $2" == "api --paginate" ]]; then
    echo "$STATUSES"
    return 0
  fi
  echo "Unexpected gh call: $*" >&2
  return 90
}
"""
    env = {
        "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
        "GITHUB_SERVER_URL": "https://github.com",
        "GITHUB_REPOSITORY": REPO,
        "GITHUB_RUN_ID": RUN_ID,
        "GITHUB_RUN_ATTEMPT": str(ATTEMPT),
        "GITHUB_SHA": MERGE_SHA,
        "GH_TOKEN": "fixture",
        "STATUSES": json.dumps(statuses),
    }
    proc = subprocess.run(
        ["bash", "-eu", "-o", "pipefail", "-c", shim + script],
        env=env,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        check=False,
    )
    return proc.returncode


class FakeGitHubClient:
    def __init__(self, *, event="pull_request", labels=("ci:xcode-cloud",), draft=False):
        self.event = event
        self.run_data = {
            "path": ".github/workflows/ci.yml",
            "event": event,
            "actor": {"login": "pHequals7"},
            "triggering_actor": {"login": "pHequals7"},
            "head_repository": {"full_name": REPO},
            "head_sha": HEAD_SHA if event == "pull_request" else MERGE_SHA,
            "head_branch": "gh-readonly-queue/main/pr-906-abc" if event == "merge_group" else "feat",
            "run_attempt": ATTEMPT,
            "pull_requests": [{"number": 906}] if event == "pull_request" else [],
        }
        self.pr_data = {
            "state": "open",
            "draft": draft,
            "base": {"ref": "main"},
            "user": {"login": "pHequals7"},
            "head": {"repo": {"full_name": REPO}, "sha": HEAD_SHA},
            "labels": [{"name": name} for name in labels],
        }
        self.jobs_sequence: list[list[dict]] = [
            [
                {
                    "name": WAITING_JOB_NAME,
                    "status": "in_progress",
                    "steps": [{"name": f"Verify merge {MERGE_SHA}"}],
                }
            ]
        ]
        self.job_calls = 0
        self.commit_parents = [{"sha": "0" * 40}, {"sha": HEAD_SHA}]
        self.refs: dict[str, str] = {
            "pull/906/merge": MERGE_SHA,
            "heads/gh-readonly-queue/main/pr-906-abc": MERGE_SHA,
        }
        self.created_refs: list[tuple[str, str]] = []
        self.deleted_refs: list[str] = []
        self.create_ref_error: Exception | None = None
        self.statuses: list[dict] = []

    def get_run(self, run_id: str) -> dict:
        assert run_id == RUN_ID
        return deepcopy(self.run_data)

    def get_pull(self, pr_number: int) -> dict:
        assert pr_number == 906
        return deepcopy(self.pr_data)

    def list_attempt_jobs(self, run_id: str, attempt: int) -> list[dict]:
        assert run_id == RUN_ID and attempt == ATTEMPT
        idx = min(self.job_calls, len(self.jobs_sequence) - 1)
        self.job_calls += 1
        return deepcopy(self.jobs_sequence[idx])

    def get_commit(self, sha: str) -> dict:
        assert sha == MERGE_SHA
        return {"parents": deepcopy(self.commit_parents)}

    def get_ref_sha(self, ref_suffix: str) -> str:
        if ref_suffix not in self.refs:
            raise xcd.HttpError(404, ref_suffix, "not found")
        return self.refs[ref_suffix]

    def create_ref(self, canonical_ref: str, sha: str) -> None:
        if self.create_ref_error is not None:
            raise self.create_ref_error
        self.created_refs.append((canonical_ref, sha))
        assert canonical_ref.startswith("refs/")
        self.refs[canonical_ref.removeprefix("refs/")] = sha

    def delete_ref(self, branch: str) -> None:
        self.deleted_refs.append(branch)
        self.refs.pop(f"heads/{branch}", None)

    def post_status(
        self, sha: str, state: str, context: str, target_url: str, description: str = ""
    ) -> None:
        self.statuses.append(
            {
                "sha": sha,
                "state": state,
                "context": context,
                "target_url": target_url,
                "description": description,
                "creator": {"login": "github-actions[bot]"},
            }
        )


class FakeAscClient:
    def __init__(self, *, completion="SUCCEEDED", source_commit=MERGE_SHA):
        self.existing_runs_payload: dict = {"data": [], "included": []}
        self.git_ref_polls: list[str | None] = [REF_ID]
        self.git_ref_call_count = 0
        self.triggered: list[tuple[str, str]] = []
        self.build_run_states: list[dict] = [
            {
                "data": {
                    "id": BUILD_RUN_ID,
                    "attributes": {
                        "number": 12,
                        "executionProgress": "COMPLETE",
                        "completionStatus": completion,
                        "sourceCommit": {"commitSha": source_commit},
                    },
                }
            }
        ]
        self.build_poll_count = 0
        self.repo_id = REPO_ID
        self.actions: list[dict] = [
            {
                "id": "act-1",
                "attributes": {
                    "name": "Build macOS",
                    "completionStatus": completion,
                    "issueCounts": {"errors": 1 if completion != "SUCCEEDED" else 0},
                },
            }
        ]

    def get_workflow_repository_id(self, workflow_id: str) -> str:
        assert workflow_id == WORKFLOW_ID
        return self.repo_id

    def list_workflow_build_runs(self, workflow_id: str, limit: int = 50) -> dict:
        assert workflow_id == WORKFLOW_ID
        return deepcopy(self.existing_runs_payload)

    def find_git_reference_id(self, repository_id: str, canonical_ref: str) -> str | None:
        assert repository_id == REPO_ID
        idx = min(self.git_ref_call_count, len(self.git_ref_polls) - 1)
        self.git_ref_call_count += 1
        return self.git_ref_polls[idx]

    def trigger_build_run(self, workflow_id: str, git_reference_id: str) -> dict:
        self.triggered.append((workflow_id, git_reference_id))
        return {"data": {"id": BUILD_RUN_ID}}

    def get_build_run(self, build_run_id: str) -> dict:
        assert build_run_id == BUILD_RUN_ID
        idx = min(self.build_poll_count, len(self.build_run_states) - 1)
        self.build_poll_count += 1
        return deepcopy(self.build_run_states[idx])

    def get_build_run_actions(self, build_run_id: str) -> list[dict]:
        assert build_run_id == BUILD_RUN_ID
        return deepcopy(self.actions)


def _config(**overrides) -> xcd.DispatchConfig:
    defaults = {
        "repo": REPO,
        "server_url": "https://github.com",
        "run_id": RUN_ID,
        "m5_ci_enabled": True,
        "m5_merge_queue_enabled": False,
        "xcode_cloud_merge_queue_enabled": True,
        "asc_key_id": "KEY123",
        "asc_issuer_id": "ISSUER456",
        "asc_private_key": "FAKE-PEM",
        "workflow_id": WORKFLOW_ID,
        "repository_id": "",
    }
    defaults.update(overrides)
    return xcd.DispatchConfig(**defaults)


class JwtTests(unittest.TestCase):
    def test_es256_jwt_round_trip_and_refresh(self):
        with tempfile.TemporaryDirectory() as tmp:
            priv_path = Path(tmp) / "priv.pem"
            pub_path = Path(tmp) / "pub.pem"
            subprocess.run(
                ["openssl", "ecparam", "-name", "prime256v1", "-genkey", "-noout", "-out", str(priv_path)],
                check=True,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
            subprocess.run(
                ["openssl", "ec", "-in", str(priv_path), "-pubout", "-out", str(pub_path)],
                check=True,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
            pem = priv_path.read_text(encoding="utf-8")
            # Sign 10 tokens to exercise variable DER integer padding lengths.
            for idx in range(10):
                now = 1_700_000_000 + idx
                token, exp = xcd.sign_asc_jwt("KEY1", "ISS1", pem, now=now, ttl_seconds=900)
                self.assertEqual(exp, now + 900)
                header_b64, payload_b64, sig_b64 = token.split(".")
                header = json.loads(_b64url_decode(header_b64))
                payload = json.loads(_b64url_decode(payload_b64))
                self.assertEqual(header, {"alg": "ES256", "kid": "KEY1", "typ": "JWT"})
                self.assertEqual(
                    payload,
                    {"iss": "ISS1", "iat": now, "exp": now + 900, "aud": "appstoreconnect-v1"},
                )
                raw_sig = _b64url_decode(sig_b64)
                self.assertEqual(len(raw_sig), 64)
                sig_path = Path(tmp) / f"sig-{idx}.der"
                sig_path.write_bytes(_p1363_to_der(raw_sig))
                verify = subprocess.run(
                    ["openssl", "dgst", "-sha256", "-verify", str(pub_path), "-signature", str(sig_path)],
                    input=f"{header_b64}.{payload_b64}".encode("ascii"),
                    stdout=subprocess.PIPE,
                    stderr=subprocess.PIPE,
                    check=False,
                )
                self.assertEqual(verify.returncode, 0, verify.stderr.decode("utf-8", errors="replace"))

            # Verify token caching and refresh before expiry margin.
            clock = [1_700_000_000]
            calls = []

            def fake_signer(kid, iss, key, now, ttl_seconds):
                calls.append(now)
                return f"tok-{now}", now + ttl_seconds

            client = xcd.AscClient(
                "KEY1",
                "ISS1",
                pem,
                time_fn=lambda: clock[0],
                signer=fake_signer,
            )
            self.assertEqual(client._bearer_token(), "tok-1700000000")
            clock[0] += 700  # still > 120s margin
            self.assertEqual(client._bearer_token(), "tok-1700000000")
            self.assertEqual(len(calls), 1)
            clock[0] += 80  # within 120s margin -> refresh
            self.assertEqual(client._bearer_token(), "tok-1700000780")
            self.assertEqual(len(calls), 2)

    def test_der_parser_rejects_malformed_inputs(self):
        for bad in (b"", b"\x31\x00", b"\x30\x02\x02\x00", b"\x30\x06\x02\x01\x01\x02\x01\x01\x00"):
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                xcd.der_ecdsa_to_p1363(bad)


class DispatcherTests(unittest.TestCase):
    def test_pr_success_and_failure_match_gate_step(self):
        expected_branch = f"ci/xcode-cloud/pr-{RUN_ID}-{ATTEMPT}-{MERGE_SHA}"
        for completion, expected_code, expected_state in (
            ("SUCCEEDED", 0, "success"),
            ("FAILED", 1, "failure"),
        ):
            with self.subTest(completion=completion):
                gh = FakeGitHubClient(event="pull_request", labels=("ci:xcode-cloud",))
                gh.jobs_sequence = [[{
                    "name": WAITING_JOB_NAME,
                    "status": "in_progress",
                    "steps": [{"name": f"Verify merge {MERGE_SHA} (debug)"}],
                }]]
                asc = FakeAscClient(completion=completion)
                code = xcd.dispatch(_config(), gh, asc=asc, sleep_fn=lambda _: None)
                self.assertEqual(code, expected_code)
                self.assertEqual(gh.created_refs, [(f"refs/heads/{expected_branch}", MERGE_SHA)])
                self.assertEqual(asc.triggered, [(WORKFLOW_ID, REF_ID)])
                self.assertEqual(gh.deleted_refs, [expected_branch])
                self.assertEqual([s["state"] for s in gh.statuses], ["pending", expected_state])
                for row in gh.statuses:
                    self.assertEqual(row["sha"], MERGE_SHA)
                    self.assertEqual(row["context"], "Xcode Cloud runner result")
                    self.assertEqual(row["target_url"], ATTEMPT_URL)
                # GitHub returns newest statuses first.
                self.assertEqual(_run_gate_step(list(reversed(gh.statuses))), expected_code)

    def test_pr_release_mode_preserves_step_snapshot_on_rerun(self):
        # Step metadata preserves release/debug choice even if PR labels change before rerun.
        for draft, labels, step_name, expected_branch in (
            (False, ("ci:xcode-cloud", "ci:release-check"), f"Verify merge {MERGE_SHA}", f"ci/xcode-cloud/pr-release-{RUN_ID}-{ATTEMPT}-{MERGE_SHA}"),
            (True, ("ci:xcode-cloud", "ci:release-check"), f"Verify merge {MERGE_SHA}", f"ci/xcode-cloud/pr-{RUN_ID}-{ATTEMPT}-{MERGE_SHA}"),
            (False, ("ci:xcode-cloud",), f"Verify merge {MERGE_SHA} (release)", f"ci/xcode-cloud/pr-release-{RUN_ID}-{ATTEMPT}-{MERGE_SHA}"),
            (False, ("ci:xcode-cloud", "ci:release-check"), f"Verify merge {MERGE_SHA} (debug)", f"ci/xcode-cloud/pr-{RUN_ID}-{ATTEMPT}-{MERGE_SHA}"),
        ):
            with self.subTest(draft=draft, labels=labels, step_name=step_name):
                gh = FakeGitHubClient(event="pull_request", labels=labels, draft=draft)
                gh.jobs_sequence = [[{
                    "name": WAITING_JOB_NAME,
                    "status": "in_progress",
                    "steps": [{"name": step_name}],
                }]]
                asc = FakeAscClient(completion="SUCCEEDED")
                self.assertEqual(xcd.dispatch(_config(), gh, asc=asc, sleep_fn=lambda _: None), 0)
                self.assertEqual(gh.created_refs, [(f"refs/heads/{expected_branch}", MERGE_SHA)])
                self.assertEqual(gh.deleted_refs, [expected_branch])

    def test_merge_group_dispatch_and_gate_parity(self):
        gh = FakeGitHubClient(event="merge_group")
        gh.jobs_sequence = [[{
            "name": WAITING_JOB_NAME,
            "status": "in_progress",
            "steps": [{"name": f"Verify merge {MERGE_SHA} (release)"}],
        }]]
        asc = FakeAscClient(completion="SUCCEEDED")
        code = xcd.dispatch(_config(), gh, asc=asc, sleep_fn=lambda _: None)
        self.assertEqual(code, 0)
        expected_branch = f"ci/xcode-cloud/mq-{RUN_ID}-{ATTEMPT}-{MERGE_SHA}"
        self.assertEqual(gh.created_refs, [(f"refs/heads/{expected_branch}", MERGE_SHA)])
        self.assertEqual(gh.deleted_refs, [expected_branch])
        self.assertEqual([s["state"] for s in gh.statuses], ["pending", "success"])
        self.assertEqual(_run_gate_step(list(reversed(gh.statuses))), 0)

    def test_completed_waiting_job_exits_without_touching_refs_or_asc(self):
        gh = FakeGitHubClient()
        gh.jobs_sequence = [[{"name": WAITING_JOB_NAME, "status": "completed", "steps": []}]]
        asc = FakeAscClient()
        self.assertEqual(xcd.dispatch(_config(), gh, asc=asc, sleep_fn=lambda _: None), 0)
        self.assertEqual(gh.created_refs, [])
        self.assertEqual(asc.triggered, [])
        self.assertEqual(gh.statuses, [])

    def test_missing_waiting_job_exits_after_changes_completes_and_queued_job_fails_loudly(self):
        # Docs-only / other-runner run: changes completed, no xcode-cloud-tests job.
        gh_skipped = FakeGitHubClient()
        gh_skipped.jobs_sequence = [[{"name": "changes", "status": "completed", "steps": []}]]
        self.assertEqual(xcd.dispatch(_config(), gh_skipped, asc=FakeAscClient(), sleep_fn=lambda _: None), 0)
        self.assertEqual(gh_skipped.created_refs, [])
        self.assertEqual(gh_skipped.statuses, [])

        # Queued waiting job that never starts must fail loudly rather than return 0.
        gh_queued = FakeGitHubClient()
        gh_queued.jobs_sequence = [[{"name": WAITING_JOB_NAME, "status": "queued", "steps": []}]]
        with patch.object(xcd, "QUEUED_JOB_WAIT_POLLS", 3), self.assertRaises(xcd.DispatchError):
            xcd.dispatch(_config(), gh_queued, asc=FakeAscClient(), sleep_fn=lambda _: None)

    def test_reattaches_to_existing_build_run_and_cleans_up_verified_branch(self):
        branch = f"ci/xcode-cloud/pr-{RUN_ID}-{ATTEMPT}-{MERGE_SHA}"
        canonical_ref = f"refs/heads/{branch}"
        existing_payload = {
            "data": [
                {
                    "id": BUILD_RUN_ID,
                    "attributes": {"sourceCommit": {"commitSha": MERGE_SHA}},
                    "relationships": {
                        "sourceBranchOrTag": {"data": {"type": "scmGitReferences", "id": REF_ID}}
                    },
                }
            ],
            "included": [
                {
                    "type": "scmGitReferences",
                    "id": REF_ID,
                    "attributes": {"canonicalName": canonical_ref},
                }
            ],
        }

        # Matching ref exists -> reattach and delete in finally.
        gh = FakeGitHubClient()
        gh.refs[f"heads/{branch}"] = MERGE_SHA
        asc = FakeAscClient(completion="SUCCEEDED")
        asc.existing_runs_payload = existing_payload
        self.assertEqual(xcd.dispatch(_config(), gh, asc=asc, sleep_fn=lambda _: None), 0)
        self.assertEqual(asc.triggered, [])
        self.assertEqual(gh.created_refs, [])
        self.assertEqual(gh.deleted_refs, [branch])
        self.assertEqual([s["state"] for s in gh.statuses], ["pending", "success"])

        # Already deleted (404) -> reattach succeeds without calling delete.
        gh_gone = FakeGitHubClient()
        asc_gone = FakeAscClient(completion="SUCCEEDED")
        asc_gone.existing_runs_payload = existing_payload
        self.assertEqual(xcd.dispatch(_config(), gh_gone, asc=asc_gone, sleep_fn=lambda _: None), 0)
        self.assertEqual(gh_gone.deleted_refs, [])

        # Mismatched ref -> fail closed without deleting.
        gh_bad = FakeGitHubClient()
        gh_bad.refs[f"heads/{branch}"] = OTHER_SHA
        asc_bad = FakeAscClient(completion="SUCCEEDED")
        asc_bad.existing_runs_payload = existing_payload
        self.assertEqual(xcd.dispatch(_config(), gh_bad, asc=asc_bad, sleep_fn=lambda _: None), 1)
        self.assertEqual(gh_bad.deleted_refs, [])
        self.assertEqual(gh_bad.statuses[-1]["state"], "failure")

    def test_trigger_post_transient_error_checks_existing_runs_before_retrying(self):
        branch = f"ci/xcode-cloud/pr-{RUN_ID}-{ATTEMPT}-{MERGE_SHA}"
        canonical_ref = f"refs/heads/{branch}"
        gh = FakeGitHubClient()
        asc = FakeAscClient(completion="SUCCEEDED")
        existing_after_post = {
            "data": [
                {
                    "id": BUILD_RUN_ID,
                    "attributes": {"sourceCommit": {"commitSha": MERGE_SHA}},
                    "relationships": {
                        "sourceBranchOrTag": {"data": {"type": "scmGitReferences", "id": REF_ID}}
                    },
                }
            ],
            "included": [
                {
                    "type": "scmGitReferences",
                    "id": REF_ID,
                    "attributes": {"canonicalName": canonical_ref},
                }
            ],
        }
        post_calls = []

        def flaky_trigger(workflow_id, git_ref_id):
            post_calls.append((workflow_id, git_ref_id))
            # Apple accepted the request, then returned a 502 gateway error.
            asc.existing_runs_payload = existing_after_post
            raise xcd.HttpError(502, "/v1/ciBuildRuns", "Bad Gateway")

        asc.trigger_build_run = flaky_trigger
        code = xcd.dispatch(_config(), gh, asc=asc, sleep_fn=lambda _: None)
        self.assertEqual(code, 0)
        self.assertEqual(len(post_calls), 1)
        self.assertEqual(gh.deleted_refs, [branch])
        self.assertEqual([s["state"] for s in gh.statuses], ["pending", "success"])

        # Also assert AscClient.trigger_build_run disables _http_json auto-retries.
        client = xcd.AscClient("K", "I", "P", signer=lambda *a, **k: ("tok", 9_999_999_999))
        with patch.object(client, "_request", return_value={"data": {"id": BUILD_RUN_ID}}) as req:
            client.trigger_build_run(WORKFLOW_ID, REF_ID)
            self.assertIs(req.call_args.kwargs.get("retry_on_error"), False)

    def test_trigger_retry_honors_retry_after_header(self):
        # _http_json(..., retry_on_error=False) preserves and caps Retry-After on HttpError.
        for raw_header, expected in (("30", 30.0), ("120", 60.0), ("invalid", None)):
            with self.subTest(retry_after=raw_header):
                http_err = urllib.error.HTTPError(
                    url="https://api.appstoreconnect.apple.com/v1/ciBuildRuns",
                    code=429,
                    msg="Too Many Requests",
                    hdrs={"Retry-After": raw_header},
                    fp=io.BytesIO(b'{"errors":[]}'),
                )
                with patch("urllib.request.urlopen", side_effect=http_err):
                    with self.assertRaises(xcd.HttpError) as ctx:
                        xcd._http_json("POST", http_err.url, {}, payload={}, retry_on_error=False)
                self.assertEqual(ctx.exception.status, 429)
                self.assertEqual(ctx.exception.retry_after, expected)

        # _trigger_or_attach_build_run sleeps for the preserved Retry-After duration.
        branch = f"ci/xcode-cloud/pr-{RUN_ID}-{ATTEMPT}-{MERGE_SHA}"
        canonical_ref = f"refs/heads/{branch}"
        asc = FakeAscClient(completion="SUCCEEDED")
        sleeps: list[float] = []
        calls = 0

        def rate_limited_then_ok(workflow_id, git_ref_id):
            nonlocal calls
            calls += 1
            if calls == 1:
                raise xcd.HttpError(429, "/v1/ciBuildRuns", "rate limited", retry_after=30.0)
            return {"data": {"id": BUILD_RUN_ID}}

        asc.trigger_build_run = rate_limited_then_ok
        result = xcd._trigger_or_attach_build_run(
            asc, WORKFLOW_ID, REF_ID, canonical_ref, MERGE_SHA, sleep_fn=sleeps.append
        )
        self.assertEqual(result["id"], BUILD_RUN_ID)
        self.assertEqual(sleeps, [30.0])

    def test_existing_ref_matching_sha_reused_mismatch_fails_closed_without_delete(self):
        branch = f"ci/xcode-cloud/pr-{RUN_ID}-{ATTEMPT}-{MERGE_SHA}"
        gh_ok = FakeGitHubClient()
        gh_ok.create_ref_error = xcd.HttpError(422, "refs", "Reference already exists")
        gh_ok.refs[f"heads/{branch}"] = MERGE_SHA
        asc_ok = FakeAscClient()
        self.assertEqual(xcd.dispatch(_config(), gh_ok, asc=asc_ok, sleep_fn=lambda _: None), 0)
        self.assertEqual(gh_ok.deleted_refs, [branch])

        gh_bad = FakeGitHubClient()
        gh_bad.create_ref_error = xcd.HttpError(422, "refs", "Reference already exists")
        gh_bad.refs[f"heads/{branch}"] = OTHER_SHA
        asc_bad = FakeAscClient()
        self.assertEqual(xcd.dispatch(_config(), gh_bad, asc=asc_bad, sleep_fn=lambda _: None), 1)
        self.assertEqual(gh_bad.deleted_refs, [])
        self.assertEqual(gh_bad.statuses[-1]["state"], "failure")

    def test_paginated_git_references_and_delayed_sync(self):
        branch = f"ci/xcode-cloud/pr-{RUN_ID}-{ATTEMPT}-{MERGE_SHA}"
        client = xcd.AscClient("K", "I", "P", signer=lambda *a, **k: ("tok", 9_999_999_999))
        pages = [
            {
                "data": [
                    {
                        "id": "other",
                        "attributes": {"canonicalName": "refs/heads/main", "isDeleted": False},
                    }
                ],
                "links": {"next": "https://api.appstoreconnect.apple.com/v1/scmRepositories/r/gitReferences?page=2"},
            },
            {
                "data": [
                    {
                        "id": REF_ID,
                        "attributes": {
                            "canonicalName": f"refs/heads/{branch}",
                            "isDeleted": False,
                        },
                    }
                ],
                "links": {},
            },
        ]
        with patch.object(client, "_request", side_effect=pages) as req:
            self.assertEqual(
                client.find_git_reference_id(REPO_ID, f"refs/heads/{branch}"),
                REF_ID,
            )
            self.assertEqual(req.call_count, 2)

        gh = FakeGitHubClient()
        asc = FakeAscClient()
        asc.git_ref_polls = [None, REF_ID]
        self.assertEqual(xcd.dispatch(_config(), gh, asc=asc, sleep_fn=lambda _: None), 0)
        self.assertEqual(asc.git_ref_call_count, 2)
        self.assertEqual(asc.triggered, [(WORKFLOW_ID, REF_ID)])

    def test_eligibility_and_precedence_rejections(self):
        reject_cases = [
            ("wrong actor", "pull_request", ("ci:xcode-cloud",), {}, lambda g: g.run_data["actor"].update(login="other")),
            ("wrong triggering_actor", "pull_request", ("ci:xcode-cloud",), {}, lambda g: g.run_data["triggering_actor"].update(login="other")),
            ("fork PR", "pull_request", ("ci:xcode-cloud",), {}, lambda g: g.pr_data["head"]["repo"].update(full_name="fork/muesli")),
            ("non-main base", "pull_request", ("ci:xcode-cloud",), {}, lambda g: g.pr_data["base"].update(ref="dev")),
            ("closed PR", "pull_request", ("ci:xcode-cloud",), {}, lambda g: g.pr_data.update(state="closed")),
            ("missing label", "pull_request", ("bug",), {}, lambda g: None),
            ("blacksmith wins", "pull_request", ("ci:xcode-cloud", "ci:blacksmith"), {}, lambda g: None),
            ("m5 wins when enabled", "pull_request", ("ci:xcode-cloud", "self-host"), {"m5_ci_enabled": True}, lambda g: None),
            ("mq disabled", "merge_group", (), {"xcode_cloud_merge_queue_enabled": False}, lambda g: None),
            ("m5 owns mq", "merge_group", (), {"m5_ci_enabled": True, "m5_merge_queue_enabled": True}, lambda g: None),
            ("bad mq dotdot", "merge_group", (), {}, lambda g: g.run_data.update(head_branch="gh-readonly-queue/main/../bad")),
            ("bad mq base", "merge_group", (), {}, lambda g: g.run_data.update(head_branch="gh-readonly-queue/other/pr-1")),
        ]
        for label, event, labels, cfg_over, mutate in reject_cases:
            with self.subTest(case=label):
                gh = FakeGitHubClient(event=event, labels=labels)
                mutate(gh)
                asc = FakeAscClient()
                code = xcd.dispatch(_config(**cfg_over), gh, asc=asc, sleep_fn=lambda _: None)
                self.assertEqual(code, 0)
                self.assertEqual(gh.created_refs, [])
                self.assertEqual(asc.triggered, [])
                self.assertEqual(gh.statuses, [])

        # When M5_CI_ENABLED is false, self-host + ci:xcode-cloud uses Xcode Cloud.
        gh = FakeGitHubClient(event="pull_request", labels=("ci:xcode-cloud", "self-host"))
        asc = FakeAscClient()
        code = xcd.dispatch(_config(m5_ci_enabled=False), gh, asc=asc, sleep_fn=lambda _: None)
        self.assertEqual(code, 0)
        self.assertEqual(asc.triggered, [(WORKFLOW_ID, REF_ID)])

    def test_merge_sha_ownership_and_staleness_checks(self):
        # Untrusted second parent must fail without posting any status.
        gh_bad_parent = FakeGitHubClient()
        gh_bad_parent.commit_parents = [{"sha": "0" * 40}, {"sha": OTHER_SHA}]
        with self.assertRaises(xcd.DispatchError):
            xcd.dispatch(_config(), gh_bad_parent, asc=FakeAscClient(), sleep_fn=lambda _: None)
        self.assertEqual(gh_bad_parent.statuses, [])

        # Stale PR merge ref posts failure and exits 1.
        gh_stale_pr = FakeGitHubClient()
        gh_stale_pr.refs["pull/906/merge"] = OTHER_SHA
        self.assertEqual(xcd.dispatch(_config(), gh_stale_pr, asc=FakeAscClient(), sleep_fn=lambda _: None), 1)
        self.assertEqual(gh_stale_pr.statuses[-1]["state"], "failure")
        self.assertEqual(gh_stale_pr.created_refs, [])

        # Stale merge_group ref posts failure and exits 1.
        gh_stale_mq = FakeGitHubClient(event="merge_group")
        gh_stale_mq.refs["heads/gh-readonly-queue/main/pr-906-abc"] = OTHER_SHA
        self.assertEqual(xcd.dispatch(_config(), gh_stale_mq, asc=FakeAscClient(), sleep_fn=lambda _: None), 1)
        self.assertEqual(gh_stale_mq.statuses[-1]["state"], "failure")
        self.assertEqual(gh_stale_mq.created_refs, [])

    def test_commit_mismatch_missing_secrets_errors_and_external_cancel_cleanup(self):
        branch = f"ci/xcode-cloud/pr-{RUN_ID}-{ATTEMPT}-{MERGE_SHA}"
        # Omitted sourceCommit on SHA-tagged branch build succeeds (runner verifies HEAD).
        gh_no_src = FakeGitHubClient()
        asc_no_src = FakeAscClient(completion="SUCCEEDED", source_commit="")
        self.assertEqual(xcd.dispatch(_config(), gh_no_src, asc=asc_no_src, sleep_fn=lambda _: None), 0)
        self.assertEqual(gh_no_src.statuses[-1]["state"], "success")
        self.assertEqual(gh_no_src.deleted_refs, [branch])

        # Xcode Cloud sourceCommit mismatch fails and cleans up branch.
        gh = FakeGitHubClient()
        asc = FakeAscClient(completion="SUCCEEDED", source_commit=OTHER_SHA)
        self.assertEqual(xcd.dispatch(_config(), gh, asc=asc, sleep_fn=lambda _: None), 1)
        self.assertEqual(gh.statuses[-1]["state"], "failure")
        self.assertEqual(gh.deleted_refs, [branch])

        # Missing ASC secrets posts failure without creating branch.
        gh_missing = FakeGitHubClient()
        self.assertEqual(xcd.dispatch(_config(asc_private_key=""), gh_missing, asc=FakeAscClient(), sleep_fn=lambda _: None), 1)
        self.assertEqual(gh_missing.created_refs, [])
        self.assertEqual(gh_missing.statuses[-1]["state"], "failure")

        # ERRORED / CANCELED statuses clean up ephemeral branch and fail.
        for bad_status in ("ERRORED", "CANCELED"):
            gh_err = FakeGitHubClient()
            asc_err = FakeAscClient(completion=bad_status)
            self.assertEqual(xcd.dispatch(_config(), gh_err, asc=asc_err, sleep_fn=lambda _: None), 1)
            self.assertEqual(gh_err.deleted_refs, [branch])
            self.assertEqual(gh_err.statuses[-1]["state"], "failure")

        # Poll timeout cleans up branch and posts failure.
        gh_to = FakeGitHubClient()
        asc_to = FakeAscClient()
        asc_to.build_run_states = [
            {
                "data": {
                    "id": BUILD_RUN_ID,
                    "attributes": {"number": 12, "executionProgress": "RUNNING"},
                }
            }
        ]
        with patch.object(xcd, "BUILD_POLLS", 2):
            self.assertEqual(xcd.dispatch(_config(), gh_to, asc=asc_to, sleep_fn=lambda _: None), 1)
        self.assertEqual(gh_to.deleted_refs, [branch])
        self.assertEqual(gh_to.statuses[-1]["state"], "failure")

        # External cancellation stops polling, cleans up branch, and does not overwrite terminal status.
        gh_cancel = FakeGitHubClient()
        gh_cancel.jobs_sequence = [
            [{"name": WAITING_JOB_NAME, "status": "in_progress", "steps": [{"name": f"Verify merge {MERGE_SHA}"}]}],
            [{"name": WAITING_JOB_NAME, "status": "completed", "steps": []}],
        ]
        asc_cancel = FakeAscClient()
        asc_cancel.build_run_states = [
            {
                "data": {
                    "id": BUILD_RUN_ID,
                    "attributes": {"number": 12, "executionProgress": "RUNNING"},
                }
            }
        ]
        with patch.object(xcd, "BUILD_POLLS", 6), patch.object(xcd, "CANCEL_CHECK_EVERY", 2):
            self.assertEqual(xcd.dispatch(_config(), gh_cancel, asc=asc_cancel, sleep_fn=lambda _: None), 0)
        self.assertEqual(gh_cancel.deleted_refs, [branch])
        self.assertEqual([s["state"] for s in gh_cancel.statuses], ["pending"])


class WorkflowPolicyTests(unittest.TestCase):
    def test_dispatcher_workflow_trust_boundary_and_ci_registration(self):
        wf = (ROOT / ".github/workflows/xcode-cloud-dispatch.yml").read_text(encoding="utf-8")
        self.assertIn("environment: xcode-cloud-dispatch", wf)
        self.assertIn("ref: main", wf)
        self.assertIn("persist-credentials: false", wf)
        self.assertIn("github.ref == 'refs/heads/main'", wf)
        self.assertIn("contents: write", wf)
        self.assertIn("statuses: write", wf)
        self.assertIn("python3 scripts/xcode_cloud_dispatch.py", wf)
        timeout_match = re.search(r"^\s+timeout-minutes:\s+(\d+)\s*$", wf, re.M)
        self.assertIsNotNone(timeout_match)
        worst_case_minutes = (
            xcd.QUEUED_JOB_WAIT_POLLS * xcd.JOB_WAIT_INTERVAL_SECONDS
            + xcd.GIT_REF_SYNC_POLLS * xcd.GIT_REF_SYNC_INTERVAL_SECONDS
            + xcd.BUILD_POLLS * xcd.BUILD_POLL_INTERVAL_SECONDS
        ) / 60
        self.assertGreaterEqual(int(timeout_match.group(1)), 115)
        self.assertGreater(int(timeout_match.group(1)), worst_case_minutes)

        ci = (ROOT / ".github/workflows/ci.yml").read_text(encoding="utf-8")
        self.assertIn("python3 ./scripts/test_xcode_cloud_dispatch.py", ci)
        self.assertIn("bash ./scripts/test_run_ci_xcode_cloud.sh", ci)


if __name__ == "__main__":
    unittest.main()
