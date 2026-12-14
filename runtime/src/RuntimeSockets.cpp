// SPDX-License-Identifier: MPL-2.0

#include "RuntimeSockets.h"

#include <algorithm>
#include <cerrno>
#include <cstdint>
#include <cstring>
#include <limits>

#include <fcntl.h>
#include <poll.h>
#include <unistd.h>

namespace oxrsys::runtime_socket
{

namespace
{

int ClampSocketSize(size_t size)
{
    return static_cast<int>(
        std::min(size, static_cast<size_t>(std::numeric_limits<int>::max())));
}

bool SetIntOption(SocketHandle socket, int level, int option, int value)
{
    const void* optionValue = &value;
    return setsockopt(socket, level, option, optionValue, sizeof(value)) == 0;
}

} // namespace

bool IsValid(SocketHandle socket)
{
    return socket != InvalidSocket;
}

bool IsInterruptedOrWouldBlock()
{
    return errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK;
}

std::string LastErrorText()
{
    return std::strerror(errno);
}

SocketHandle Create(int domain, int type, int protocol)
{
    SocketHandle created = socket(domain, type, protocol);
    if (IsValid(created) && !SetCloseOnExec(created))
    {
        const int error = errno;
        Close(created);
        errno = error;
    }
    return created;
}

SocketHandle Accept(SocketHandle listenSocket)
{
    SocketHandle accepted = accept(listenSocket, nullptr, nullptr);
    if (IsValid(accepted) && !SetCloseOnExec(accepted))
    {
        const int error = errno;
        Close(accepted);
        errno = error;
    }
    return accepted;
}

bool SetCloseOnExec(int descriptor)
{
    const int flags = fcntl(descriptor, F_GETFD);
    return flags != -1 && fcntl(descriptor, F_SETFD, flags | FD_CLOEXEC) == 0;
}

void Close(SocketHandle& socket)
{
    if (!IsValid(socket))
    {
        return;
    }
    close(socket);
    socket = InvalidSocket;
}

void Shutdown(SocketHandle socket)
{
    if (!IsValid(socket))
    {
        return;
    }
    shutdown(socket, SHUT_RDWR);
}

bool RetireKeepingDescriptor(SocketHandle& socket)
{
    if (!IsValid(socket))
    {
        return true;
    }
    const int placeholder = open("/dev/null", O_RDWR | O_CLOEXEC);
    if (placeholder < 0)
    {
        return false;
    }
    const bool replaced = dup2(placeholder, socket) == socket;
    close(placeholder);
    return replaced;
}

void ShutdownAndClose(SocketHandle& socket)
{
    if (!IsValid(socket))
    {
        return;
    }
    Shutdown(socket);
    Close(socket);
}

bool SetReuseAddress(SocketHandle socket)
{
    return IsValid(socket) && SetIntOption(socket, SOL_SOCKET, SO_REUSEADDR, 1);
}

bool SetBroadcast(SocketHandle socket)
{
    return IsValid(socket) && SetIntOption(socket, SOL_SOCKET, SO_BROADCAST, 1);
}

bool SetSendBuffer(SocketHandle socket, int bytes)
{
    return IsValid(socket) && SetIntOption(socket, SOL_SOCKET, SO_SNDBUF, bytes);
}

bool SetReceiveTimeout(SocketHandle socket, long seconds, long microseconds)
{
    if (!IsValid(socket))
    {
        return false;
    }
    timeval timeout = {};
    timeout.tv_sec = seconds;
    timeout.tv_usec = microseconds;
    return setsockopt(socket, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout)) == 0;
}

bool SetSendTimeout(SocketHandle socket, long seconds, long microseconds)
{
    if (!IsValid(socket))
    {
        return false;
    }
    timeval timeout = {};
    timeout.tv_sec = seconds;
    timeout.tv_usec = microseconds;
    return setsockopt(socket, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof(timeout)) == 0;
}

