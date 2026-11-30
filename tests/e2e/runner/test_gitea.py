"""F1, F2, F5, F8: clone, fetch and push of a private repository of a real
Gitea over https with the CA of the stack, through the proxy, with the token
the proxy adds; the sandbox holds no credential."""
import hashlib
import os

from conftest import commit, git, unique

PRIVATE = "https://gitea:3000/tester/private.git"


def test_clone_private_repository(workdir):
    git("clone", PRIVATE, str(workdir / "private"))
    assert (workdir / "private" / "README.md").is_file()


def test_clone_without_dot_git(workdir):
    git("clone", "https://gitea:3000/tester/private", str(workdir / "private"))
    assert (workdir / "private" / "README.md").is_file()


def test_push_reaches_the_server(workdir):
    git("clone", PRIVATE, str(workdir / "first"))
    name = f"push-{unique()}.txt"
    pushed = commit(workdir / "first", name, b"pushed through the proxy\n")
    git("push", "origin", "HEAD:master", cwd=workdir / "first")
    git("clone", PRIVATE, str(workdir / "second"))
    assert git("rev-parse", "HEAD", cwd=workdir / "second").stdout.strip() == pushed
    assert (workdir / "second" / name).read_bytes() == b"pushed through the proxy\n"


def test_fetch_sees_a_push_of_another_clone(workdir):
    git("clone", PRIVATE, str(workdir / "reader"))
    git("clone", PRIVATE, str(workdir / "writer"))
    pushed = commit(workdir / "writer", f"fetch-{unique()}.txt", b"fetched\n")
    git("push", "origin", "HEAD:master", cwd=workdir / "writer")
    git("fetch", "origin", cwd=workdir / "reader")
    assert git("rev-parse", "origin/master", cwd=workdir / "reader").stdout.strip() == pushed


def test_push_of_a_large_pack(workdir):
    """8MB of random data cannot be compressed, so the pack is sent in
    chunks and streams through the proxy."""
    git("clone", PRIVATE, str(workdir / "large"))
    content = os.urandom(8 * 1024 * 1024)
    name = f"large-{unique()}.bin"
    commit(workdir / "large", name, content)
    git("push", "origin", "HEAD:master", cwd=workdir / "large")
    git("clone", PRIVATE, str(workdir / "check"))
    assert hashlib.sha256((workdir / "check" / name).read_bytes()).hexdigest() == hashlib.sha256(content).hexdigest()


def test_renamed_repository_redirects_through_the_proxy(workdir):
    """Gitea answers the old name of a renamed repository with a redirect to
    the new one; the proxy turns it into an address of the proxy."""
    git("clone", "https://gitea:3000/tester/renamed-old.git", str(workdir / "renamed"))
    assert (workdir / "renamed" / "README.md").is_file()
