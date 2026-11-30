# A reverse proxy in front of Gitea under the name git.example.org, which
# serves it below /gitea and removes the prefix before it forwards
FROM nginxinc/nginx-unprivileged:alpine
USER root
RUN apk add --no-cache curl
COPY nginx.conf /etc/nginx/nginx.conf
USER nginx
