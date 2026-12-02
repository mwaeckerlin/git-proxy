# Contributing

## Tests

`npm test` runs `tests/run-all.sh`, which runs the groups of [TESTS.md](TESTS.md) one after the other and goes on after a red group, so one run names every group that fails. The family chains the groups in `package.json` with `&&`, which stops at the first red group; the end-to-end groups take several minutes each, and GitLab CE more than ten, so a stop at the first failure would hide the result of every later group until the next run. `npm test -- --from <group> --to <group>` repeats a part, such as the groups that failed.

Every container of the test stacks runs as an unprivileged user, GitLab CE included, which the stack builds from the Cloud Native GitLab images. A service that cannot do that needs a comment `root-required` with the decision of the maintainer, which `tests/unprivileged-contract.sh` checks. No test stack mounts a directory of the host; the certificates and the token files of the end-to-end stack live in named volumes, which `tests/run-e2e.sh` removes with the stack.

## Startup program

`run-git-proxy.cpp` is compiled in the build stage with `-Wall -Wextra -Werror`, so a warning stops the build. It reads every setting, writes the configuration from the templates in `conf/`, where every `@NAME@` is a value it fills in, and supervises nginx as PID 1.
