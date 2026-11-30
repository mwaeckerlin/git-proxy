"""F3, F7: what the server receives from the proxy, and the request forms a
client can use to make the proxy ask another host or carry a header that
steers a server. The GitHub simulator reports the headers it received
(tests/e2e/github/headers.cgi)."""
import pytest

from conftest import PROXY, raw_request, received_by_server, request

HEADERS = "/github.com/owner/headers.git/info/refs?service=git-upload-pack"
SERVER_HEADERS = "/owner/headers.git/info/refs?service=git-upload-pack"
# what git sends and the proxy passes, and what nginx adds itself
PASSED = {"authorization", "content-type", "content-length", "content-encoding", "accept",
          "accept-encoding", "user-agent", "git-protocol", "host", "connection"}
FORBIDDEN = {
    "Cookie": "session=stolen",
    "Proxy-Authorization": "Basic Z3Vlc3NlZDpndWVzc2Vk",
    "X-Original-URL": "/api/v3/user",
    "X-Rewrite-URL": "/api/v3/user",
    "X-HTTP-Method-Override": "DELETE",
    "X-Forwarded-For": "10.1.2.3",
    "X-Forwarded-Host": "evil.example.org",
    "X-Forwarded-Proto": "https",
    "X-Real-IP": "10.1.2.3",
    "X-WEBAUTH-USER": "admin",
    "Forwarded": "for=10.1.2.3;host=evil.example.org",
    "Via": "1.1 evil",
}


def test_the_headers_git_sends_reach_the_server_with_the_token_of_the_proxy():
    answer = request(PROXY, "GET", HEADERS, headers={"User-Agent": "git/2.47.0", "Accept": "*/*",
                                                     "Git-Protocol": "version=2",
                                                     "Authorization": "Basic Z3Vlc3NlZDpndWVzc2Vk"})
    report = received_by_server(answer)
    # the server sees the path below its own host: the proxy removed «/github.com»
    assert report["request"] == "GET " + SERVER_HEADERS
    assert report["authorization"] == "present"
    assert report["user-agent"] == "git/2.47.0"
    assert report["accept"] == "*/*"
    assert report["git-protocol"] == "version=2"
    assert report["host"] == "github.com"


def test_content_type_content_encoding_and_accept_encoding_reach_the_server():
    """The headers of a git request that describe its body and the answer it
    accepts: a push body is gzip-compressed and typed."""
    report = received_by_server(request(PROXY, "GET", HEADERS, headers={
        "Content-Type": "application/x-git-upload-pack-request", "Content-Encoding": "gzip",
        "Accept-Encoding": "gzip, deflate"}))
    assert report["content-type"] == "application/x-git-upload-pack-request", report
    assert report["content-encoding"] == "gzip", report
    assert report["accept-encoding"] == "gzip, deflate", report


@pytest.mark.parametrize("name", sorted(FORBIDDEN))
def test_no_other_header_of_the_client_reaches_the_server(name):
    """Cookie and Proxy-Authorization of the client never reach the server,
    nor does a header that steers a server or a reverse proxy in front of it."""
    report = received_by_server(request(PROXY, "GET", HEADERS, headers={name: FORBIDDEN[name]}))
    assert name.lower() not in report, report
    assert set(report) - {"request"} <= PASSED, sorted(set(report) - {"request"} - PASSED)
    assert report["authorization"] == "present"


def test_query_reaches_the_server_and_marks_the_log_check():
    """The query goes to the server unchanged. tests/run-e2e.sh then looks for
    the marker Q123 in the logs of the proxies: the access log holds the path
    of this request and not its query."""
    path = "/github.com/owner/headers.git/info/refs"
    report = received_by_server(request(PROXY, "GET", path + "?service=git-upload-pack&marker=Q123"))
    assert report["request"] == "GET /owner/headers.git/info/refs?service=git-upload-pack&marker=Q123"


def test_every_forbidden_header_at_once_reaches_nothing():
    report = received_by_server(request(PROXY, "GET", HEADERS, headers=FORBIDDEN))
    assert set(report) - {"request"} <= PASSED, sorted(set(report) - {"request"} - PASSED)


def test_a_spoofed_host_header_does_not_choose_the_server():
    """The host a request goes to comes from its path alone."""
    report = received_by_server(request(PROXY, "GET", HEADERS, headers={"Host": "gitea:3000"}))
    assert report["host"] == "github.com"
    assert request(PROXY, "GET", "/evil.example.org/owner/repo.git/info/refs", headers={"Host": "github.com"}).status == 404


def test_an_absolute_form_request_line_does_not_choose_the_server():
    head = (f"GET http://gitea:3000{HEADERS} HTTP/1.1\r\nHost: gitea:3000\r\nConnection: close\r\n\r\n").encode()
    report = received_by_server(raw_request(PROXY, head))
    assert report["host"] == "github.com"
    head = b"GET http://github.com/ HTTP/1.1\r\nHost: github.com\r\nConnection: close\r\n\r\n"
    assert raw_request(PROXY, head).status == 404


def test_connect_is_refused():
    head = b"CONNECT github.com:443 HTTP/1.1\r\nHost: github.com:443\r\nConnection: close\r\n\r\n"
    status = raw_request(PROXY, head).status
    assert 400 <= status < 500, status


@pytest.mark.parametrize("path", [
    "/github.com@evil.example.org/owner/repo.git/info/refs",
    "/@evil.example.org/github.com/owner/repo.git/info/refs",
    "/github.com/owner@evil.example.org/repo.git/info/refs",
    "/github.com/owner%40evil.example.org/repo.git/info/refs",
    "/github.com/owner/repo.git@evil.example.org/info/refs",
    "/github.com/owner/repo.git/info/refs@evil.example.org",
])
def test_at_sign_in_the_path_reaches_no_server(path):
    """The token goes to the host of the entry and to no host an `@` names."""
    answer = request(PROXY, "GET", path + "?service=git-upload-pack")
    assert answer.status == 404, answer.text


def test_redirect_to_a_foreign_host_is_passed_on_unchanged_and_not_followed():
    """The proxy follows no redirect, so the token goes to no other host; the
    client gets the address as the server wrote it."""
    answer = request(PROXY, "GET", "/github.com/owner/moved.git/info/refs?service=git-upload-pack")
    assert answer.status == 302, answer.text
    assert answer.header("Location") == ["https://foreign.example.net/owner/moved.git/info/refs?service=git-upload-pack"]
    assert not any("authorization" in key.lower() for key, _ in answer.headers)
