FROM mwaeckerlin/very-base AS build
RUN $PKG_INSTALL g++
WORKDIR /build
COPY run-git-proxy.cpp .
RUN g++ -static -Os -std=c++20 -Wall -Wextra -Werror -Wl,-s -o run-git-proxy run-git-proxy.cpp
RUN mkdir -p /root/usr/bin /root/etc/ssl/certs
RUN cp run-git-proxy /root/usr/bin/run-git-proxy
# the certificate authorities of the package distribution, which the image of
# mwaeckerlin/nginx does not carry
RUN cp /etc/ssl/certs/ca-certificates.crt /root/etc/ssl/certs/ca-certificates.crt

FROM mwaeckerlin/nginx AS assemble
COPY --from=build /root /
COPY conf /etc/git-proxy

#### build the final image ####
# no shell and nothing that is not required, as mwaeckerlin/nginx
FROM mwaeckerlin/scratch
ENV CONTAINERNAME="git-proxy"
ENV GIT_PROXY_HOSTS="" \
    GIT_PROXY_TOKEN_DIR="/run/secrets" \
    GIT_PROXY_CA_FILE="" \
    GIT_PROXY_RESOLVER="127.0.0.11" \
    GIT_PROXY_TIMEOUT="3600" \
    GIT_PROXY_MAX_BODY_SIZE="0"
EXPOSE 8080
COPY --from=assemble / /
# exec form: the image has no shell and no curl
HEALTHCHECK --interval=30s --timeout=5s --start-period=10s --retries=3 \
  CMD ["/usr/bin/run-git-proxy", "--health"]
CMD ["/usr/bin/run-git-proxy"]
