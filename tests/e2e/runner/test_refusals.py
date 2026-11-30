"""F2, F3, F4, F5, F6: what the proxy refuses, and what the git servers
refuse when the token is wrong."""
import base64

import pytest

from conftest import PROXY, PROXY_NOCA, PROXY_OFF, PROXY_WRONG, git, request

REFS = "/gitea:3000/tester/private.git/info/refs?service=git-upload-pack"


@pytest.mark.parametrize("path", [
    "/",
    "/evil.example.org/tester/private.git/info/refs?service=git-upload-pack",
    "/gitlab.com/tester/private.git/info/refs?service=git-upload-pack",
    "/gitea/tester/private.git/info/refs?service=git-upload-pack",
    "/gitea:3001/tester/private.git/info/refs?service=git-upload-pack",
    "/github.com.evil.example.org/owner/repo.git/info/refs?service=git-upload-pack",
    "/GITHUB.COM/owner/repo.git/info/refs?service=git-upload-pack",
    "/xgithub.com/owner/repo.git/info/refs?service=git-upload-pack",
])
def test_host_that_is_not_configured_answers_404(path):
    answer = request(PROXY, "GET", path)
    assert answer.status == 404, answer.text


@pytest.mark.parametrize("path", [
    "/gitea:3000/api/v1/user",
    "/gitea:3000/api/v1/repos/tester/private",
    "/gitea:3000/api/v1/repos/tester/private/info/refs",
    "/gitea:3000/tester/private.git/HEAD",
    "/gitea:3000/tester/private.git/config",
    "/gitea:3000/tester/private/raw/branch/master/README.md",
    "/gitea:3000/tester/private",
    "/gitea:3000/tester/info/refs",
    "/gitea:3000/",
    "/gitea:3000/tester/private.git/../../api/v1/user/info/refs",
    "/gitea:3000/tester/private.git/%2e%2e/%2e%2e/api/v1/user/info/refs",
    "/gitea:3000/tester/..%2f..%2fapi/v1/user/info/refs",
    # double slashes, also around dot segments, and an empty first segment
    "/gitea:3000//api/v1/user/info/refs",
    "/gitea:3000/tester/private.git/..//..//api/v1/user/info/refs",
    "/gitea:3000/%2fapi/v1/user/info/refs",
    "/gitea:3000/tester/private.git/%2e%2e%2f%2e%2e%2fapi/v1/user/info/refs",
    "/gitea:3000/-/tester/private.git/info/refs",
    "/gitea:3000/.tester/private.git/info/refs",
    "/github.com/api/repos/owner/info/refs",
])
def test_address_that_is_no_git_request_answers_404(path):
    """The token reaches the three git requests on a repository path and
    nothing else of the server, such as its API."""
    answer = request(PROXY, "GET", path)
    assert answer.status == 404, answer.text


@pytest.mark.parametrize("path", [
    "/gitea:3000/../github.com/owner/repo.git/info/refs?service=git-upload-pack",
    "/gitea:3000/%2e%2e/github.com/owner/repo.git/info/refs?service=git-upload-pack",
    "/gitea:3000/..%2fgithub.com/owner/repo.git/info/refs?service=git-upload-pack",
])
def test_dot_segments_leave_no_host_with_its_token(path):
    """A path that leaves the prefix of Gitea through dot segments never
    carries the token of Gitea to another host: nginx resolves the segments
    before it chooses the host, so the request reaches the GitHub simulator
    with the token of GitHub, and the simulator, which refuses every token
    but its own with 401, answers with the refs."""
    answer = request(PROXY, "GET", path)
    assert answer.status == 200, answer.text
    assert "refs/heads/master" in answer.text


@pytest.mark.parametrize("method, path", [
    ("PUT", REFS),
    ("DELETE", REFS),
    ("PATCH", REFS),
    ("HEAD", REFS),
    ("POST", "/gitea:3000/tester/private.git/info/refs"),
    ("GET", "/gitea:3000/tester/private.git/git-upload-pack"),
    ("GET", "/gitea:3000/tester/private.git/git-receive-pack"),
    ("PUT", "/gitea:3000/tester/private.git/git-receive-pack"),
])
def test_other_method_is_refused(method, path):
    """GET for info/refs and POST for the two packs; every other method
    answers 403 and reaches no server."""
    answer = request(PROXY, method, path)
    assert answer.status == 403, answer.text


def test_client_credentials_do_not_reach_the_server():
    """A credential of the client is replaced by the token of the proxy."""
    guessed = base64.b64encode(b"tester:guessed").decode()
    answer = request(PROXY, "GET", REFS, headers={"Authorization": "Basic " + guessed})
    assert answer.status == 200, answer.text
    assert "refs/heads/master" in answer.text


def test_wrong_token_is_refused_by_gitea():
    answer = request(PROXY_WRONG, "GET", REFS)
    assert answer.status == 401, answer.text


def test_wrong_token_is_refused_by_github_with_its_recorded_answer():
    answer = request(PROXY_WRONG, "GET", "/github.com/owner/repo.git/info/refs?service=git-upload-pack")
    assert answer.status == 401
    assert answer.text == "Invalid username or token. Password authentication is not supported for Git operations."
    assert answer.header("WWW-Authenticate") == ['Basic realm="GitHub"']


def test_clone_and_push_with_wrong_token_fail(workdir):
    url = "http://proxy-wrong:8080/gitea:3000/tester/private.git"
    result = git("clone", url, str(workdir / "wrong"), check=False)
    assert result.returncode != 0
    assert "401" in result.stderr or "Authentication failed" in result.stderr or "could not read Username" in result.stderr
    git("clone", "https://gitea:3000/tester/private.git", str(workdir / "right"))
    git("remote", "set-url", "origin", url, cwd=workdir / "right")
    (workdir / "right" / "refused.txt").write_text("must not arrive\n")
    git("add", "refused.txt", cwd=workdir / "right")
    git("commit", "-m", "refused", cwd=workdir / "right")
    assert git("push", "origin", "HEAD:master", cwd=workdir / "right", check=False).returncode != 0
    git("clone", "https://gitea:3000/tester/private.git", str(workdir / "check"))
    assert not (workdir / "check" / "refused.txt").exists()


def test_server_with_unknown_certificate_is_refused():
    """Without the CA of the stack the certificate of Gitea is not trusted,
    and the token is never sent."""
    answer = request(PROXY_NOCA, "GET", REFS)
    assert answer.status == 502, answer.text


def test_proxy_without_hosts_answers_404(workdir):
    answer = request(PROXY_OFF, "GET", REFS)
    assert answer.status == 404, answer.text
    result = git("clone", "http://proxy-off:8080/gitea:3000/tester/private.git", str(workdir / "off"), check=False)
    assert result.returncode != 0
