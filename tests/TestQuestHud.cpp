// SPDX-License-Identifier: MPL-2.0
// Standalone native test. TCP, gzip and the layer implementation are real. XR and GL are simulated.

#include "QuestHudLayer.h"
#include <EGL/egl.h>
#include <GLES3/gl3.h>
#include <openxr/openxr_platform.h>
#include <arpa/inet.h>
#include <cerrno>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <map>
#include <poll.h>
#include <unistd.h>
#include <zlib.h>

using namespace std::chrono_literals;
#define CHECK(x) do { if (!(x)) { std::fprintf(stderr, "line %d: %s\n", __LINE__, #x); std::abort(); } } while (0)

namespace
{
int handles[4];
auto session = reinterpret_cast<XrSession>(&handles[0]);
auto view = reinterpret_cast<XrSpace>(&handles[1]);
auto local = reinterpret_cast<XrSpace>(&handles[2]);
auto chain = reinterpret_cast<XrSwapchain>(&handles[3]);
bool live = false, acquired = false, validPose = true;
XrResult waitResult = XR_SUCCESS, releaseResult = XR_SUCCESS;
int uploads = 0, waits = 0;
const std::map<GLenum, GLint> initial = {
    {GL_TEXTURE_BINDING_2D, 59}, {GL_PIXEL_UNPACK_BUFFER_BINDING, 7},
    {GL_UNPACK_ALIGNMENT, 8}, {GL_UNPACK_ROW_LENGTH, 2120},
    {GL_UNPACK_SKIP_ROWS, 2}, {GL_UNPACK_SKIP_PIXELS, 4}};
auto gl = initial;
using Bytes = std::vector<uint8_t>;
constexpr int pixels = 1920 * 1080 * 4;

Bytes Gzip(int size)
{
    Bytes input(size);
    input[0] = 57;
    input[3] = 128;
    const int center = (500 * 1920 + 900) * 4;
    input[center + 3] = 255;
    input[center + 4] = 20;
    input[center + 7] = 128;
    input[size - 2] = 91;
    input[size - 1] = 255;
    z_stream stream{};
    CHECK(deflateInit2(&stream, 1, Z_DEFLATED, 16 + MAX_WBITS, 8, Z_DEFAULT_STRATEGY) == Z_OK);
    Bytes output(deflateBound(&stream, size));
    stream.next_in = input.data();
    stream.avail_in = size;
    stream.next_out = output.data();
    stream.avail_out = output.size();
    CHECK(deflate(&stream, Z_FINISH) == Z_STREAM_END);
    output.resize(stream.total_out);
    CHECK(deflateEnd(&stream) == Z_OK);
    return output;
}

template<class Predicate>
void Await(Predicate ready, int line = __builtin_LINE())
{
    const auto deadline = std::chrono::steady_clock::now() + 2s;
    while (!ready())
    {
        if (std::chrono::steady_clock::now() >= deadline)
        {
            std::fprintf(stderr, "Timed out at line %d (uploads %d, waits %d)\n", line, uploads, waits);
            std::abort();
        }
        std::this_thread::sleep_for(1ms);
    }
}

int OpenConnection()
{
    sockaddr_in addr{};
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    addr.sin_port = htons(9952);
    int fd;
    Await([&] {
        fd = socket(AF_INET, SOCK_STREAM, 0);
        CHECK(fd >= 0);
        if (connect(fd, reinterpret_cast<sockaddr*>(&addr), sizeof(addr)) == 0) return true;
        close(fd);
        return false;
    });
    timeval timeout{2, 0};
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));
    return fd;
}

void Put(Bytes& bytes, uint32_t value)
{
    for (int i = 0; i < 4; ++i) bytes.push_back(uint8_t(value >> (i * 8)));
}

void Send(int fd, uint32_t sequence, const Bytes& payload = {}, uint32_t length = 0)
{
    Bytes header{'Q', 'H', 'G', '1'};
    Put(header, sequence);
    Put(header, length ? length : payload.size());
    CHECK(send(fd, header.data(), 3, 0) == 3);
    CHECK(send(fd, header.data() + 3, 9, 0) == 9);
    if (!payload.empty()) CHECK(send(fd, payload.data(), payload.size(), 0) == ssize_t(payload.size()));
}

void Quiet(int fd)
{
    pollfd p{fd, POLLIN, 0};
    CHECK(poll(&p, 1, 15) == 0);
}

