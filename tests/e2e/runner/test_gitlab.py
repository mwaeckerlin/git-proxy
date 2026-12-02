"""F1, F2, F3: clone, fetch and push of a private project of a real GitLab CE
over http, with oauth2:<personal access token>, through the proxy."""
from conftest import PROXY_GITLAB, commit, git, request, unique

PROJECT = "http://gitlab:8181/root/private.git"


def test_clone_private_project(workdir):
    git("clone", PROJECT, str(workdir / "private"))
    assert (workdir / "private" / "README.md").is_file()


def test_push_and_fetch(workdir):
    git("clone", PROJECT, str(workdir / "reader"))
    git("clone", PROJECT, str(workdir / "writer"))
    pushed = commit(workdir / "writer", f"gitlab-{unique()}.txt", b"pushed to GitLab\n")
    git("push", "origin", "HEAD", cwd=workdir / "writer")
    git("fetch", "origin", cwd=workdir / "reader")
    branch = git("rev-parse", "--abbrev-ref", "HEAD", cwd=workdir / "writer").stdout.strip()
    assert git("rev-parse", f"origin/{branch}", cwd=workdir / "reader").stdout.strip() == pushed


def test_api_of_gitlab_is_not_reachable():
    assert request(PROXY_GITLAB, "GET", "/gitlab:8181/api/v4/user").status == 404
    assert request(PROXY_GITLAB, "GET", "/gitlab:8181/-/profile").status == 404
