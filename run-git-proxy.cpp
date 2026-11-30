/**

  run-git-proxy -- start program of the git-proxy image. The image has no
  shell, so everything happens here:

    1. Read GIT_PROXY_HOSTS, one entry per git server, separated by spaces,
       commas or line breaks:

           [http://|https://][<user>@]<host>[:<port>][/<path>]

       The scheme defaults to https, the user to "git". A path is the prefix
       under which a reverse proxy in front of the server serves it.
    2. Read the token of every host from the file GIT_PROXY_TOKEN_DIR/<host>,
       with ":<port>" where the entry names a port.
    3. Write /etc/nginx/nginx.conf from /etc/git-proxy/nginx.conf with one
       /etc/git-proxy/host.conf block per host, and /etc/nginx/ca.pem from the
       system bundle and GIT_PROXY_CA_FILE.
    4. Start nginx, write the configuration again and reload nginx when a file
       in GIT_PROXY_TOKEN_DIR changes, pass termination signals on, reap every
       child and end with nginx.

  Every value is checked before the first file is written; a wrong value stops
  the start with a message that names the setting and never shows a token or
  the user of an entry. While nginx runs, a token file that is deleted removes
  its host from the configuration, so the host answers 404; a token file that
  cannot be read or holds a wrong value leaves the running configuration in
  place.

  With arguments, they are passed to nginx after the configuration is written,
  and nginx replaces this program: `run-git-proxy -t` checks the configuration.
  `run-git-proxy --health` is the health check of the image: it asks port 8080
  of the container and ends 0 when nginx answers with an HTTP status line.

 */

#include <arpa/inet.h>
#include <netinet/in.h>
#include <poll.h>
#include <signal.h>
#include <sys/socket.h>
#include <sys/inotify.h>
#include <sys/signalfd.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <unistd.h>

#include <algorithm>
#include <cerrno>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <map>
#include <set>
#include <sstream>
#include <stdexcept>
#include <string>
#include <system_error>
#include <vector>

namespace fs = std::filesystem;

