// The Kerio HTTP client calls this on a worker isolate. Bind before the TCP
// handshake. An unsuccessful binding must never become an unbound connection.
#include <algorithm>
#include <chrono>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <vector>

#if defined(_WIN32)
#define WIN32_LEAN_AND_MEAN
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <winsock2.h>
#include <ws2tcpip.h>
#include <iphlpapi.h>
#define KERIO_EXPORT __declspec(dllexport)
using SocketHandle = SOCKET;
using SocketLength = int;
static constexpr SocketHandle invalid_socket = INVALID_SOCKET;
#else
#include <arpa/inet.h>
#include <cerrno>
#include <fcntl.h>
#include <net/if.h>
#include <netinet/in.h>
#include <poll.h>
#include <sys/socket.h>
#include <unistd.h>
#if defined(__ANDROID__)
#include <android/multinetwork.h>
#else
#include <ifaddrs.h>
#endif
#define KERIO_EXPORT __attribute__((visibility("default"), used))
using SocketHandle = int;
using SocketLength = socklen_t;
static constexpr SocketHandle invalid_socket = -1;
#endif

namespace {
using Clock = std::chrono::steady_clock;
struct Candidate {
  unsigned index;
  int prefix;
  uint64_t metric;
};

#if defined(_WIN32)
std::vector<Candidate> interfaces(const sockaddr_storage& target) {
  ULONG size = 15000;
  std::vector<unsigned char> data(size);
  ULONG result;
  do {
    data.resize(size);
    result = GetAdaptersAddresses(target.ss_family, GAA_FLAG_SKIP_ANYCAST |
        GAA_FLAG_SKIP_MULTICAST | GAA_FLAG_SKIP_DNS_SERVER, nullptr,
        reinterpret_cast<IP_ADAPTER_ADDRESSES*>(data.data()), &size);
  } while (result == ERROR_BUFFER_OVERFLOW);
  std::vector<Candidate> links;
  if (result != NO_ERROR) return links;

  SOCKADDR_INET dest{};
  std::memcpy(&dest, &target, target.ss_family == AF_INET ? sizeof(sockaddr_in) : sizeof(sockaddr_in6));
  for (auto a = reinterpret_cast<IP_ADAPTER_ADDRESSES*>(data.data()); a; a = a->Next) {
    if (a->OperStatus != IfOperStatusUp ||
        (a->IfType != IF_TYPE_ETHERNET_CSMACD && a->IfType != IF_TYPE_IEEE80211)) continue;
    MIB_IF_ROW2 nic{};
    nic.InterfaceLuid = a->Luid;
    if (GetIfEntry2(&nic) != NO_ERROR || !nic.InterfaceAndOperStatusFlags.HardwareInterface) continue;
    MIB_IPFORWARD_ROW2 route{};
    SOCKADDR_INET source{};
    if (GetBestRoute2(&a->Luid, 0, nullptr, &dest, 0, &route, &source) != NO_ERROR) continue;
    const auto index = target.ss_family == AF_INET ? a->IfIndex : a->Ipv6IfIndex;
    const auto metric = target.ss_family == AF_INET ? a->Ipv4Metric : a->Ipv6Metric;
    links.push_back({index, route.DestinationPrefix.PrefixLength, uint64_t(metric) + route.Metric});
  }
  return links;
}
#elif !defined(__ANDROID__)
std::vector<Candidate> interfaces(const sockaddr_storage& target) {
  std::vector<Candidate> links;
  ifaddrs* list = nullptr;
  if (getifaddrs(&list) != 0) return links;
  for (auto p = list; p; p = p->ifa_next) {
    if (!p->ifa_addr || !p->ifa_netmask || p->ifa_addr->sa_family != target.ss_family ||
        !(p->ifa_flags & IFF_UP) || !(p->ifa_flags & IFF_RUNNING) ||
        (p->ifa_flags & (IFF_LOOPBACK | IFF_POINTOPOINT))) continue;
#if defined(__APPLE__)
    // Darwin assigns enN to Wi-Fi and Ethernet, including USB adapters.
    if (std::strncmp(p->ifa_name, "en", 2) != 0 ||
        p->ifa_name[2] < '0' || p->ifa_name[2] > '9') continue;
#else
    char device[128];
    snprintf(device, sizeof(device), "/sys/class/net/%s/device", p->ifa_name);
    if (access(device, F_OK) != 0) continue;
#endif
    const auto bytes = [](const sockaddr* sa) -> const uint8_t* {
      if (sa->sa_family == AF_INET)
        return reinterpret_cast<const uint8_t*>(&reinterpret_cast<const sockaddr_in*>(sa)->sin_addr);
      return reinterpret_cast<const uint8_t*>(&reinterpret_cast<const sockaddr_in6*>(sa)->sin6_addr);
    };
    auto dest = bytes(reinterpret_cast<const sockaddr*>(&target));
    auto local = bytes(p->ifa_addr);
    auto mask = bytes(p->ifa_netmask);
    int prefix = 0;
    for (int i = 0; i < (target.ss_family == AF_INET ? 4 : 16); ++i) {
      if ((dest[i] & mask[i]) != (local[i] & mask[i])) { prefix = 0; break; }
      for (int bit = 0; bit < 8; ++bit) prefix += (mask[i] >> bit) & 1;
    }
    const auto index = if_nametoindex(p->ifa_name);
    if (index) links.push_back({index, prefix, 0});
  }
  freeifaddrs(list);
  return links;
}
#endif

struct Socket {
  SocketHandle fd;
  ~Socket() {
    if (fd == invalid_socket) return;
#if defined(_WIN32)
    closesocket(fd);
#else
    close(fd);
#endif
  }
};

bool prepare(SocketHandle fd, int family, unsigned index, uint64_t network) {
#if defined(_WIN32)
  (void)network;
  u_long nonblocking = 1;
  if (ioctlsocket(fd, FIONBIO, &nonblocking) != 0) return false;
  const DWORD value = family == AF_INET ? htonl(index) : index;
  return setsockopt(fd, family == AF_INET ? IPPROTO_IP : IPPROTO_IPV6,
      family == AF_INET ? IP_UNICAST_IF : IPV6_UNICAST_IF,
      reinterpret_cast<const char*>(&value), sizeof(value)) == 0;
#else
  if (fcntl(fd, F_SETFL, O_NONBLOCK) != 0) return false;
#if defined(__ANDROID__)
  (void)family; (void)index;
  return network && android_setsocknetwork(network, fd) == 0;
#elif defined(__APPLE__)
  (void)network;
  int yes = 1;
  return setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof(yes)) == 0 &&
      setsockopt(fd, family == AF_INET ? IPPROTO_IP : IPPROTO_IPV6,
          family == AF_INET ? IP_BOUND_IF : IPV6_BOUND_IF, &index, sizeof(index)) == 0;
#else
  (void)family; (void)network;
  char name[IF_NAMESIZE];
  return if_indextoname(index, name) &&
      setsockopt(fd, SOL_SOCKET, SO_BINDTODEVICE, name, strlen(name) + 1) == 0;
#endif
#endif
}