void Ack(int fd, uint32_t sequence)
{
    Bytes expected{'Q', 'H', 'A', '1'};
    Put(expected, sequence);
    Bytes actual(8);
    CHECK(recv(fd, actual.data(), 8, MSG_WAITALL) == 8 && actual == expected);
}

void Closed(int fd)
{
    char c;
    const auto n = recv(fd, &c, 1, 0);
    CHECK(n == 0 || (n < 0 && errno == ECONNRESET));
    close(fd);
}

struct Scene
{
    oxr::QuestHudLayer hud;
    XrCompositionLayerBaseHeader passthrough{XR_TYPE_COMPOSITION_LAYER_PASSTHROUGH_FB};
    XrCompositionLayerProjectionView eyes[2] = {
        {XR_TYPE_COMPOSITION_LAYER_PROJECTION_VIEW}, {XR_TYPE_COMPOSITION_LAYER_PROJECTION_VIEW}};
    XrCompositionLayerProjection projection{XR_TYPE_COMPOSITION_LAYER_PROJECTION};
    const XrCompositionLayerBaseHeader* layers[3]{};
    uint32_t count = 0;

    Scene()
    {
        projection.space = local;
        projection.views = eyes;
        projection.viewCount = 2;
        eyes[1].pose.position = {3, 4, 5};
        eyes[1].pose.orientation.w = 1;
    }

    int Connect()
    {
        const int fd = OpenConnection();
        Await([&] {
            if (!live) CHECK(!Submit());
            return live;
        });
        char hello[4];
        CHECK(recv(fd, hello, 4, MSG_WAITALL) == 4 && !memcmp(hello, "QHR1", 4));
        return fd;
    }

    bool Submit(bool pass = false)
    {
        count = 0;
        if (pass) layers[count++] = &passthrough;
        const auto* scene = reinterpret_cast<const XrCompositionLayerBaseHeader*>(&projection);
        layers[count++] = scene;
        const bool submitted = hud.Submit(session, view, 42, layers, count);
        CHECK(layers[pass] == scene && projection.space == local && projection.views == eyes);
        CHECK(!pass || layers[0] == &passthrough);
        CHECK(eyes[1].pose.position.z == 5 && eyes[1].pose.orientation.w == 1 && gl == initial);
        return submitted;
    }
};
} // namespace

XrResult xrCreateSwapchain(XrSession s, const XrSwapchainCreateInfo* info, XrSwapchain* out)
{
    CHECK(!live && s == session && info->format == GL_SRGB8_ALPHA8);
    CHECK(info->width == 1920 && info->height == 1080 && info->arraySize == 1);
    *out = chain;
    live = true;
    return XR_SUCCESS;
}

XrResult xrEnumerateSwapchainImages(XrSwapchain sc, uint32_t capacity, uint32_t* count,
                                   XrSwapchainImageBaseHeader* images)
{
    CHECK(live && sc == chain);
    *count = 1;
    if (capacity) reinterpret_cast<XrSwapchainImageOpenGLESKHR*>(images)->image = 31;
    return XR_SUCCESS;
}

XrResult xrDestroySwapchain(XrSwapchain sc)
{
    CHECK(live && sc == chain);
    live = acquired = false;
    return XR_SUCCESS;
}

XrResult xrAcquireSwapchainImage(XrSwapchain sc, const XrSwapchainImageAcquireInfo*, uint32_t* index)
{
    CHECK(live && sc == chain && !acquired);
    acquired = true;
    *index = 0;
    return XR_SUCCESS;
}

XrResult xrWaitSwapchainImage(XrSwapchain, const XrSwapchainImageWaitInfo* info)
{
    CHECK(live && acquired && info->timeout == 0);
    ++waits;
    return waitResult;
}

XrResult xrReleaseSwapchainImage(XrSwapchain, const XrSwapchainImageReleaseInfo*)
{
    CHECK(live && acquired && waitResult == XR_SUCCESS && gl == initial);
    acquired = false;
    return releaseResult;
}

XrResult xrLocateViews(XrSession s, const XrViewLocateInfo* info, XrViewState* state,
                       uint32_t capacity, uint32_t* count, XrView* eyes)
{
    CHECK(s == session && capacity == 2 && info->space == view && info->displayTime == 42);
    *count = 2;
    state->viewStateFlags = validPose ? XR_VIEW_STATE_POSITION_VALID_BIT | XR_VIEW_STATE_ORIENTATION_VALID_BIT : 0;
    eyes[1].pose = {{0, 0.5f, 0, std::sqrt(.75f)}, {.032f, .004f, -.006f}};
    return XR_SUCCESS;
}

