"""F9: the operator changes the token file of a running proxy, and the next
request follows the change, without a restart. Runs in the container
operator, which holds the token and writes the volume of proxy-rotating.

The proxy reloads on the change of the file; nothing on the network says when
the reload is done, so each step asks again until the expected answer comes,
for at most 30 seconds, which a loaded machine reaches in far less.

tests/run-e2e.sh runs the two steps of the broken token one after the other
and, between them, waits for the line of the proxy that says the running
configuration stays."""
import os
import time

from conftest import PROXY_ROTATING, request

REFS = "/gitea:3000/tester/private.git/info/refs?service=git-upload-pack"
FILE = "/tokens/gitea:3000"
BOUND = 30
WRONG = "0" * 40


def write_token(value: str) -> None:
    """Written beside the file and renamed over it, as an orchestrator
    replaces a secret."""
    with open(FILE + ".next", "w", encoding="utf-8") as file:
        file.write(value + "\n")
    os.rename(FILE + ".next", FILE)


def answers(status: int) -> int:
    deadline = time.monotonic() + BOUND
    while True:
        last = request(PROXY_ROTATING, "GET", REFS).status
        if last == status or time.monotonic() > deadline:
            return last
        time.sleep(0.5)


def secret(name: str) -> str:
    with open(f"/run/secrets/{name}", encoding="utf-8") as file:
        return file.read().strip()


def test_new_token_is_used_without_restart():
    write_token(WRONG)
    assert answers(401) == 401
    write_token(secret("gitea_token"))
    assert answers(200) == 200


def test_deleted_token_file_removes_the_host():
    write_token(secret("gitea_token"))
    assert answers(200) == 200
    os.remove(FILE)
    assert answers(404) == 404
    write_token(secret("gitea_token"))
    assert answers(200) == 200


def test_broken_token_file_step_1_write():
    """The right token works, then a token with spaces replaces it."""
    write_token(secret("gitea_token"))
    assert answers(200) == 200
    write_token("broken token with spaces")


def test_broken_token_file_step_2_configuration_stays():
    """After the proxy logged that the running configuration stays, the
    right token of before is still in use; then the file gets it back."""
    assert request(PROXY_ROTATING, "GET", REFS).status == 200
    write_token(secret("gitea_token"))
    assert answers(200) == 200
