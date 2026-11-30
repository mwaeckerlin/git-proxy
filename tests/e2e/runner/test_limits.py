"""F14, F16: the timeout, a host no resolver knows, and the body size limit,
measured on proxy-limits (GIT_PROXY_TIMEOUT 2, GIT_PROXY_MAX_BODY_SIZE 1k,
GitHub and missing.invalid) against proxy with the defaults."""
from conftest import PROXY, PROXY_LIMITS, request

REFS = "/github.com/owner/repo.git/info/refs?service=git-upload-pack"
SLOW = "/github.com/owner/slow.git/info/refs?service=git-upload-pack"
UPLOAD = "/github.com/owner/repo.git/git-upload-pack"
BODY = b"0" * 2048


def test_timeout_answers_504():
    """The simulator answers the slow repository after 10 seconds."""
    answer = request(PROXY_LIMITS, "GET", SLOW)
    assert answer.status == 504, answer.text


def test_default_timeout_waits_for_a_slow_server():
    answer = request(PROXY, "GET", SLOW)
    assert answer.status == 200, answer.text
    assert answer.text == "slow\n"


def test_unresolvable_host_answers_502():
    answer = request(PROXY_LIMITS, "GET", "/missing.invalid/owner/repo.git/info/refs?service=git-upload-pack")
    assert answer.status == 502, answer.text


def test_other_host_answers_beside_an_unresolvable_one():
    answer = request(PROXY_LIMITS, "GET", REFS)
    assert answer.status == 200, answer.text
    assert "refs/heads/master" in answer.text


def test_body_above_the_limit_is_refused():
    answer = request(PROXY_LIMITS, "POST", UPLOAD, headers={"Content-Type": "application/x-git-upload-pack-request"},
                     body=BODY)
    assert answer.status == 413, answer.text


def test_default_accepts_the_same_body():
    """The body is no valid request of git, so git-http-backend refuses it;
    the answer comes from the server and is no 413 of the proxy."""
    answer = request(PROXY, "POST", UPLOAD, headers={"Content-Type": "application/x-git-upload-pack-request"},
                     body=BODY)
    assert answer.status != 413, answer.text
