// SPDX-License-Identifier: MPL-2.0

#include "LinkUsbSession.h"

#include <chrono>
#include <cstdio>
#include <string_view>

using namespace oxrsys::link;
using namespace std::chrono;

namespace
{
int Listen(const UsbTransport& xrsp)
{
    UsbTransport highwind;
    if (!highwind.OpenHighwind(xrsp))
    {
        std::fputs("Highwind is unavailable on this headset.\n", stderr);
        return 1;
    }
    const auto deadline = steady_clock::now() + 15s;
    LinkWelcome welcome;
    std::array<uint8_t, 16 * 1024> data;
    while (steady_clock::now() < deadline)
    {
        const int n = highwind.Read(data.data(), data.size(), 100);
        if (n < 0)
        {
            std::fputs("Highwind USB read failed.\n", stderr);
            return 1;
        }
        if (n == 1 && welcome.Feed(data[0]) == LinkWelcome::Phase::First)
        {
            std::puts("Quest Link USB detected: XRSP and active Highwind DISCO discovery. No data sent.");
            return 0;
        }
    }
    std::fputs("Timed out waiting for the Quest USB greeting.\n", stderr);
    return 1;
}

void ReportDisplay(const LinkDisplay& display)
{
    std::printf("Panel %u x %u. Maximum decode size %u x %u.\n",
                display.panelWidth, display.panelHeight, display.maxDecodeWidth, display.maxDecodeHeight);
    std::printf("Quest reported refresh rates (Hz):");
    for (auto hz : display.refreshRates)
        std::printf(" %u", hz);
    std::puts("");
    if (display.h264Slices)
        std::printf("H.264 slice count offered: %u\n", display.h264Slices);
    if (display.h265Slices)
        std::printf("H.265 slice count offered: %u\n", display.h265Slices);
}
} // namespace

// Manual hardware check. The default probe only listens. Active checks
// are bounded to one attempt and never print payloads or peer identifiers.
int main(int argc, char** argv)
{
    using Goal = LinkUsbSession::Goal;
    using State = LinkUsbSession::State;
    const auto option = argc == 2 ? std::string_view(argv[1]) : std::string_view{};
    Goal goal = Goal::Pair;
    if (option == "--alpha")
        goal = Goal::AlphaProbe;
    else if (option == "--session")
        goal = Goal::Basic;
    else if (option == "--invite")
        goal = Goal::Invite;
    else if (option == "--channels")
        goal = Goal::Lookup;
    else if (argc != 1 && option != "--pair")
    {
        std::puts("Usage: oxrsys_link_usb_probe [--pair | --channels | --invite | --session | --alpha]\n"
                  "Close the XR app first. By default, only listen for USB discovery.\n"
                  "All active modes use the same local OXRSys USB host ID. The Quest may remember this pairing.\n"
                  "--pair stops after USB pairing.\n"
                  "--channels also checks USB topics, clock sync, RuntimeIPC and LinkDiscoServer lookup.\n"
                  "--invite also acknowledges receipt of a Link session invitation and reports display limits.\n"
                  "--session also accepts a basic USB control session and waits for confirmation.\n"
                  "--alpha waits for Launch in the headset, then checks the wired alpha format acknowledgement.\n"
                  "No video or camera images are requested by the probe.");
        return option == "--help" ? 0 : 1;
    }

    UsbTransport xrsp;
    if (!xrsp.Open())
    {
        std::fputs("No available Quest Link USB interface.\n", stderr);
        return 1;
    }
    if (argc == 1)
        return Listen(xrsp);

    LinkUsbSession session;
    if (!session.Open(xrsp, goal))
    {
        std::fputs("Could not open Highwind on this headset.\n", stderr);
        return 1;
    }
    if (goal == Goal::AlphaProbe)
        std::puts("Select OXRSys USB in Quest Link and press Launch within 60 seconds.");
    const auto deadline = steady_clock::now() + (goal == Goal::AlphaProbe ? 60s : 15s);
    while (steady_clock::now() < deadline &&
           (session.GetState() == State::Waiting || session.GetState() == State::Negotiating))
        session.Poll(100);
    const auto result = session.GetState();
    if (result == State::Confirmed && (goal == Goal::Invite || goal == Goal::Basic))
        ReportDisplay(session.Display());
    if (!session.Close())
    {
        std::fputs("Could not confirm a clean USB disconnect.\n", stderr);
        return 1;
    }
    if (result != State::Confirmed)
    {
        std::fputs(result == State::Failed ? "Quest USB control exchange failed.\n"
                                          : "Timed out waiting for the Quest USB exchange.\n", stderr);
        return 1;
    }
    switch (goal)
    {
        case Goal::Pair: std::puts("Quest confirmed USB pairing."); break;
        case Goal::Lookup: std::puts("USB pairing, both topics, clock sync, IPC and service lookup confirmed."); break;
        case Goal::Invite: std::puts("Invitation received. Closed before acceptance."); break;
        case Goal::Basic: std::puts("Quest confirmed the USB pre-stream session. Closed without starting video."); break;
        case Goal::AlphaProbe:
            std::puts("Quest acknowledged alpha format 1 with processing 0. Passthrough rendering is unverified.");
            break;
    }
    return 0;
}