void glGetIntegerv(GLenum key, GLint* value) { *value = gl.at(key); }
GLenum glGetError() { return GL_NO_ERROR; }
void glPixelStorei(GLenum key, GLint value) { gl.at(key) = value; }
void glBindBuffer(GLenum key, GLuint value)
{
    CHECK(key == GL_PIXEL_UNPACK_BUFFER);
    gl[GL_PIXEL_UNPACK_BUFFER_BINDING] = value;
}
void glBindTexture(GLenum key, GLuint value)
{
    CHECK(key == GL_TEXTURE_2D);
    gl[GL_TEXTURE_BINDING_2D] = value;
}
void glTexSubImage2D(GLenum target, GLint, GLint, GLint, GLsizei width, GLsizei height,
                     GLenum format, GLenum type, const void* data)
{
    CHECK(live && acquired && target == GL_TEXTURE_2D && gl[GL_TEXTURE_BINDING_2D] == 31);
    CHECK(width == 1920 && height == 1080 && format == GL_RGBA && type == GL_UNSIGNED_BYTE);
    CHECK(!gl[GL_PIXEL_UNPACK_BUFFER_BINDING] && !gl[GL_UNPACK_ROW_LENGTH] &&
          !gl[GL_UNPACK_SKIP_ROWS] && !gl[GL_UNPACK_SKIP_PIXELS]);
    const auto* p = static_cast<const uint8_t*>(data);
    CHECK(p[1920 * 4 - 2] == 91 && p[1920 * 4 - 1] == 255);
    CHECK(p[pixels - 1920 * 4] == 57 && p[pixels - 1920 * 4 + 3] == 128 && p[7] == 0);
    const auto* center = p + ((1079 - 500) * 1920 + 900) * 4;
    CHECK(center[3] == 255 && center[4] == 20 && center[7] == 219);
    CHECK(center[-1] == 184 && center[3 - 1920 * 4] == 184 && center[3 + 1920 * 4] == 184);
    CHECK(center[-5] == 0 && center[3 + 2 * 1920 * 4] == 0 && center[-1 + 1920 * 4] == 0);
    CHECK(center[11] == 92 && center[15] == 0);
    CHECK(p[1920 * 4 + 3] == 0 && p[pixels - 1920 * 4 + 7] == 92);
    ++uploads;
}

