# Workhorse of the Cloud Native GitLab release the compose file names, with the
# configuration of the test stack; the shared secrets come from the volume
# gitlab-secrets at /etc/gitlab-secrets.
ARG CNG_REGISTRY
ARG CNG_TAG
FROM ${CNG_REGISTRY}/gitlab-workhorse-ce:${CNG_TAG}
COPY --chown=git:git templates/ /srv/gitlab-e2e/templates/
ENV CONFIG_TEMPLATE_DIRECTORY=/srv/gitlab-e2e/templates \
    CONFIG_DIRECTORY=/srv/gitlab/config
USER git
