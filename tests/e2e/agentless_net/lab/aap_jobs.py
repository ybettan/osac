#!/usr/bin/env python3
"""Launch and verify an AgentlessNet AAP job for the VLAN lab."""

from __future__ import annotations

import argparse
import contextlib
import json
import os
import pathlib
import ssl
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from typing import Any


REQUEST_TIMEOUT_SECONDS = 20
TRANSIENT_RETRY_SECONDS = 60
TRANSIENT_RETRY_DELAY_SECONDS = 2


class AAPError(Exception):
    """An AAP launch or validation step failed."""


class Controller:
    def __init__(self) -> None:
        route = os.environ.get("AAP_API_ROUTE", "").rstrip("/")
        token = os.environ.get("AAP_API_TOKEN", "")
        ca_file = os.environ.get("AAP_API_CA_FILE", "")
        if not route or not token or not ca_file or not pathlib.Path(ca_file).is_file():
            raise AAPError("AAP route, API token, or CA bundle is unavailable")
        self.base = route + "/api/controller/v2"
        self.token = token
        try:
            self.context = ssl.create_default_context(cafile=ca_file)
        except (OSError, ssl.SSLError) as error:
            raise AAPError("AAP CA bundle could not be loaded") from error

    def request(
        self,
        endpoint: str,
        *,
        body: dict[str, Any] | None = None,
        method: str | None = None,
        retry_transient: bool = False,
    ) -> dict[str, Any]:
        url = endpoint if endpoint.startswith("https://") else self.base + endpoint
        data = None if body is None else json.dumps(body).encode("utf-8")
        headers = {"Authorization": f"Bearer {self.token}"}
        if data is not None:
            headers["Content-Type"] = "application/json"
        deadline = time.monotonic() + TRANSIENT_RETRY_SECONDS
        warned = False
        while True:
            request = urllib.request.Request(url, data=data, headers=headers, method=method)
            try:
                with urllib.request.urlopen(
                    request, context=self.context, timeout=REQUEST_TIMEOUT_SECONDS
                ) as response:
                    payload = response.read()
                break
            except urllib.error.HTTPError as error:
                if not retry_transient or error.code < 500 or time.monotonic() >= deadline:
                    raise AAPError("AAP Controller request failed") from error
            except (urllib.error.URLError, OSError) as error:
                if not retry_transient or time.monotonic() >= deadline:
                    raise AAPError("AAP Controller request failed") from error
            if not warned:
                print("AAP Controller request failed; retrying", file=sys.stderr)
                warned = True
            time.sleep(TRANSIENT_RETRY_DELAY_SECONDS)
        try:
            value = json.loads(payload) if payload else {}
        except json.JSONDecodeError as error:
            raise AAPError("AAP Controller returned invalid JSON") from error
        if not isinstance(value, dict):
            raise AAPError("AAP Controller returned an unexpected response")
        return value

    def list_named_items(self, endpoint: str, name: str) -> list[dict[str, Any]]:
        url = self.base + endpoint + "?page_size=200"
        matches: list[dict[str, Any]] = []
        while url:
            result = self.request(url, retry_transient=True)
            results = result.get("results", [])
            if not isinstance(results, list):
                raise AAPError(f"AAP returned invalid results for {endpoint}")
            matches.extend(item for item in results if isinstance(item, dict) and item.get("name") == name)
            next_url = result.get("next")
            url = urllib.parse.urljoin(self.base + "/", next_url) if next_url else ""
        return matches

    def list_named(self, endpoint: str, name: str) -> dict[str, Any]:
        matches = self.list_named_items(endpoint, name)
        if len(matches) != 1:
            raise AAPError(f"AAP must contain exactly one {endpoint} named {name}")
        return matches[0]