namespace {

const char *NGINX = "/usr/sbin/nginx";
const char *TEMPLATE_DIR = "/etc/git-proxy";
const char *TARGET_DIR = "/etc/nginx";
const char *SYSTEM_CA = "/etc/ssl/certs/ca-certificates.crt";

struct Host {
  std::string entry;  // as written in GIT_PROXY_HOSTS
  std::string scheme; // http or https
  std::string user;   // user name of the Basic credentials
  std::string name;   // host name without port
  std::string host;   // host name with ":<port>" where given
  std::string path;   // "/<path>" where given, else empty
};

struct Config {
  std::string nginx;
  std::string ca;
  std::string token_dir;
  size_t hosts;
};

std::string env(const char *name, const std::string &fallback = "") {
  const char *value = std::getenv(name);
  return value ? std::string(value) : fallback;
}

bool only(const std::string &value, const std::string &allowed) {
  return value.find_first_not_of(allowed) == std::string::npos;
}

const std::string DIGITS = "0123456789";
const std::string HEX = DIGITS + "abcdefABCDEF";
const std::string ALNUM = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz" + DIGITS;

bool valid_port(const std::string &port) {
  return !port.empty() && port.size() <= 5 && only(port, DIGITS) && std::stoul(port) >= 1 &&
         std::stoul(port) <= 65535;
}

// a host name: labels of letters, digits and '-', separated by '.'
bool valid_name(const std::string &name) {
  if (name.empty() || name.size() > 253 || !only(name, ALNUM + ".-")) return false;
  std::stringstream labels(name);
  std::string label;
  size_t count = 0;
  while (std::getline(labels, label, '.')) {
    ++count;
    if (label.empty() || label.size() > 63 || label.front() == '-' || label.back() == '-') return false;
  }
  return count > 0 && name.back() != '.';
}

// a host name with an optional ":<port>"
bool valid_host(const std::string &host) {
  const auto colon = host.find(':');
  if (colon == std::string::npos) return valid_name(host);
  return valid_name(host.substr(0, colon)) && valid_port(host.substr(colon + 1));
}

// a host that a message may show: it is a host name, and not a single label
// without a dot of 24 or more characters, the length of a token of GitLab
// (`glpat-` and 20 characters) and below that of one of Gitea (40 hexadecimal
// digits), which may have been written into GIT_PROXY_HOSTS alone
bool looks_like_name(const std::string &host) {
  if (!valid_host(host)) return false;
  const std::string name = host.substr(0, host.find(':'));
  return name.find('.') != std::string::npos || name.size() < 24;
}

// how a message names the host of an entry
std::string who(const std::string &host) { return looks_like_name(host) ? host : "an entry"; }

// the entry as a message shows it: the scheme, the user as <user> and the host
// with its port, never the path, and nothing at all, an empty string, where
// the host does not look like a name
std::string shown(const std::string &entry) {
  const auto scheme = entry.find("://");
  const size_t start = scheme == std::string::npos ? 0 : scheme + 3;
  const std::string rest = entry.substr(start);
  // an '@' after the first '/' belongs to the path, not to the user
  const std::string authority = rest.substr(0, rest.find('/'));
  const auto at = authority.rfind('@');
  const std::string host = at == std::string::npos ? authority : authority.substr(at + 1);
  if (!looks_like_name(host)) return "";
  return entry.substr(0, start) + (at == std::string::npos ? "" : "<user>@") + host;
}

// the entry as the start of a message names it
std::string named_entry(const std::string &entry) {
  const std::string text = shown(entry);
  return text.empty() ? "GIT_PROXY_HOSTS entry: " : "GIT_PROXY_HOSTS entry '" + text + "': ";
}

Host parse_host(const std::string &entry) {
  const std::string form = "the form is [http://|https://][user@]host[:port][/path]";
  const std::string named = named_entry(entry);
  Host host{entry, "https", "git", "", "", ""};
  std::string rest = entry;
  if (rest.rfind("https://", 0) == 0) {
    rest = rest.substr(8);
  } else if (rest.rfind("http://", 0) == 0) {
    host.scheme = "http";
    rest = rest.substr(7);
  } else if (rest.find("://") != std::string::npos) {
    throw std::runtime_error(named + "only http:// and https:// are allowed, " + form);
  }
  // a password may hold any character, so the message names the host only
  // where what follows the last '@' is one, and never the entry
  if (const auto at = rest.rfind('@'); at != std::string::npos && rest.substr(0, at).find(':') != std::string::npos) {
    const std::string after = rest.substr(at + 1, rest.find('/', at) - at - 1);
    throw std::runtime_error("GIT_PROXY_HOSTS: " +
                             (looks_like_name(after) ? "the entry for " + after : std::string("an entry")) +
                             " holds a password, which does not belong there; the token comes from its file");
  }
  if (const auto slash = rest.find('/'); slash != std::string::npos) {
    std::string path = rest.substr(slash);
    rest = rest.substr(0, slash);
    while (!path.empty() && path.back() == '/') path.pop_back();
    std::stringstream segments(path.substr(path.empty() ? 0 : 1));
    std::string segment;
    while (std::getline(segments, segment, '/')) {
      if (segment.find('@') != std::string::npos)
        throw std::runtime_error(named + "the path holds no '@'; a user stands before the host: user@host/path");
      if (segment.empty() || segment.front() == '.' || segment.front() == '-' || !only(segment, ALNUM + "._-"))
        throw std::runtime_error(named +
                                 "the path holds segments of letters, digits, '.', '_' and '-' that start "
                                 "with a letter, a digit or '_'");
    }
    host.path = path;
  }
  if (const auto at = rest.find('@'); at != std::string::npos) {
    host.user = rest.substr(0, at);
    rest = rest.substr(at + 1);
    if (host.user.empty() || !only(host.user, ALNUM + "._~-"))
      throw std::runtime_error(named + "the user holds letters, digits, '.', '_', '~' and '-' only");
  }
  std::string port;
  if (const auto colon = rest.find(':'); colon != std::string::npos) {
    port = rest.substr(colon + 1);
    rest = rest.substr(0, colon);
    if (!valid_port(port)) throw std::runtime_error(named + "the port is a number from 1 to 65535");
  }
  if (!valid_name(rest)) throw std::runtime_error(named + form);
  host.name = rest;
  host.host = port.empty() ? rest : rest + ":" + port;
  return host;
}

std::vector<Host> parse_hosts(const std::string &value) {
  std::vector<Host> hosts;
  std::set<std::string> seen;
  std::string entry;
  auto add = [&]() {
    if (entry.empty()) return;
    Host host = parse_host(entry);
    if (!seen.insert(host.host + host.path).second)
      throw std::runtime_error("GIT_PROXY_HOSTS names " + who(host.host) +
                               (looks_like_name(host.host) ? host.path : "") + " twice");
    hosts.push_back(host);
    entry.clear();
  };
  for (char c : value) {
    if (c == ' ' || c == ',' || c == '\n' || c == '\t' || c == '\r') add();
    else entry += c;
  }
  add();
  return hosts;
}

bool valid_ipv4(const std::string &address) {
  if (address.empty() || address.back() == '.') return false;
  std::stringstream parts(address);
  std::string part;
  size_t count = 0;
  while (std::getline(parts, part, '.'))
    if (++count > 4 || part.empty() || part.size() > 3 || !only(part, DIGITS) || std::stoul(part) > 255)
      return false;
  return count == 4;
}

// an IPv4 address, or an IPv6 address in brackets, each with an optional
// ":<port>", the forms nginx takes for a resolver
bool valid_resolver(const std::string &server) {
  if (server.front() == '[') {
    const auto close = server.find(']');
    if (close == std::string::npos) return false;
    const std::string address = server.substr(1, close - 1);
    const std::string after = server.substr(close + 1);
    if (!after.empty() && (after.front() != ':' || !valid_port(after.substr(1)))) return false;
    return address.size() >= 2 && address.size() <= 45 && address.find(':') != std::string::npos &&
           only(address, HEX + ":.");
  }
  const auto colon = server.find(':');
  if (colon != std::string::npos && !valid_port(server.substr(colon + 1))) return false;
  return valid_ipv4(server.substr(0, colon));
}

std::string parse_resolver(const std::string &value) {
  std::stringstream servers(value);
  std::string server, resolver;
  while (std::getline(servers, server, ' ')) {
    if (server.empty()) continue;
    if (!valid_resolver(server)) {
      resolver.clear();
      break;
    }
    resolver += (resolver.empty() ? "" : " ") + server;
  }
  if (resolver.empty())
    throw std::runtime_error("GIT_PROXY_RESOLVER '" + value +
                             "' holds IPv4 addresses and IPv6 addresses in brackets, such as 10.0.0.2 [fd00::53], "
                             "each with an optional :<port>, separated by spaces");
  return resolver;
}

std::string read_file(const fs::path &path) {
  std::ifstream in(path, std::ios::binary);
  if (!in) throw std::runtime_error(path.string() + " cannot be read (" + std::strerror(errno) + ")");
  return std::string((std::istreambuf_iterator<char>(in)), std::istreambuf_iterator<char>());
}

// the token of a host, without the line break at its end; never shown in a message
std::string read_token(const fs::path &path, const Host &host) {
  // an entry whose host does not look like a name may be a token written alone,
  // and its file is named after it, so neither is shown
  const std::string name = who(host.host);
  const std::string file = looks_like_name(host.host) ? path.string() : "its token file";
  std::ifstream in(path, std::ios::binary);
  if (!in)
    throw std::runtime_error("the token of " + name + " is missing: " + file + " cannot be read (" +
                             std::strerror(errno) + ")");
  std::string token((std::istreambuf_iterator<char>(in)), std::istreambuf_iterator<char>());
  while (!token.empty() && (token.back() == '\n' || token.back() == '\r' || token.back() == ' '))
    token.pop_back();
  if (token.empty()) throw std::runtime_error("the token of " + name + " in " + file + " is empty");
  for (size_t i = 0; i < token.size(); ++i) {
    const unsigned char c = token[i];
    if (c < 0x21 || c > 0x7e)
      throw std::runtime_error("the token of " + name + " in " + file + " holds character " +
                               std::to_string(i + 1) + ", a space, line break or other character no token has");
  }
  return token;
}

std::string base64(const std::string &in) {
  static const char *table = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
  std::string out;
  size_t i = 0;
  for (; i + 2 < in.size(); i += 3) {
    const unsigned n = (unsigned char)in[i] << 16 | (unsigned char)in[i + 1] << 8 | (unsigned char)in[i + 2];
    out += table[n >> 18 & 63];
    out += table[n >> 12 & 63];
    out += table[n >> 6 & 63];
    out += table[n & 63];
  }
  if (i + 1 == in.size()) {
    const unsigned n = (unsigned char)in[i] << 16;
    out += table[n >> 18 & 63];
    out += table[n >> 12 & 63];
    out += "==";
  } else if (i + 2 == in.size()) {
    const unsigned n = (unsigned char)in[i] << 16 | (unsigned char)in[i + 1] << 8;
    out += table[n >> 18 & 63];
    out += table[n >> 12 & 63];
    out += table[n >> 6 & 63];
    out += '=';
  }
  return out;
}

// replaces every @NAME@ of the template; nginx itself uses ${name}
std::string render(std::string text, const std::map<std::string, std::string> &values) {
  for (const auto &[name, value] : values) {
    const std::string needle = "@" + name + "@";
    for (size_t pos = 0; (pos = text.find(needle, pos)) != std::string::npos; pos += value.size())
      text.replace(pos, needle.size(), value);
  }
  return text;
}

std::string escape_regex(const std::string &host) {
  std::string out;
  for (char c : host) {
    if (c == '.') out += "\\.";
    else out += c;
  }
  return out;
}

// gone is null at start, where a missing token file stops the start; while
// nginx runs it collects the hosts whose token file was deleted, and those
// hosts are left out of the configuration
Config build(std::set<std::string> *gone = nullptr) {
  Config config;
  std::vector<Host> hosts = parse_hosts(env("GIT_PROXY_HOSTS"));
  // nginx takes the first regular expression that matches, so an entry with a
  // path comes before the entry of the same host without one
  std::stable_sort(hosts.begin(), hosts.end(),
                   [](const Host &a, const Host &b) { return a.path.size() > b.path.size(); });
  config.hosts = hosts.size();
  config.token_dir = env("GIT_PROXY_TOKEN_DIR", "/run/secrets");
  if (config.token_dir.empty() || config.token_dir.front() != '/')
    throw std::runtime_error("GIT_PROXY_TOKEN_DIR '" + config.token_dir + "' is not an absolute directory");
  std::string token_dir = fs::path(config.token_dir).lexically_normal().string();
  while (token_dir.size() > 1 && token_dir.back() == '/') token_dir.pop_back();
  if (token_dir == TARGET_DIR || token_dir == TEMPLATE_DIR)
    throw std::runtime_error("GIT_PROXY_TOKEN_DIR '" + config.token_dir +
                             "' holds the configuration of the proxy, whose every write would reload nginx; the "
                             "tokens belong in a directory of their own");

  const std::string resolver = parse_resolver(env("GIT_PROXY_RESOLVER", "127.0.0.11"));
  const std::string timeout = env("GIT_PROXY_TIMEOUT", "3600");
  if (timeout.empty() || timeout.size() > 9 || !only(timeout, DIGITS) || std::stoul(timeout) == 0)
    throw std::runtime_error("GIT_PROXY_TIMEOUT '" + timeout + "' is a number of seconds above 0");
  const std::string max_body_size = env("GIT_PROXY_MAX_BODY_SIZE", "0");
  const std::string size_digits = max_body_size.substr(0, max_body_size.find_first_not_of(DIGITS));
  const std::string size_unit = max_body_size.substr(size_digits.size());
  if (size_digits.empty() || size_digits.size() > 9 || size_unit.size() > 1 || !only(size_unit, "kKmMgG"))
    throw std::runtime_error("GIT_PROXY_MAX_BODY_SIZE '" + max_body_size +
                             "' is a number of bytes with an optional unit k, m or g; 0 is no limit");

  config.ca = read_file(SYSTEM_CA);
  const std::string ca_file = env("GIT_PROXY_CA_FILE");
  if (!ca_file.empty()) {
    std::string ca;
    try {
      ca = read_file(ca_file);
    } catch (const std::exception &e) {
      throw std::runtime_error(std::string("GIT_PROXY_CA_FILE: ") + e.what());
    }
    if (ca.find("-----BEGIN CERTIFICATE-----") == std::string::npos)
      throw std::runtime_error("GIT_PROXY_CA_FILE " + ca_file + " holds no PEM certificate");
    config.ca += "\n" + ca + "\n";
  }

  const std::string host_template = read_file(fs::path(TEMPLATE_DIR) / "host.conf");
  std::string locations;
  for (const Host &host : hosts) {
    const fs::path file = fs::path(config.token_dir) / host.host;
    std::error_code error;
    if (gone && !fs::exists(file, error) && !error) {
      gone->insert(host.host);
      continue;
    }
    const std::string token = read_token(file, host);
    locations += render(host_template, {{"ENTRY", shown(host.entry).empty() ? "an entry" : shown(host.entry)},
                                        {"SCHEME", host.scheme},
                                        {"NAME", host.name},
                                        {"HOST", host.host},
                                        {"PATH", host.path},
                                        {"PREFIX", host.host + host.path},
                                        {"PREFIX_REGEX", escape_regex(host.host + host.path)},
                                        {"PATH_REGEX", escape_regex(host.path)},
                                        {"CREDENTIALS", base64(host.user + ":" + token)}});
  }
  config.nginx = render(read_file(fs::path(TEMPLATE_DIR) / "nginx.conf"), {{"RESOLVER", resolver},
                                                                           {"TIMEOUT", timeout},
                                                                           {"MAX_BODY_SIZE", max_body_size},
                                                                           {"LOCATIONS", locations}});
  return config;
}

// written beside the target and renamed over it, so nginx never reads half a file
void write_file(const fs::path &path, const std::string &content) {
  const fs::path next = path.string() + ".next";
  {
    std::ofstream out(next, std::ios::binary | std::ios::trunc);
    out << content;
    out.close();
    if (!out) throw std::runtime_error(next.string() + " cannot be written");
  }
  fs::permissions(next, fs::perms::owner_read | fs::perms::owner_write);
  fs::rename(next, path);
}

void write_config(const Config &config) {
  write_file(fs::path(TARGET_DIR) / "ca.pem", config.ca);
  write_file(fs::path(TARGET_DIR) / "nginx.conf", config.nginx);
}

// the signals stay blocked across exec: one that arrives before nginx has set
// its handlers waits for them instead of ending nginx
pid_t start_nginx() {
  const pid_t pid = fork();
  if (pid < 0) throw std::runtime_error(std::string("nginx cannot be started: ") + std::strerror(errno));
  if (pid == 0) {
    const std::string conf = std::string(TARGET_DIR) + "/nginx.conf";
    execl(NGINX, "nginx", "-c", conf.c_str(), static_cast<char *>(nullptr));
    std::cerr << "git-proxy: " << NGINX << " cannot be started: " << std::strerror(errno) << std::endl;
    _exit(127);
  }
  return pid;
}

// runs nginx until it ends; a change in the token directory writes the
// configuration again and reloads nginx
int supervise(const Config &config) {
  sigset_t blocked;
  sigemptyset(&blocked);
  for (int signal : {SIGTERM, SIGINT, SIGQUIT, SIGHUP, SIGCHLD}) sigaddset(&blocked, signal);
  sigprocmask(SIG_BLOCK, &blocked, nullptr);
  const int signals = signalfd(-1, &blocked, SFD_CLOEXEC);
  if (signals < 0) throw std::runtime_error(std::string("signalfd: ") + std::strerror(errno));

  int watch = -1;
  if (config.hosts > 0) {
    watch = inotify_init1(IN_CLOEXEC | IN_NONBLOCK);
    if (watch < 0 || inotify_add_watch(watch, config.token_dir.c_str(),
                                       IN_CLOSE_WRITE | IN_MOVED_TO | IN_CREATE | IN_DELETE | IN_MOVED_FROM |
                                           IN_ATTRIB) < 0)
      throw std::runtime_error("GIT_PROXY_TOKEN_DIR " + config.token_dir + " cannot be watched: " +
                               std::strerror(errno));
  }

  const pid_t nginx = start_nginx();
  std::cerr << "git-proxy: nginx started for " << config.hosts << " host(s)" << std::endl;
  for (;;) {
    pollfd fds[2] = {{signals, POLLIN, 0}, {watch, POLLIN, 0}};
    if (poll(fds, watch < 0 ? 1 : 2, -1) < 0) {
      if (errno == EINTR) continue;
      throw std::runtime_error(std::string("poll: ") + std::strerror(errno));
    }
    if (fds[0].revents & POLLIN) {
      signalfd_siginfo info;
      if (read(signals, &info, sizeof(info)) != sizeof(info)) continue;
      if (info.ssi_signo == SIGCHLD) {
        // as PID 1 this program is the parent of every orphan in the container
        int status = 0;
        for (pid_t child; (child = waitpid(-1, &status, WNOHANG)) > 0;)
          if (child == nginx) return WIFEXITED(status) ? WEXITSTATUS(status) : 128 + WTERMSIG(status);
      } else {
        kill(nginx, static_cast<int>(info.ssi_signo));
      }
    }
    if (watch >= 0 && (fds[1].revents & POLLIN)) {
      char events[4096];
      while (read(watch, events, sizeof(events)) > 0) {
      }
      try {
        std::set<std::string> gone;
        write_config(build(&gone));
        kill(nginx, SIGHUP);
        for (const std::string &host : gone)
          std::cerr << "git-proxy: the token file of " << who(host) << " is gone, " << who(host)
                    << " answers 404 until it is back" << std::endl;
        std::cerr << "git-proxy: a token changed, nginx reloaded" << std::endl;
      } catch (const std::exception &e) {
        std::cerr << "git-proxy: " << e.what() << "; the running configuration stays" << std::endl;
      }
    }
  }
}

} // namespace

