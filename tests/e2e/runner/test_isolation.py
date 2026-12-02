"""F7: the sandbox holds no token, reaches no git server except through the
proxy, and no answer of the proxy carries the credentials it adds.
tests/run-e2e.sh searches everything the runner received and every log of the
stack for the tokens."""
import os
import socket
from pathlib import Path

import pytest

from conftest import PROXY, request


def test_no_secret_in_the_sandbox():
    assert not Path("/run/secrets").exists()
    names = [name for name in os.environ if "TOKEN" in name.upper() or "SECRET" in name.upper()]
    assert names == []


@pytest.mark.parametrize("host, port", [("gitea", 3000), ("github.com", 443), ("git.example.org", 443), ("gitlab", 8181)])
def test_git_server_is_not_reachable_from_the_sandbox(host, port):
    with pytest.raises(OSError):
        socket.create_connection((host, port), timeout=5).close()


@pytest.mark.parametrize("path", [
    "/gitea:3000/tester/private.git/info/refs?service=git-upload-pack",
    "/github.com/owner/repo.git/info/refs?service=git-upload-pack",
])
def test_answer_of_the_proxy_carries_no_credentials(path):
    """The GitHub simulator sends a session cookie with every answer of git,
    which the proxy keeps from the sandbox."""
    answer = request(PROXY, "GET", path)
    assert answer.status == 200, answer.text
    names = [key.lower() for key, _ in answer.headers]
    assert "authorization" not in names
    assert "www-authenticate" not in names
    assert "set-cookie" not in names
    assert not any("basic " in value.lower() for _, value in answer.headers)
