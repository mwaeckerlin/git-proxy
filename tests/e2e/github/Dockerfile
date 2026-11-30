# GitHub simulator: github.com cannot run in Docker. Real git smart HTTP
# through git-http-backend for the repository owner/repo, behind the
# credential check of github.com for an installation token
# (x-access-token:<token>), with the answers recorded from github.com for a
# request without and with a wrong token (see nginx.conf).
FROM nginxinc/nginx-unprivileged:alpine
USER root
RUN apk add --no-cache git git-daemon fcgiwrap spawn-fcgi curl
RUN test -x /usr/libexec/git-core/git-http-backend
RUN git config --system user.name simulator
RUN git config --system user.email simulator@example.org
RUN git config --system init.defaultBranch master
RUN git init --bare /srv/git/owner/repo.git
RUN git -C /srv/git/owner/repo.git config http.receivepack true
RUN git clone /srv/git/owner/repo.git /tmp/repo
RUN echo "repository of the GitHub simulator" > /tmp/repo/README.md
RUN git -C /tmp/repo add README.md
RUN git -C /tmp/repo commit -m "first commit"
RUN git -C /tmp/repo push origin master
RUN rm -rf /tmp/repo
RUN chown -R nginx:nginx /srv/git
COPY nginx.conf /etc/nginx/nginx.conf
COPY start.sh /start.sh
COPY slow.cgi /usr/local/bin/slow.cgi
COPY headers.cgi /usr/local/bin/headers.cgi
RUN chmod 755 /usr/local/bin/slow.cgi /usr/local/bin/headers.cgi
USER nginx
CMD ["sh", "/start.sh"]