// the HEALTHCHECK of the image, which has no shell and no curl: nginx answers
// a request on port 8080 with an HTTP status line, whatever the status
int health() {
  const int fd = socket(AF_INET, SOCK_STREAM, 0);
  if (fd < 0) return 1;
  timeval limit{3, 0};
  setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &limit, sizeof(limit));
  setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &limit, sizeof(limit));
  sockaddr_in address{};
  address.sin_family = AF_INET;
  address.sin_port = htons(8080);
  inet_pton(AF_INET, "127.0.0.1", &address.sin_addr);
  const std::string ask = "GET / HTTP/1.0\r\n\r\n";
  char answer[16] = {};
  const bool ok = connect(fd, reinterpret_cast<sockaddr *>(&address), sizeof(address)) == 0 &&
                  write(fd, ask.data(), ask.size()) == static_cast<ssize_t>(ask.size()) &&
                  read(fd, answer, sizeof(answer) - 1) >= 8 && std::string(answer).rfind("HTTP/1.", 0) == 0;
  close(fd);
  return ok ? 0 : 1;
}

int main(int argc, char *argv[]) try {
  if (argc == 2 && std::string(argv[1]) == "--health") return health();
  // the configuration holds the tokens; no file of this program or of nginx
  // is readable by another user, also while it is written
  umask(077);
  const Config config = build();
  write_config(config);
  if (argc > 1) {
    std::vector<char *> args{const_cast<char *>("nginx"), const_cast<char *>("-c")};
    const std::string conf = std::string(TARGET_DIR) + "/nginx.conf";
    args.push_back(const_cast<char *>(conf.c_str()));
    for (int i = 1; i < argc; ++i) args.push_back(argv[i]);
    args.push_back(nullptr);
    execv(NGINX, args.data());
    throw std::runtime_error(std::string(NGINX) + " cannot be started: " + std::strerror(errno));
  }
  return supervise(config);
} catch (const std::exception &e) {
  std::cerr << "git-proxy: " << e.what() << std::endl;
  return 1;
}
