# Architecture of mwaeckerlin/git-proxy

| Entry | Value |
| --- | --- |
| Reader | Administrators who put the proxy into an agent stack, developers who change it |
| Subject | The image `mwaeckerlin/git-proxy`, its start program `run-git-proxy` and its test stacks |
| Basis | [FEATURES.md](FEATURES.md), [TESTS.md](TESTS.md), [README.md](README.md), `Dockerfile`, `run-git-proxy.cpp`, `conf/`, `tests/` |
| Date | 2026-11-30 |

The structure follows [arc42](https://arc42.org/). Every external product is named by its function and mapped to its supplier in section 12.2.

## 1. Introduction and Goals

### 1.1 Requirements Overview

An agent in a sandbox clones, fetches and pushes repositories of the [code hosting service](#code-hosting-service) and of self-hosted git servers, and the sandbox holds no token. The user story of a push:

1. The administrator gives the proxy the hosts and one token file per host, and the sandbox the git configuration that sends every address of those hosts to the proxy (F2, F15).
2. The agent runs `git push` on `https://<host>/<owner>/<repo>.git`; git asks the proxy instead (F1).
3. The proxy accepts the request only where it is a git request on a repository path of a configured host (F3, F4), sets the token of that host and forwards it over a verified TLS connection (F5).
4. The server accepts the push, or refuses it, and the answer reaches git unchanged (F1, F6); the token stays in the proxy (F7).

![git-proxy user story](git-proxy-user-story.svg)

<details>
<summary>PlantUML source</summary>

```plantuml
@startuml git-proxy-user-story
hide empty description
state "Settings checked" as checked
state "Refused start" as refused
state "Waiting for requests" as waiting
state "Not found" as notfound
state "Forwarded with token" as forwarded
state "Answer of the server" as answer
state "Bad gateway" as badgateway
[*] --> checked : container start
checked --> refused : wrong setting or token file
checked --> waiting : configuration written
waiting --> notfound : host not configured,\nno git request
waiting --> forwarded : git request on a\nconfigured host
forwarded --> answer : certificate verified
forwarded --> badgateway : certificate refused
waiting --> waiting : token file changed,\nreloaded
refused --> [*]
@enduml
```

</details>

### 1.2 Quality Goals

| # | Goal | Measured by |
| --- | --- | --- |
| 1 | The token never reaches the sandbox, an answer or a log | the token search of `tests/run-e2e.sh` and `test_isolation.py` (F7) |
| 2 | The token reaches only git requests on its own host | `test_refusals.py`, `test_prefix.py` (F3, F4, F15) |
| 3 | No setting can change the structure of the configuration | the config contract (F10) |
| 4 | No shell, no interpreter, no root in the image | the image contract (F11) |

### 1.3 Stakeholders

| Who | Expects |
| --- | --- |
| Administrator of an agent stack | one image and the same settings for every stack and every server, the token as a Docker secret |
| Agent in the sandbox | `git clone`, `fetch` and `push` on the usual `https://` addresses |
| Owner of the repositories | a token that nobody in the sandbox can read or use for the API |

## 2. Architecture Constraints

| Constraint | Consequence |
| --- | --- |
| Images of the family come from `mwaeckerlin/…` | built on `mwaeckerlin/nginx`, compiled on the build-only `mwaeckerlin/very-base`, shipped on `mwaeckerlin/scratch` |
| The runtime has no shell | the configuration is written by `run-git-proxy`, a static C++ program, which also reloads nginx |
| nginx cannot read a file into a header | `run-git-proxy` reads the token files and writes the Basic credentials into the configuration of the container |
| A token never stands in the sandbox, on a command line or in a log | tokens come from files, the log format holds no header and no query |
| The gateways of the three agent stacks are separate projects | the proxy is an image of its own, which each stack adds as a service |

## 3. Context and Scope

### 3.1 Business Context

![git-proxy context](git-proxy-context.svg)

<details>
<summary>PlantUML source</summary>

```plantuml
@startuml git-proxy-context
left to right direction
node "Sandbox" as sandbox
node "mwaeckerlin/git-proxy" as proxy
node "Code hosting service" as github
node "GitLab server" as gitlab
node "Gitea server" as gitea
actor "Administrator" as admin
sandbox --> proxy : git smart HTTP,\nno credential
proxy --> github : HTTPS, Basic token
proxy --> gitlab : HTTPS, Basic token
proxy --> gitea : HTTPS, Basic token
admin --> proxy : hosts, token files
@enduml
```

</details>

| Partner | Exchanged |
| --- | --- |
| Sandbox | git smart HTTP on `http://<proxy>:8080/<host>[/<path>]/<owner>/<repo>[.git]/…`, without credentials |
| Git server | the same request on `https://<host>[/<path>]/…` with `Authorization: Basic <user>:<token>` |
| Administrator | the settings of [README.md](README.md), section Configuration, and the token files |

### 3.2 Technical Context

| Interface | Protocol | Default |
| --- | --- | --- |
| Proxy | HTTP on port 8080, IPv4 and IPv6, not published | reached on the internal network of the sandbox |
| Git servers | HTTPS with verified certificates, or HTTP for an `http://` entry | resolved per request through `GIT_PROXY_RESOLVER`, `127.0.0.11` |
| Tokens | one file per host in `GIT_PROXY_TOKEN_DIR` | `/run/secrets`, Docker secrets |
| Log | access log to standard output, errors to standard error | method, path, status, size, duration |
| Health check | `run-git-proxy --health` asks port 8080 of the container | healthy when nginx answers with an HTTP status |

## 4. Solution Strategy

| Goal | Answer |
| --- | --- |
| Token outside the sandbox | the sandbox rewrites the addresses with `url.<proxy>/<host>/.insteadOf`, the proxy adds the token |
| Token only for git | one regular expression per host matches the three git requests on a repository path, everything else answers 404 |
| One image for every stack | an image of its own instead of a route in the three gateways, whose processes are OpenCode's front process, the Python gateway of hermes-agent and the Node gateway of OpenClaw |
| Token change | `run-git-proxy` watches the token directory with inotify and reloads nginx |

## 5. Building Block View

### 5.1 Whitebox Overall System

![git-proxy building blocks](git-proxy-building-blocks.svg)

<details>
<summary>PlantUML source</summary>

```plantuml
@startuml git-proxy-building-blocks
package "mwaeckerlin" {
  package "mwaeckerlin/git-proxy" {
    component "run-git-proxy" as run
    component "Templates" as templates
    component "nginx" as nginx
    component "CA bundle" as ca
  }
  package "Base images" {
    component "mwaeckerlin/nginx" as base
    component "scratch" as scratch
  }
}
run --> templates : reads, renders
run --> nginx : starts, reloads
nginx --> ca : verifies servers
base ..> nginx : binary and libraries
scratch ..> run : runtime base
@enduml
```

</details>

| Block | Source | Responsibility |
| --- | --- | --- |
| run-git-proxy | `run-git-proxy.cpp` | checks the settings, reads the token files, writes `/etc/nginx/nginx.conf` and `/etc/nginx/ca.pem`, starts nginx, reloads it on a token change, passes signals on |
| Templates | `conf/nginx.conf`, `conf/host.conf` | the server on port 8080 with 404 for everything, one location per host with the token, the TLS verification and the rewriting of redirects |
| nginx | `mwaeckerlin/nginx` | forwards the requests, streams the bodies in both directions |
| CA bundle | the certificate authorities of the [package distribution](#package-distribution) | the trust of the TLS verification, with `GIT_PROXY_CA_FILE` appended |

### 5.2 Settings

| Variable | Default | Allowed |
| --- | --- | --- |
| `GIT_PROXY_HOSTS` | empty | entries `[http://\|https://][<user>@]<host>[:<port>][/<path>]` |
| `GIT_PROXY_TOKEN_DIR` | `/run/secrets` | an absolute path other than `/etc/nginx` and `/etc/git-proxy` |
| `GIT_PROXY_CA_FILE` | empty | a readable PEM file with a certificate |
| `GIT_PROXY_RESOLVER` | `127.0.0.11` | IPv4 addresses and IPv6 addresses in brackets, each with an optional `:<port>`, separated by spaces |
| `GIT_PROXY_TIMEOUT` | `3600` | seconds, a number above 0 |
| `GIT_PROXY_MAX_BODY_SIZE` | `0` | digits with an optional `k`, `m` or `g`; `0` is no limit |

## 6. Runtime View

### 6.1 Container Start

`run-git-proxy` sets the umask 077, parses `GIT_PROXY_HOSTS`, sorts the entries with a path before those without, reads one token per host, builds the CA bundle and renders both templates into memory. Only when every value is accepted does it write `/etc/nginx/ca.pem` and `/etc/nginx/nginx.conf`, each beside the target and renamed over it, with the mode 0600. It then forks nginx with the forwarded signals still blocked, so a signal that arrives before nginx has set its handlers waits for them, and waits on a signalfd and an inotify watch of the token directory. As PID 1 it reaps every child that ends and ends with nginx.

### 6.2 A Push

![git-proxy push](git-proxy-push.svg)

<details>
<summary>PlantUML source</summary>

```plantuml
@startuml git-proxy-push
participant "git in the sandbox" as git
participant "git-proxy" as proxy
participant "Git server" as server
git -> proxy : GET /<host>/<owner>/<repo>.git/info/refs?service=git-receive-pack
proxy -> server : GET https://<host>/<owner>/<repo>.git/info/refs, Authorization: Basic
server --> proxy : 200, references
proxy --> git : 200, references
git -> proxy : POST /<host>/<owner>/<repo>.git/git-receive-pack, pack
proxy -> server : POST, Authorization: Basic, pack streamed
server --> proxy : 200, report
proxy --> git : 200, report
@enduml
```

</details>

### 6.3 Token Change

An event in the token directory makes `run-git-proxy` build the whole configuration again. A host whose token file no longer exists is left out, so its requests reach the location that answers 404. Where every remaining token is accepted it writes the files and sends `SIGHUP` to nginx, whose new workers carry the new token; where a token file cannot be read or holds a wrong value, it logs the reason and leaves the running configuration in place.

## 7. Deployment View

### 7.1 Stacks

| File | Use |
| --- | --- |
| `docker-compose.yml` | the proxy without hosts on an internal network `sandbox` and a network `internet`, no published port |
| `tests/e2e/docker-compose.yml` | the certificate authority made at start in a volume, Gitea over HTTPS, the same Gitea below `/gitea` of `git.example.org`, the GitHub simulator, GitLab CE in the profile `gitlab`, six proxies with different settings, the runner as the sandbox, setup and operator |
| `tests/config/docker-compose.yml` | the image under test, built from this project, and an image on it with token files of no value |

### 7.2 Agent Stacks

Each of the stacks of OpenCode, Hermes and OpenClaw adds the proxy as a service on a network it shares with its sandbox alone and on a network with a route to the git servers, with one Docker secret per host. The sandbox of OpenCode runs its commands as child processes, so `GIT_CONFIG_COUNT`, `GIT_CONFIG_KEY_<n>` and `GIT_CONFIG_VALUE_<n>` in its environment reach git. The sandboxes of Hermes and OpenClaw run commands in SSH sessions, which read `/etc/environment` and not the environment of the container, so their start scripts write the same values there or into `/etc/gitconfig`.

### 7.3 Build and Publishing

The [shared workflow](#shared-workflow) builds the image on every push to `master` and from an hourly check when a base image changed or the image is a week old, runs `npm test` per architecture, and publishes it for amd64 and arm64 to the [image registry](#image-registry) as `latest`, `YYYYMMDD`, `<version>` and `<version>-YYYYMMDD`.

## 8. Cross-cutting Concepts

### 8.1 Security

- The proxy publishes no port; whoever reaches it acts with its tokens.
- Of the headers of a client only `Content-Type`, `Content-Encoding`, `Content-Length`, `Accept`, `Accept-Encoding`, `User-Agent` and `Git-Protocol` reach a server; its credentials, `Proxy-Authorization`, `Cookie`, `X-Forwarded-*`, `X-Original-URL`, `X-HTTP-Method-Override` and every other header stay with the proxy, and `Set-Cookie` of a server never reaches the client.
- The host of a request comes from its path alone: a `Host` header, an absolute-form request line, `CONNECT` and an `@` in the path choose no server, and a redirect of a server to another host is passed on unchanged and never followed.
- The access log holds no header and no query; the error log of nginx names the request line of a failed request, query included, and no credential the proxy adds.
- Each of the three git addresses takes its one method, `GET` for `info/refs` and `POST` for the packs; every other method answers 403.
- The connection to an `https` server uses TLS 1.2 or 1.3.
- Every value of the environment and every token file is checked before it reaches the configuration; a token is written only as Base64 of `<user>:<token>`, which holds no character nginx reads as syntax.
- Messages name the setting and the file, never the token of a file, never the entry that holds a password, never the path of an entry, and show the user of an entry as `<user>`; a host that is a single word without a dot of 24 or more characters, which may be a token written alone, appears as `an entry`.
- The configuration files are readable by the user of the container alone.
- A deleted token file takes its host out of the configuration, so a revoked token is not sent any more; a broken one keeps the running configuration.

### 8.2 Tests

`npm test` runs the docs contract, the compose contract, the audit of the Python requirements of the end-to-end runner (`npm run test:audit`, pip-audit in a throwaway container), the image contract, the config contract and both end-to-end groups, and a red group does not stop the next; [TESTS.md](TESTS.md) maps every test to its feature.

## 9. Architecture Decisions

| # | Decision | Reason | Cost |
| --- | --- | --- | --- |
| 9.1 | An image of its own instead of a route in each gateway | the three gateways are three different programs, two of them foreign software that is configured and never patched; one image carries one implementation, one test suite and one set of settings | one more service per stack |
| 9.2 | nginx instead of an own HTTP server | streaming of chunked bodies, TLS verification and redirects come from a server that does nothing else; the family already ships it headless | the configuration is written by a program, because nginx reads neither files into headers nor environment variables |
| 9.3 | Only three requests per repository path | a token of GitLab or Gitea also opens the API on the same host | Git LFS and the dumb HTTP protocol are not forwarded |
| 9.4 | Token file per host, entry per host and path | a Docker secret has one target, and one token per server is what the servers hand out | two paths on one host share one token |
| 9.5 | Reload on a changed token file | an installation token of a GitHub App expires after one hour | a supervisor process stays PID 1 beside nginx |
| 9.6 | A deleted token file removes its host, a broken one keeps the running configuration | a deleted file is the way to stop the use of a token at once, while a typo in a new token must not stop every git request | until a broken file is right again, the token of before is sent |

## 10. Quality Requirements

### 10.1 Quality Scenarios

| # | Stimulus | Expected reaction | Test |
| --- | --- | --- | --- |
| 10.1.1 | the sandbox asks `/gitea:3000/api/v1/user` | 404, the API is not reached | `test_address_that_is_no_git_request_answers_404` |
| 10.1.2 | a wrong token | the 401 of the server reaches git | `test_wrong_token_is_refused_by_github_with_its_recorded_answer` |
| 10.1.3 | a server with a certificate of an unknown CA | 502, the token is not sent | `test_server_with_unknown_certificate_is_refused` |
| 10.1.4 | `x-access-token:hunter2/x@github.com/mirror` in `GIT_PROXY_HOSTS` | the start stops, the message shows no password | `password_slash_refused` |
| 10.1.5 | the token file is replaced while the proxy runs | the next request carries the new token | `test_new_token_is_used_without_restart` |
| 10.1.6 | the token file is deleted while the proxy runs | the host answers 404, the token is not sent | `test_deleted_token_file_removes_the_host` |
| 10.1.7 | a git server stays silent longer than `GIT_PROXY_TIMEOUT` | 504 | `test_timeout_answers_504` |

## 11. Risks and Technical Debt

### 11.1 Risks

| Risk | Effect | What reduces it |
| --- | --- | --- |
| A port of the proxy published on a host | everybody who reaches the host acts with the tokens | the compose contract, the README |
| A token with more rights than git needs | the owner of the token loses nothing through the proxy, since it forwards only git, but the token is worth more where it leaks elsewhere | the README names the rights each server needs |
| An `http://` entry to a server on another machine | the token travels unencrypted | the README limits `http://` to the same Docker network |

### 11.2 Technical Debt

- Git LFS is not forwarded.

## 12. Glossary

### 12.1 Terms

| Term | Meaning |
| --- | --- |
| <a id="git-smart-http"></a>Git smart HTTP | the protocol of `git` over HTTP: `GET …/info/refs?service=…`, `POST …/git-upload-pack` for clone and fetch, `POST …/git-receive-pack` for push |
| <a id="installation-token"></a>Installation token | the token of a GitHub App for one installation, valid for one hour, sent as `x-access-token:<token>` |
| <a id="headless"></a>Headless | an image without a shell, without busybox and without perl |
| <a id="shared-workflow"></a>Shared workflow | `mwaeckerlin/scratch/.github/workflows/docker-image.yml`, called by `.github/workflows/docker.yml`, running on the [CI service](#ci-service) |

### 12.2 Logical Designations

<table>
<thead><tr><th>Logical designation</th><th>Description</th><th>Company in the UK</th><th>Company in Switzerland</th></tr></thead>
<tbody>
<tr><td><a id="code-hosting-service"></a>Code hosting service</td><td>GitHub, whose git servers the proxy reaches and whose refusals the simulator answers with</td><td colspan="2">GitHub, Inc.</td></tr>
<tr><td><a id="package-distribution"></a>Package distribution</td><td>Alpine Linux, whose certificate authorities and compiler the image uses</td><td colspan="2">Alpine Linux project, no company</td></tr>
<tr><td><a id="container-engine"></a>Container engine</td><td>Docker Engine, which runs the image and the test stacks and resolves service names at <code>127.0.0.11</code></td><td colspan="2">Docker, Inc.</td></tr>
<tr><td><a id="image-registry"></a>Image registry</td><td>Docker Hub, where the image is published</td><td colspan="2">Docker, Inc.</td></tr>
<tr><td><a id="ci-service"></a>CI service</td><td>GitHub Actions, which runs the shared workflow</td><td colspan="2">GitHub, Inc.</td></tr>
</tbody>
</table>
