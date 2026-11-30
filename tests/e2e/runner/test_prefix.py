"""F1, F3, F15: Gitea behind a reverse proxy under the host git.example.org
below the prefix /gitea, which the reverse proxy removes; the proxy entry
https://git.example.org/gitea with the token file git.example.org."""
import pytest

from conftest import PROXY, commit, git, request, unique

REPO = "https://git.example.org/gitea/tester/private.git"


def test_clone_below_a_prefix(workdir):
    git("clone", REPO, str(workdir / "private"))
    assert (workdir / "private" / "README.md").is_file()
    # the address the clone stores; `git remote get-url` would print it with
    # insteadOf applied, which is the address of the proxy
    assert git("config", "--get", "remote.origin.url", cwd=workdir / "private").stdout.strip() == REPO


def test_push_below_a_prefix(workdir):
    git("clone", REPO, str(workdir / "first"))
    pushed = commit(workdir / "first", f"prefix-{unique()}.txt", b"pushed below the prefix\n")
    git("push", "origin", "HEAD:master", cwd=workdir / "first")
    git("clone", "https://gitea:3000/tester/private.git", str(workdir / "direct"))
    assert git("rev-parse", "HEAD", cwd=workdir / "direct").stdout.strip() == pushed


@pytest.mark.parametrize("path", [
    "/git.example.org/gitea/api/v1/user",
    "/git.example.org/gitea/api/v1/repos/tester/private/info/refs",
    "/git.example.org/tester/private.git/info/refs?service=git-upload-pack",
    "/git.example.org/other/tester/private.git/info/refs?service=git-upload-pack",
    "/git.example.org/gitea/tester/private.git/HEAD",
])
def test_address_below_the_prefix_that_is_no_git_request_answers_404(path):
    """Below the prefix the API of the server answers 404, and the host
    without the prefix is not configured."""
    answer = request(PROXY, "GET", path)
    assert answer.status == 404, answer.text
