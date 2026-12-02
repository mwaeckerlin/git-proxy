# Rails of the Cloud Native GitLab release the compose file names, from its
# webservice image, which also holds the migration job /scripts/db-migrate;
# with the configuration of the test stack and the setup the runner calls.
# The shared secrets come from the volume gitlab-secrets at /etc/gitlab-secrets.
ARG CNG_REGISTRY
ARG CNG_TAG
FROM ${CNG_REGISTRY}/gitlab-webservice-ce:${CNG_TAG}
COPY --chown=git:git templates/ /srv/gitlab-e2e/templates/
COPY --chown=git:git gitlab-setup.rb /srv/gitlab-e2e/gitlab-setup.rb
ENV CONFIG_TEMPLATE_DIRECTORY=/srv/gitlab-e2e/templates \
    CONFIG_DIRECTORY=/srv/gitlab/config
USER git
