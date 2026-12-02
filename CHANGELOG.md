- 2026-12-02 **1.0.6**
    - The end-to-end GitLab sets a password nobody knows for root, which ends the initial setup of GitLab that redirected the sign-in page with 302, and its wait for the web server accepts that redirect as an answer of Rails

- 2026-12-02 **1.0.5**
    - `npm test` no longer runs `npm run build` before its checks; the checks still build a private test image of their own
    - New test groups `pipeline` (no test script builds an image), `ownership` (a test stack is removed only when every container, volume and network of it carries the label of the checkout, and every run cleans up on every way out) and `unprivileged` (every helper image and container of the tests runs as an unprivileged user)
    - The end-to-end GitLab runs from the Cloud Native GitLab images (secrets, PostgreSQL, Redis, Gitaly, migrations, Rails, Workhorse) as an unprivileged user in place of the GitLab CE image that runs as root, and is reached as `gitlab:8181`

- 2026-12-01 **1.0.4**
    - A push never cancels a run that a person started by hand

- 2026-12-01 **1.0.3**
    - A push cancels the running pipeline of an earlier commit of the same branch

- 2026-12-01 **1.0.2**
    - The README separates sandbox use, administration and development, explains Basic authentication and links to the token providers' documentation.

- 2026-12-01 **1.0.1**
    - The end-to-end tests of the headers and the query match what the git server sees, and the wait for the GitLab start in the end-to-end stack no longer stops on a closed pipe and continues when GitLab answers its sign-in page without the expected log line

- 2026-11-30 **1.0.0**
    - git clone, fetch and push over HTTPS from a sandbox without a token: the proxy adds the token of each configured GitHub, GitLab or Gitea server, read from a Docker secret, and forwards only the requests of git to it
    - every host that is not configured, every address that is no git request and the API of every server answer 404; a git request with another method than the one git uses answers 403
    - the certificate of every server is verified, with an own certificate authority where one is configured; an `http://` entry reaches a server in the same Docker network unencrypted
    - a server below a path of a reverse proxy, such as a Gitea below `/gitea`, is configured with that path
    - a renamed repository is cloned under its old name, its redirect followed through the proxy
    - no cookie of a server reaches the sandbox; of the headers of the sandbox only those git sends reach a server, so no credential, cookie, `X-Forwarded-*` or other steering header does
    - a `Host` header, an absolute request address, `CONNECT` and an `@` in the address choose no server, and a redirect of a server to another host reaches the sandbox unchanged and is not followed
    - the image reports `healthy` once the proxy answers
    - a token file that changes while the proxy runs is taken over without a restart; a deleted token file takes its host out of service until the file is back, and a broken one keeps the token of before
    - the DNS servers, the timeout for a silent server and a limit for the size of a request are settings, with the resolver of Docker, one hour and no limit as defaults
    - every setting is checked at start, and no message shows a password or the user of an entry; an entry that holds a token alone, such as the 40 hexadecimal digits of a Gitea token, is named «an entry», and a message never shows the path of an entry
