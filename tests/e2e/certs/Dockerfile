# Makes the certificate authority of the test stack and the server
# certificates signed by it at the start of the stack, in the volume mounted
# at /certs; the keys exist for this stack only.
FROM alpine
RUN apk add --no-cache openssl
RUN adduser -D -H certs
RUN mkdir /certs
RUN chown certs:certs /certs
COPY make-certs.sh /usr/local/bin/make-certs.sh
USER certs
CMD ["sh", "/usr/local/bin/make-certs.sh"]