def launch(args: argparse.Namespace) -> dict[str, Any]:
    try:
        extra_vars = json.loads(pathlib.Path(args.extra_vars).read_text())
    except (OSError, json.JSONDecodeError) as error:
        raise AAPError("Could not read the AAP job extra-vars file") from error
    if not isinstance(extra_vars, dict):
        raise AAPError("AAP job extra-vars must be a JSON object")
    if args.timeout <= 0:
        raise AAPError("AAP job timeout must be positive")
    if len(args.project_revision) != 40 or any(
        character not in "0123456789abcdef" for character in args.project_revision
    ):
        raise AAPError("AAP expected project revision must be a full lowercase Git SHA")

    controller = Controller()
    template_ref = controller.list_named("/job_templates/", args.job_template)
    template = controller.request(f"/job_templates/{template_ref['id']}/", retry_transient=True)
    project_id = template.get("project")
    ee_id = template.get("execution_environment")
    if not isinstance(project_id, int) or not isinstance(ee_id, int):
        raise AAPError(f"AAP job template {args.job_template} lacks a project or execution environment")
    project = controller.request(f"/projects/{project_id}/", retry_transient=True)
    environment = controller.request(f"/execution_environments/{ee_id}/", retry_transient=True)
    if project.get("name") != args.project_name:
        raise AAPError(f"AAP job template {args.job_template} uses an unexpected project")
    if project.get("scm_revision") != args.project_revision:
        raise AAPError(f"AAP project is not synchronized to the expected source revision for {args.job_template}")
    if environment.get("name") != args.ee_name or environment.get("image") != args.ee_image:
        raise AAPError(f"AAP job template {args.job_template} uses an unexpected execution environment")

    launched = controller.request(
        f"/job_templates/{template_ref['id']}/launch/",
        body={"extra_vars": json.dumps(extra_vars, separators=(",", ":"))},
    )
    job_id = launched.get("job") or launched.get("id")
    if not isinstance(job_id, int):
        raise AAPError(f"AAP did not return a job ID for {args.job_template}")

    deadline = time.monotonic() + args.timeout
    terminal = {"successful", "failed", "error", "canceled"}
    job: dict[str, Any] = {}
    while time.monotonic() < deadline:
        job = controller.request(f"/jobs/{job_id}/", retry_transient=True)
        if job.get("status") in terminal:
            break
        time.sleep(5)
    else:
        with contextlib.suppress(AAPError):
            controller.request(f"/jobs/{job_id}/cancel/", body={})
        cancel_deadline = time.monotonic() + 120
        while time.monotonic() < cancel_deadline:
            job = controller.request(f"/jobs/{job_id}/", retry_transient=True)
            if job.get("status") in terminal:
                break
            time.sleep(2)
        raise AAPError(f"AAP job {job_id} timed out and was canceled")

    if job.get("status") != "successful":
        raise AAPError(f"AAP job {job_id} ended with status {job.get('status', 'unknown')}")
    job_revision = job.get("scm_revision")
    if job_revision != args.project_revision:
        raise AAPError(f"AAP job {job_id} did not use the expected source revision")
    artifacts = job.get("artifacts")
    if artifacts is None:
        artifacts = {}
    if not isinstance(artifacts, dict):
        raise AAPError(f"AAP job {job_id} returned malformed artifacts")
    return {
        "job_id": job_id,
        "job_template": args.job_template,
        "status": job["status"],
        "project": args.project_name,
        "project_revision": job_revision,
        "execution_environment": args.ee_name,
        "execution_environment_image": environment["image"],
        "artifacts": artifacts,
    }


def main() -> int:
    parser = argparse.ArgumentParser()
    subparsers = parser.add_subparsers(dest="command", required=True)
    launch_parser = subparsers.add_parser("launch")
    launch_parser.add_argument("--job-template", required=True)
    launch_parser.add_argument("--extra-vars", required=True)
    launch_parser.add_argument("--output", required=True)
    launch_parser.add_argument("--project-name", required=True)
    launch_parser.add_argument("--project-revision", required=True)
    launch_parser.add_argument("--ee-name", required=True)
    launch_parser.add_argument("--ee-image", required=True)
    launch_parser.add_argument("--timeout", type=int, default=1200)
    args = parser.parse_args()

    try:
        result = launch(args)
        output = pathlib.Path(args.output)
        flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | getattr(os, "O_NOFOLLOW", 0)
        try:
            output_fd = os.open(output, flags, 0o600)
        except OSError as error:
            raise AAPError("Could not create the private AAP job result file") from error
        with os.fdopen(output_fd, "w", encoding="utf-8") as stream:
            stream.write(json.dumps(result, indent=2) + "\n")
        print(json.dumps({key: value for key, value in result.items() if key != "artifacts"}))
    except AAPError as error:
        print(f"ERROR: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
