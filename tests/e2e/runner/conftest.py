"""Helpers of the runner, which plays the sandbox: git with the configuration
of the environment (every https address of a configured host goes to its
proxy) and raw HTTP requests to the proxies.

Every answer the runner receives is printed at the end of the run, header by
header and with its text, so tests/run-e2e.sh can search everything the
sandbox saw for the tokens.
"""
import http.client
import os
import socket
import subprocess
import time
import uuid
from pathlib import Path

import pytest

PROXY = "proxy:8080"
PROXY_WRONG = "proxy-wrong:8080"
PROXY_NOCA = "proxy-noca:8080"
PROXY_OFF = "proxy-off:8080"
PROXY_LIMITS = "proxy-limits:8080"
PROXY_ROTATING = "proxy-rotating:8080"
PROXY_GITLAB = "proxy-gitlab:8080"

OBSERVED: list[str] = []


class Answer:
    def __init__(self, status: int, headers: list[tuple[str, str]], body: bytes):
        self.status = status
        self.headers = headers
        self.body = body

    def header(self, name: str) -> list[str]:
        return [value for key, value in self.headers if key.lower() == name.lower()]

    @property
    def text(self) -> str:
        return self.body.decode("utf-8", "replace")


def request(proxy: str, method: str, path: str, headers: dict | None = None, body: bytes | None = None) -> Answer:
    """Sends the path exactly as given, without normalising dot segments."""
    connection = http.client.HTTPConnection(proxy, timeout=60)
    try:
        connection.request(method, path, body=body, headers=headers or {})
        response = connection.getresponse()
        answer = Answer(response.status, response.getheaders(), response.read())
    finally:
        connection.close()
    OBSERVED.append(f"{method} {proxy}{path} -> {answer.status}\n"
                    + "".join(f"{key}: {value}\n" for key, value in answer.headers)
                    + answer.text[:2000])
    return answer


def raw_request(proxy: str, head: bytes) -> Answer:
    """Sends the bytes of a request head as given, for the forms http.client
    does not write: an absolute-form request line and CONNECT."""
    host, port = proxy.split(":")
    connection = socket.create_connection((host, int(port)), timeout=60)
    try:
        connection.sendall(head)
        response = http.client.HTTPResponse(connection)
        response.begin()
        answer = Answer(response.status, response.getheaders(), response.read())
    finally:
        connection.close()
    OBSERVED.append(f"{head.splitlines()[0].decode()} to {proxy} -> {answer.status}\n"
                    + "".join(f"{key}: {value}\n" for key, value in answer.headers)
                    + answer.text[:2000])
    return answer


def received_by_server(answer: Answer) -> dict[str, str]:
    """The report of tests/e2e/github/headers.cgi: the request line as
    'request' and every header the server received, by lower case name."""
    assert answer.status == 200, answer.text
    report = {}
    for line in answer.text.splitlines():
        name, _, value = line.partition(": ")
        report[name] = value
    return report


def git(*args: str, cwd: Path | None = None, check: bool = True) -> subprocess.CompletedProcess:
    env = dict(os.environ, GIT_TRACE_CURL="1", GIT_TRACE_CURL_NO_DATA="1")
    result = subprocess.run(["git", *args], cwd=cwd, env=env, capture_output=True, text=True, timeout=300)
    OBSERVED.append(f"git {' '.join(args)} -> {result.returncode}\n{result.stdout}\n{result.stderr}")
    if check and result.returncode != 0:
        raise AssertionError(f"git {' '.join(args)} failed with {result.returncode}:\n{result.stderr[-4000:]}")
    return result


def commit(repo: Path, name: str, content: bytes) -> str:
    (repo / name).write_bytes(content)
    git("add", name, cwd=repo)
    git("commit", "-m", f"add {name}", cwd=repo)
    return git("rev-parse", "HEAD", cwd=repo).stdout.strip()


@pytest.fixture
def workdir(tmp_path: Path) -> Path:
    return tmp_path


def unique() -> str:
    return uuid.uuid4().hex[:12]


@pytest.fixture(scope="session", autouse=True)
def proxies_listen():
    """Waits until every proxy of WAIT_FOR accepts a connection: the proxy
    image has no shell for a health check, and nginx listens a moment after
    the container started. Bound: 60 seconds."""
    deadline = time.monotonic() + 60
    for address in filter(None, os.environ.get("WAIT_FOR", "").split(",")):
        host, port = address.split(":")
        while True:
            try:
                socket.create_connection((host, int(port)), timeout=2).close()
                break
            except OSError as error:
                if time.monotonic() > deadline:
                    raise TimeoutError(f"{address} does not listen after 60 seconds: {error}") from error
                time.sleep(0.5)


def pytest_terminal_summary(terminalreporter):
    terminalreporter.section("observed by the sandbox")
    for entry in OBSERVED:
        terminalreporter.write_line(entry)