int main()
{
    const Bytes image = Gzip(pixels);
    Scene scene;
    CHECK(!scene.hud.Submit(session, view, 42, scene.layers, scene.count) && !live);
    CHECK(!scene.Submit() && scene.count == 1 && !live);
    int fd = scene.Connect();
    Send(fd, 1, image);
    waitResult = XR_TIMEOUT_EXPIRED;
    Await([&] { CHECK(!scene.Submit()); return waits > 0; });
    CHECK(!scene.Submit() && acquired && !uploads);
    Quiet(fd);
    waitResult = XR_SUCCESS;
    CHECK(scene.Submit(true) && scene.count == 3 && !acquired);
    const auto* quad = reinterpret_cast<const XrCompositionLayerQuad*>(scene.layers[2]);
    CHECK(quad->type == XR_TYPE_COMPOSITION_LAYER_QUAD && quad->space == view);
    CHECK(quad->eyeVisibility == XR_EYE_VISIBILITY_RIGHT && quad->subImage.swapchain == chain);
    CHECK(quad->layerFlags == XR_COMPOSITION_LAYER_BLEND_TEXTURE_SOURCE_ALPHA_BIT);
    CHECK(quad->size.width == 2 && quad->size.height == 1.2f);
    CHECK(std::abs(quad->pose.position.x - (.032f - .8528685f)) < 1e-5f);
    CHECK(std::abs(quad->pose.position.y - (.004f - .1736482f)) < 1e-5f);
    CHECK(std::abs(quad->pose.position.z - (-.006f - .4924039f)) < 1e-5f);
    CHECK(std::abs(quad->pose.orientation.z - .0435779f) < 1e-5f);
    Quiet(fd);
    scene.hud.OnEndFrame(XR_ERROR_RUNTIME_FAILURE);
    Quiet(fd);
    CHECK(scene.Submit() && scene.count == 2 && uploads == 1);
    scene.hud.OnEndFrame(XR_SUCCESS);
    Ack(fd, 1);
    validPose = false;
    CHECK(!scene.Submit() && scene.count == 1);
    validPose = true;
    CHECK(scene.Submit() && uploads == 1);
    scene.hud.OnEndFrame(XR_SUCCESS);
    Quiet(fd);
    std::this_thread::sleep_for(610ms);
    CHECK(!scene.Submit() && scene.count == 1);

    Send(fd, 2, image);
    Await([&] { return scene.Submit(); });
    CHECK(scene.count == 2 && uploads == 2);
    scene.hud.OnEndFrame(XR_SUCCESS);
    Ack(fd, 2);
    Send(fd, 0x12345678);
    Await([&] { return scene.Submit() && scene.count == 1; });
    CHECK(uploads == 2);
    scene.hud.OnEndFrame(XR_ERROR_RUNTIME_FAILURE);
    Quiet(fd);
    CHECK(scene.Submit() && scene.count == 1);
    scene.hud.OnEndFrame(XR_SUCCESS);
    Ack(fd, 0x12345678);
    CHECK(!scene.Submit());
    Send(fd, 0x12345678);
    Closed(fd);

    Bytes trailing = image;
    trailing.push_back(0);
    for (const auto& bad : {Gzip(pixels - 1), Gzip(pixels + 1), Bytes{1, 2, 3}, trailing})
    {
        fd = scene.Connect();
        Send(fd, 1, bad);
        Closed(fd);
    }
    fd = scene.Connect();
    Send(fd, 1, {}, 1048577);
    Closed(fd);
    fd = scene.Connect();
    Send(fd, 2);
    Closed(fd);
    fd = scene.Connect();
    CHECK(send(fd, "QHX1abcdefgh", 12, 0) == 12);
    Closed(fd);
    fd = scene.Connect();
    Send(fd, 1, image);
    Await([&] { return scene.Submit(); });
    CHECK(scene.count == 2);
    close(fd);
    Await([&] { return !scene.Submit(); });
    fd = scene.Connect();
    scene.hud.OnEndFrame(XR_SUCCESS);
    Quiet(fd);
    Send(fd, 1, image);
    Await([&] { return scene.Submit(); });
    CHECK(scene.count == 2);
    scene.hud.OnEndFrame(XR_SUCCESS);
    Ack(fd, 1);
    waitResult = XR_TIMEOUT_EXPIRED;
    Send(fd, 2, image);
    const auto before = uploads;
    Await([&] { CHECK(scene.Submit() && scene.count == 2); return acquired; });
    CHECK(uploads == before);
    scene.hud.OnEndFrame(XR_SUCCESS);
    Quiet(fd);
    Send(fd, 3);
    Await([&] { return scene.Submit() && scene.count == 1; });
    scene.hud.OnEndFrame(XR_SUCCESS);
    Ack(fd, 3);
    waitResult = XR_SUCCESS;
    Send(fd, 4, image);
    Await([&] { return scene.Submit(); });
    CHECK(scene.count == 2 && !acquired);
    scene.hud.OnEndFrame(XR_SUCCESS);
    Ack(fd, 4);
    waitResult = XR_TIMEOUT_EXPIRED;
    Send(fd, 5, image);
    Await([&] { CHECK(scene.Submit() && scene.count == 2); return acquired; });
    scene.hud.OnEndFrame(XR_SUCCESS);
    Quiet(fd);
    waitResult = XR_SUCCESS;
    CHECK(scene.Submit() && scene.count == 2 && !acquired);
    Quiet(fd);
    scene.hud.OnEndFrame(XR_SUCCESS);
    Ack(fd, 5);
    CHECK(send(fd, "QHG", 3, 0) == 3);
    scene.hud.Reset();
    CHECK(!live);
    Closed(fd);
    CHECK(!scene.Submit());
    fd = scene.Connect();
    releaseResult = XR_ERROR_RUNTIME_FAILURE;
    Send(fd, 1, image);
    Await([&] { CHECK(!scene.Submit()); return !live; });
    Closed(fd);
    CHECK(!scene.Submit() && !live);
    scene.hud.Reset();
    std::puts("PASS Quest HUD TCP/gzip, GL upload, VIEW pose, layer order, ACKs, TTL and lifecycle (simulated XR/GL)");
}