bool SetTcpNoDelay(SocketHandle socket)
{
    return IsValid(socket) && SetIntOption(socket, IPPROTO_TCP, TCP_NODELAY, 1);
}

bool SetNoSigpipe(SocketHandle socket)
{
#if defined(SO_NOSIGPIPE)
    return IsValid(socket) && SetIntOption(socket, SOL_SOCKET, SO_NOSIGPIPE, 1);
#else
    (void)socket;
    return true;
#endif
}

bool SetNonBlocking(SocketHandle socket, bool enabled)
{
    if (!IsValid(socket))
    {
        return false;
    }
    const int flags = fcntl(socket, F_GETFL, 0);
    if (flags < 0)
    {
        return false;
    }
    const int nextFlags = enabled ? (flags | O_NONBLOCK) : (flags & ~O_NONBLOCK);
    return fcntl(socket, F_SETFL, nextFlags) == 0;
}

int SelectOneReadable(SocketHandle socket, long seconds, long microseconds)
{
    if (!IsValid(socket) || socket < 0)
    {
        errno = EBADF;
        return -1;
    }
    if (seconds < 0 || microseconds < 0)
    {
        errno = EINVAL;
        return -1;
    }

    constexpr int64_t kMaxTimeoutMs = std::numeric_limits<int>::max();
    const int64_t sec = static_cast<int64_t>(seconds);
    const int64_t usec = static_cast<int64_t>(microseconds);
    const int64_t extraMs = usec / 1000 + (usec % 1000 != 0 ? 1 : 0);
    int timeoutMs = 0;
    if (sec > kMaxTimeoutMs / 1000)
    {
        timeoutMs = std::numeric_limits<int>::max();
    }
    else
    {
        const int64_t secMs = sec * 1000;
        timeoutMs = (extraMs > kMaxTimeoutMs - secMs)
                        ? std::numeric_limits<int>::max()
                        : static_cast<int>(secMs + extraMs);
    }

    pollfd descriptor = {};
    descriptor.fd = socket;
    descriptor.events = POLLIN;

    const int result = poll(&descriptor, 1, timeoutMs);
    if (result <= 0)
    {
        return result;
    }
    if ((descriptor.revents & POLLNVAL) != 0)
    {
        errno = EBADF;
        return -1;
    }
    return (descriptor.revents & (POLLIN | POLLHUP | POLLERR)) != 0 ? 1 : 0;
}

int Send(SocketHandle socket, const void* data, size_t size, int flags)
{
    if (!IsValid(socket))
    {
        return -1;
    }
    const int chunkSize = ClampSocketSize(size);
#if defined(MSG_NOSIGNAL)
    flags |= MSG_NOSIGNAL;
#endif
    return static_cast<int>(send(socket, data, static_cast<size_t>(chunkSize), flags));
}

int Receive(SocketHandle socket, void* data, size_t size, int flags)
{
    if (!IsValid(socket))
    {
        return -1;
    }
    const int chunkSize = ClampSocketSize(size);
    return static_cast<int>(recv(socket, data, static_cast<size_t>(chunkSize), flags));
}

int SendTo(SocketHandle socket, const void* data, size_t size, int flags,
           const sockaddr* address, SocketLength addressLength)
{
    if (!IsValid(socket))
    {
        return -1;
    }
    const int chunkSize = ClampSocketSize(size);
    return static_cast<int>(sendto(socket,
                                   data,
                                   static_cast<size_t>(chunkSize),
                                   flags,
                                   address,
                                   addressLength));
}

int ReceiveFrom(SocketHandle socket, void* data, size_t size, int flags,
                sockaddr* address, SocketLength* addressLength)
{
    if (!IsValid(socket))
    {
        return -1;
    }
    const int chunkSize = ClampSocketSize(size);
    return static_cast<int>(recvfrom(socket,
                                     data,
                                     static_cast<size_t>(chunkSize),
                                     flags,
                                     address,
                                     addressLength));
}

} // namespace oxrsys::runtime_socket
