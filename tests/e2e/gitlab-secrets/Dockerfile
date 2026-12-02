# Makes the secrets the GitLab components share at the start of the stack, in
# the volume mounted at /secrets; they exist for this stack only.
FROM alpine
RUN apk add --no-cache openssl
RUN adduser -D -H secrets
RUN mkdir /secrets
RUN chown secrets:secrets /secrets
COPY make-secrets.sh /usr/local/bin/make-secrets.sh
USER secrets
CMD ["sh", "/usr/local/bin/make-secrets.sh"]
