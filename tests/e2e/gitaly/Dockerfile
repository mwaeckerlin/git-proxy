# Gitaly of the Cloud Native GitLab release the compose file names, with the
# configuration of the test stack; the shared secrets come from the volume
# gitlab-secrets at /etc/gitlab-secrets.
ARG CNG_REGISTRY
ARG CNG_TAG
FROM ${CNG_REGISTRY}/gitaly:${CNG_TAG}
COPY --chown=git:git config.toml.tpl /etc/gitaly/config.toml.tpl
USER git
