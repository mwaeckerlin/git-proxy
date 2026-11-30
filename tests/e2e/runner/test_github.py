"""F1, F2: clone and push against the GitHub simulator over https, which
accepts only x-access-token:<token>, through the proxy."""
from conftest import commit, git, unique

REPO = "https://github.com/owner/repo.git"


def test_clone_with_installation_token(workdir):
    git("clone", REPO, str(workdir / "repo"))
    assert (workdir / "repo" / "README.md").read_text() == "repository of the GitHub simulator\n"


def test_push_with_installation_token(workdir):
    git("clone", REPO, str(workdir / "first"))
    name = f"github-{unique()}.txt"
    pushed = commit(workdir / "first", name, b"pushed to the simulator\n")
    git("push", "origin", "HEAD:master", cwd=workdir / "first")
    git("clone", REPO, str(workdir / "second"))
    assert git("rev-parse", "HEAD", cwd=workdir / "second").stdout.strip() == pushed
