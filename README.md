# Git Proxy That Holds the Tokens

[mwaeckerlin/git-proxy] lets `git clone`, `git fetch` and `git push` over HTTPS work in a sandbox that holds no token. The sandbox talks plain git smart HTTP to the proxy, and the proxy adds the token of the git server, read from a Docker secret, and forwards the request to that server over HTTPS.

All features are listed in [FEATURES.md](FEATURES.md), all tests in [TESTS.md](TESTS.md), the fixed defects in [BUGS.md](BUGS.md), the architecture in [ARCHITECTURE.md](ARCHITECTURE.md), and how the tests run in [CONTRIBUTING.md](CONTRIBUTING.md).

## Why

An AI agent runs its tools in a sandbox, and whatever the sandbox holds, the agent and every program it starts can read. A token for GitHub, GitLab or Gitea in the sandbox is a token the agent can print, send elsewhere or use for any call of the API. With this proxy the token stays outside: the sandbox reaches the proxy on an internal network, the proxy accepts the three requests of git smart HTTP on a repository path of the hosts it is configured for and nothing else, and the token reaches only that host.

- the sandbox needs only `git config url."http://git-proxy:8080/<host>/".insteadOf https://<host>/`, no credential helper and no token
- one image for every stack, the same settings for GitHub, GitLab and Gitea
- the API of a server stays out of reach: an address that is no git request answers 404
- a host that is not configured answers 404
- the certificate of every HTTPS server is verified, against the system certificate authorities and an own one where `GIT_PROXY_CA_FILE` names it
- headless image built on [mwaeckerlin/nginx]: no shell, runs as an unprivileged user

This is a production runtime image, built via the build-only [mwaeckerlin/very-base] and shipped on the runtime base [mwaeckerlin/scratch].

## Configuration

| Variable | Default | Effect |
| --- | --- | --- |
| `GIT_PROXY_HOSTS` | empty | the git servers, separated by spaces, commas or line breaks, each `[http://\|https://][<user>@]<host>[:<port>][/<path>]`; scheme `https`, user `git` and the root of the server where none is given; empty: every request answers 404 |
| `GIT_PROXY_TOKEN_DIR` | `/run/secrets` | the directory of the token files: one file per host, named like the host, with `:<port>` where the entry names a port |
| `GIT_PROXY_CA_FILE` | empty | a PEM file of certificate authorities trusted beside those of the system, for a server with a certificate of an own CA; empty: the system ones alone |
| `GIT_PROXY_RESOLVER` | `127.0.0.11` | the DNS servers that resolve the git servers, separated by spaces: IPv4 addresses, and IPv6 addresses in brackets, such as `10.0.0.2 [fd00::53]`, each with an optional `:<port>`; the default is the resolver of Docker |
| `GIT_PROXY_TIMEOUT` | `3600` | seconds the proxy waits for a git server between two reads or writes; a server that stays silent longer answers 504 |
| `GIT_PROXY_MAX_BODY_SIZE` | `0` | the largest request body the proxy forwards, a number of bytes with an optional unit `k`, `m` or `g`; a larger request answers 413; `0`: no limit |

The proxy listens on port `8080`.

### Token Forms

The proxy sends `Authorization: Basic <user>:<token>`, with the user of the entry:

| Server | Entry | Credentials sent | Source |
| --- | --- | --- | --- |
| GitHub, installation token of a GitHub App | `https://x-access-token@github.com` | `x-access-token:<token>` | GitHub documentation, «Authenticating as a GitHub App installation»: `git clone https://x-access-token:TOKEN@github.com/owner/repo.git` |
| GitHub, personal access token | `https://<github-user>@github.com` | `<github-user>:<token>` | GitHub documentation, «Managing your personal access tokens»: the token in place of the password |
| GitLab, personal, project or group access token | `https://oauth2@gitlab.example.org` | `oauth2:<token>` | GitLab documentation, «Personal access tokens»: any non-blank user name, the example uses `oauth2` |
| Gitea | `https://gitea.example.org` | `git:<token>` | Gitea takes the token as the password; the end-to-end suite measures it with the user `git` |

A token needs the rights for what the sandbox does: reading the repository for clone and fetch, writing it for push. GitHub: Contents read and write; GitLab: `read_repository` and `write_repository`; Gitea: `write:repository`.

### Stack

The proxy sits on two networks: the internal one it shares with the sandbox, and one with a route to the git servers. **No port of the proxy is published**: whoever reaches port 8080 acts with the tokens. Each token is a Docker secret whose target is the name of its host:

