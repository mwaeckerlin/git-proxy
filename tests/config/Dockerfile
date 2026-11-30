# The image under test with token files of no value: tokens/ holds a file per
# host the contract names, among them an empty one and one with a space;
# not-a-ca.txt holds no certificate
FROM mwaeckerlin/git-proxy
COPY tokens /tokens
COPY not-a-ca.txt /etc/not-a-ca.txt
ENV GIT_PROXY_TOKEN_DIR="/tokens"