bool ready(SocketHandle fd, bool write, Clock::time_point deadline) {
  auto ms = std::chrono::duration_cast<std::chrono::milliseconds>(deadline - Clock::now()).count();
  if (ms <= 0) return false;
#if defined(_WIN32)
  WSAPOLLFD p{fd, static_cast<short>(write ? POLLWRNORM : POLLRDNORM), 0};
  return WSAPoll(&p, 1, static_cast<int>(ms)) > 0;
#else
  pollfd p{fd, static_cast<short>(write ? POLLOUT : POLLIN), 0};
  return poll(&p, 1, static_cast<int>(ms)) > 0;
#endif
}

bool connect_lan(SocketHandle fd, const sockaddr* address, SocketLength size, Clock::time_point deadline) {
  if (connect(fd, address, size) == 0) return true;
#if defined(_WIN32)
  if (WSAGetLastError() != WSAEWOULDBLOCK) return false;
#else
  if (errno != EINPROGRESS) return false;
#endif
  int error = 0;
  SocketLength length = sizeof(error);
  return ready(fd, true, deadline) &&
      getsockopt(fd, SOL_SOCKET, SO_ERROR, reinterpret_cast<char*>(&error), &length) == 0 && !error;
}
}  // namespace

// Returns response bytes, -1 if no scoped connection opened, -2 after a
// connected exchange failed, or -3 for an oversized response. The caller
// pins subsequent requests in the login session to the successful interface.
extern "C" KERIO_EXPORT int32_t irnet_kerio_exchange(const uint8_t* ip, int32_t ip_size,
    int32_t port, uint64_t network, uint32_t* index, const char* request, int32_t length,
    char* response, int32_t capacity, int32_t remaining_ms) {
#if defined(_WIN32)
  static const bool initialized = [] { WSADATA data; return WSAStartup(MAKEWORD(2, 2), &data) == 0; }();
  if (!initialized) return -1;
#endif
  sockaddr_storage addr{};
  SocketLength size;
  if (ip_size == 4) {
    auto& a = reinterpret_cast<sockaddr_in&>(addr);
    a.sin_family = AF_INET;
    a.sin_port = htons(static_cast<uint16_t>(port));
    std::memcpy(&a.sin_addr, ip, 4);
    size = sizeof(a);
  } else if (ip_size == 16) {
    auto& a = reinterpret_cast<sockaddr_in6&>(addr);
    a.sin6_family = AF_INET6;
    a.sin6_port = htons(static_cast<uint16_t>(port));
    std::memcpy(&a.sin6_addr, ip, 16);
    size = sizeof(a);
  } else {
    return -1;
  }

#if defined(__ANDROID__)
  std::vector<Candidate> links{{0, 0, 0}};  // Network handle selects the link.
#else
  auto links = interfaces(addr);
  std::stable_sort(links.begin(), links.end(), [](const Candidate& a, const Candidate& b) {
    return a.prefix != b.prefix ? a.prefix > b.prefix : a.metric < b.metric;
  });
#endif
  const auto deadline = Clock::now() + std::chrono::milliseconds(remaining_ms);
  for (const auto& link : links) {
    if (*index && *index != link.index) continue;
    Socket s{socket(addr.ss_family, SOCK_STREAM, IPPROTO_TCP)};
    if (s.fd == invalid_socket || !prepare(s.fd, addr.ss_family, link.index, network)) continue;
    if (addr.ss_family == AF_INET6) {
      auto& a = reinterpret_cast<sockaddr_in6&>(addr);
      if (IN6_IS_ADDR_LINKLOCAL(&a.sin6_addr)) a.sin6_scope_id = link.index;
    }
    if (!connect_lan(s.fd, reinterpret_cast<sockaddr*>(&addr), size,
        std::min(deadline, Clock::now() + std::chrono::seconds(3)))) continue;
    *index = link.index;
    int sent = 0;
    while (sent < length) {
      if (!ready(s.fd, true, deadline)) return -2;
#if defined(MSG_NOSIGNAL)
      const int flags = MSG_NOSIGNAL;
#else
      const int flags = 0;
#endif
      auto n = send(s.fd, request + sent, length - sent, flags);
      if (n <= 0) return -2;
      sent += static_cast<int>(n);
    }
    int received = 0;
    while (received < capacity) {
      if (!ready(s.fd, false, deadline)) return -2;
      auto n = recv(s.fd, response + received, capacity - received, 0);
      if (n < 0) return -2;
      if (!n) return received;
      received += static_cast<int>(n);
    }
    return -3;
  }
  return -1;
}