```yaml
services:
  sandbox:
    image: example/sandbox
    environment:
      GIT_TERMINAL_PROMPT: "0"
      GIT_CONFIG_COUNT: "2"
      GIT_CONFIG_KEY_0: url.http://git-proxy:8080/github.com/.insteadOf
      GIT_CONFIG_VALUE_0: https://github.com/
      GIT_CONFIG_KEY_1: url.http://git-proxy:8080/gitlab.example.org/.insteadOf
      GIT_CONFIG_VALUE_1: https://gitlab.example.org/
    networks:
      - sandbox

  git-proxy:
    image: mwaeckerlin/git-proxy
    environment:
      GIT_PROXY_HOSTS: https://x-access-token@github.com https://oauth2@gitlab.example.org
    secrets:
      - source: github_token
        target: github.com
      - source: gitlab_token
        target: gitlab.example.org
    networks:
      - sandbox
      - internet

secrets:
  github_token:
    environment: GITHUB_TOKEN
  gitlab_token:
    environment: GITLAB_TOKEN

networks:
  sandbox:
    internal: true
  internet:
```

`GIT_CONFIG_COUNT`, `GIT_CONFIG_KEY_<n>` and `GIT_CONFIG_VALUE_<n>` are the git configuration of the environment, read by every git process that inherits it. A sandbox whose commands run in an SSH session does not inherit the environment of its container; there `git config --system url."http://git-proxy:8080/github.com/".insteadOf https://github.com/` in the start script of the sandbox writes the same into `/etc/gitconfig`. `GIT_TERMINAL_PROMPT=0` makes git fail at once where a server refuses, instead of asking for a password nobody types.

With the configuration above, `git clone https://github.com/owner/repo.git` in the sandbox clones through the proxy, and `origin` of the clone keeps the address `https://github.com/owner/repo.git`.

### Server Below a Path

A server that a reverse proxy serves below a path gets the path in its entry. For a Gitea below `/gitea` of the host `git.example.org`, with the prefix removed by the reverse proxy:

| Where | Value |
| --- | --- |
| `GIT_PROXY_HOSTS` | `https://git.example.org/gitea` |
| token file | `git.example.org` in `GIT_PROXY_TOKEN_DIR`, one per host, the same for every path of it |
| git configuration of the sandbox | `url.http://git-proxy:8080/git.example.org/gitea/.insteadOf https://git.example.org/gitea/` |
| address in the sandbox | `https://git.example.org/gitea/<owner>/<repo>.git` |
| request to the proxy | `http://git-proxy:8080/git.example.org/gitea/<owner>/<repo>.git/info/refs?service=git-upload-pack` |
| request to the server | `https://git.example.org/gitea/<owner>/<repo>.git/info/refs?service=git-upload-pack` |

Below the path the rules of the proxy hold as at the root: `/git.example.org/gitea/api/…` answers 404, and `/git.example.org/…` without the path answers 404 as long as no entry names `git.example.org` alone. A certificate of `git.example.org` from an own CA needs that CA in `GIT_PROXY_CA_FILE`. Where the proxy runs in the same Docker network as the server, `http://gitea:3000` reaches it without the reverse proxy, with the token file `gitea:3000` and `url.http://git-proxy:8080/gitea:3000/.insteadOf http://gitea:3000/`; the token then travels unencrypted inside that network.

### What Reaches the Server

Of the headers of a git client only `Content-Type`, `Content-Encoding`, `Content-Length`, `Accept`, `Accept-Encoding`, `User-Agent` and `Git-Protocol` reach the server, beside the `Authorization` of the proxy. A credential, a cookie, `Proxy-Authorization` and headers such as `X-Forwarded-For`, `X-Original-URL` or `X-HTTP-Method-Override` stay with the proxy. The server of a request comes from its path alone, not from its `Host` header or its request line, and a redirect of a server to another host reaches the client unchanged; the proxy follows none. The access log holds method, path, status and size; the error log of nginx names the request line of a failed request with its query, and no credential the proxy adds.

The image carries a health check (`run-git-proxy --health`), so `docker ps` shows `healthy` once nginx answers on port 8080.

### Token Change

The proxy watches `GIT_PROXY_TOKEN_DIR`. When a token file is written or replaced, it writes its configuration again and reloads nginx; the next request carries the new token, without a restart. This is what a GitHub App needs, whose installation token expires after one hour: a process beside the proxy writes the new token into a volume that `GIT_PROXY_TOKEN_DIR` names, best into a file beside it and renamed over the old one. A token file that is deleted takes its host out of the configuration: its requests answer 404 like those of a host that is not configured, the log says `git-proxy: the token file of <host> is gone, <host> answers 404 until it is back`, and the host comes back with its file. A token file that cannot be read, is empty or holds a space or a line break inside keeps the configuration of before, and the log names the file and ends with `the running configuration stays`. A Docker secret does not change while a container runs; its new value comes with a new container.

