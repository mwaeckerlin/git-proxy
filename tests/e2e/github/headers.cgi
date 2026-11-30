#!/bin/sh
# what the server received: the request line and every header, one per line
# in lower case; the value of Authorization stays here, so the report holds no
# token and the search of the sandbox's output for tokens stays meaningful
printf 'Content-Type: text/plain\r\n\r\n'
printf 'request: %s %s\n' "${REQUEST_METHOD}" "${REQUEST_URI}"
[ -z "${CONTENT_TYPE:-}" ] || printf 'content-type: %s\n' "${CONTENT_TYPE}"
[ -z "${CONTENT_LENGTH:-}" ] || printf 'content-length: %s\n' "${CONTENT_LENGTH}"
env | while IFS='=' read -r name value; do
    case "${name}" in
        HTTP_AUTHORIZATION) printf 'authorization: present\n' ;;
        HTTP_*) printf '%s: %s\n' "$(printf '%s' "${name#HTTP_}" | tr 'A-Z_' 'a-z-')" "${value}" ;;
    esac
done
