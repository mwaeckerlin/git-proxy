#!/bin/sh
# Makes a certificate authority and the server certificates of gitea,
# github.com and git.example.org in /certs, once per volume, so every fresh
# stack gets certificates that are valid for 30 days from its start.
set -eu
cd /certs
[ -f ca.pem ] && exit 0
openssl req -x509 -newkey rsa:2048 -nodes -days 30 -subj "/CN=git-proxy e2e CA" -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign,cRLSign" -keyout ca.key -out ca.next
for name in gitea github.com git.example.org; do
    openssl req -newkey rsa:2048 -nodes -subj "/CN=${name}" -keyout "${name}.key" -out "${name}.csr"
    printf 'subjectAltName=DNS:%s\nbasicConstraints=CA:FALSE\nkeyUsage=critical,digitalSignature,keyEncipherment\nextendedKeyUsage=serverAuth\n' "${name}" > "${name}.ext"
    openssl x509 -req -in "${name}.csr" -CA ca.next -CAkey ca.key -CAcreateserial -days 30 -extfile "${name}.ext" -out "${name}.pem"
done
# the servers read their keys as users of their own; the keys belong to this stack alone
chmod 644 ./*.pem ./*.key
# ca.pem is written last, so a start that broke off makes everything again
mv ca.next ca.pem