### Errors at Start

Every setting is checked before the configuration is written, and a wrong value stops the container with a message that names the setting. A message never shows the token of a token file, a password or the path of an entry; the user of an entry, which may be a token written in the wrong place, appears as `<user>`, and an entry whose host is a single word without a dot of 24 or more characters, such as the 40 hexadecimal digits of a Gitea token written alone, is named «an entry»:

- `git-proxy: the token of github.com is missing: /run/secrets/github.com cannot be read (No such file or directory)`
- `git-proxy: the token of github.com in /run/secrets/github.com is empty`
- `git-proxy: GIT_PROXY_HOSTS: the entry for github.com holds a password, which does not belong there; the token comes from its file`
- `git-proxy: GIT_PROXY_HOSTS entry 'github.com;return': the form is [http://|https://][user@]host[:port][/path]`

[FEATURES.md](FEATURES.md) (F10) lists every check.

### Security Trade-offs

- **`http://` entries** send the token in clear text to that server. They exist for a server inside the same Docker network, such as a test instance; every server on another machine is reached over `https://`.
- **Anybody on the network of the sandbox** can use the tokens for git requests on the configured hosts, which is the purpose of the proxy. The sandbox network is internal and carries the sandbox and the proxy alone.
- **Git LFS** goes through other addresses of the server and is not forwarded.
- **The timeout** of one hour lets a large push or fetch finish on a slow server, and holds a connection to a server that hangs as long; `GIT_PROXY_TIMEOUT` shortens it.
- **No body size limit** by default, because a push carries packs of any size: a client on the network of the sandbox can send as much as the git server takes. `GIT_PROXY_MAX_BODY_SIZE` sets a limit; a push larger than the limit fails with 413.
- **A token file that is deleted** stops the use of its token at once, and its host answers 404. **A token file that is broken**, empty or with a space inside, keeps the token of before in use, so a typo in a new token causes no outage; until the file is right again, the old token is sent, also when it was revoked on the server, which then refuses it.

### Docker Compose Sample

`docker-compose.yml` runs the proxy without hosts, so every request answers 404:

- `npm run build`
- `npm start` (foreground) or `npm run start:daemon` (background)
- stop with `Ctrl+C` (or `npm stop` for daemon mode)

## Tests

`npm test` runs every group, and a red group does not stop the ones after it:

| Group | Checks |
| --- | --- |
| `npm run test:docs` | every feature of [FEATURES.md](FEATURES.md) has a test in [TESTS.md](TESTS.md), no test is skipped |
| `npm run test:compose` | neither `docker-compose.yml` nor an example of this README publishes a port, the network of the clients is internal |
| `npm run test:audit` | pip-audit in a throwaway container over the requirements of the end-to-end runner |
| `npm run test:image` | the image is headless, runs as an unprivileged user and writes its configuration with mode 0600 |
| `npm run test:config` | every setting is checked before the start, and the message never shows a token |
| `npm run test:e2e` | clone, fetch and push against a real Gitea over HTTPS with an own CA, the same Gitea below a path behind a reverse proxy, and a GitHub simulator, the refusals, the timeout, a host no resolver knows, the body size limit, the token change, and a search of everything the sandbox received and every log of the proxies for the tokens |
| `npm run test:e2e:gitlab` | clone, fetch and push against a real GitLab CE |

The GitHub simulator answers with the refusals recorded from github.com; [TESTS.md](TESTS.md) names the recording.

`npm test -- --list` prints the groups in their order, and `npm test -- --from <group> --to <group>` runs a part of them, both named groups included, such as the rest of a run that was interrupted:

```bash
npm test -- --from e2e
```

## Publishing

The image is built and published for amd64 and arm64 by the reusable workflow of [mwaeckerlin/scratch], on every push to `master` and when a base image changed or the image is a week old. Each build is published as `latest`, `YYYYMMDD` (the day of the build), `<version>` from `package.json` and `<version>-YYYYMMDD`.

[mwaeckerlin/git-proxy]: https://hub.docker.com/r/mwaeckerlin/git-proxy "get the image from docker hub"
[mwaeckerlin/nginx]: https://hub.docker.com/r/mwaeckerlin/nginx "the web server image this one is built on"
[mwaeckerlin/very-base]: https://github.com/mwaeckerlin/very-base "build-only base image, never for production"
[mwaeckerlin/scratch]: https://github.com/mwaeckerlin/scratch "minimalistic runtime base image"
