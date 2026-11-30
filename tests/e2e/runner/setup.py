"""Prepares Gitea for the tests, with the token of the secret gitea_token.

Creates the private repository tester/private with a first commit, and the
repository tester/renamed-old, renamed to tester/renamed-new, so Gitea answers
the old name with a redirect. Writes the wrong token as the first token of
proxy-rotating into the volume tokens.
"""
import os
import sys

import requests

GITEA = "https://gitea:3000/api/v1"
CA = "/etc/git-proxy-test/ca.pem"


def secret(name: str) -> str:
    with open(f"/run/secrets/{name}", encoding="utf-8") as file:
        return file.read().strip()


def call(method: str, path: str, **kwargs) -> requests.Response:
    response = requests.request(method, GITEA + path, timeout=30, verify=CA,
                                headers={"Authorization": "token " + secret("gitea_token")}, **kwargs)
    if response.status_code >= 300:
        sys.exit(f"setup: {method} {path} answered {response.status_code}: {response.text}")
    return response


def main() -> None:
    call("POST", "/user/repos", json={"name": "private", "private": True, "auto_init": True,
                                      "default_branch": "master", "readme": "Default"})
    call("POST", "/user/repos", json={"name": "renamed-old", "private": True, "auto_init": True,
                                      "default_branch": "master", "readme": "Default"})
    call("PATCH", "/repos/tester/renamed-old", json={"name": "renamed-new"})
    os.makedirs("/tokens", exist_ok=True)
    with open("/tokens/gitea:3000", "w", encoding="utf-8") as file:
        file.write(secret("wrong_token") + "\n")
    print("setup: tester/private and tester/renamed-new created, first token of proxy-rotating written")


if __name__ == "__main__":
    main()
