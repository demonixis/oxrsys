// SPDX-License-Identifier: MPL-2.0

#pragma once

#include <algorithm>
#include <cstdint>
#include <deque>
#include <string>

namespace oxrsys::streaming_abr
{

enum class Mode
{
    Off,
    Bitrate,
    Full,
};

enum class State
{
    Stable,
    Constrained,
    Recovery,
};

struct Sample
{
    float totalClientLatencyMs = 0.0f;
    float displayedFrameAgeMs = 0.0f;
    uint32_t keyframeRequestsDelta = 0;
    uint32_t videoSendDroppedFramesDelta = 0;
    uint32_t encoderDroppedFramesDelta = 0;
    uint32_t reprojectedFramesDelta = 0;
    uint32_t staleFrameReusesDelta = 0;
    uint32_t renderPoseFallbacksDelta = 0;
    uint32_t udpRetransmitsDelta = 0;
    float appSubmittedFps = 0.0f;
    uint32_t targetRefreshRateHz = 0;
    float reportIntervalSeconds = 1.0f;
    bool isUsbTransport = false;
};

struct Decision
{
    State state = State::Stable;
    uint32_t targetBitrateMbps = 0;
    bool bitrateChanged = false;
    std::string profile = "bitrate_only";
    float targetResolutionScale = 1.0f;
};

inline Mode ParseMode(const std::string& value)
{
    if (value == "off")
    {
        return Mode::Off;
    }
    if (value == "full")
    {
        return Mode::Full;
    }
    return Mode::Bitrate;
}

inline const char* ToString(Mode mode)
{
    switch (mode)
    {
        case Mode::Off:
            return "off";
        case Mode::Full:
            return "full";
        case Mode::Bitrate:
        default:
            return "bitrate";
    }
}

inline const char* ToString(State state)
{
    switch (state)
    {
        case State::Constrained:
            return "constrained";
        case State::Recovery:
            return "recovery";
        case State::Stable:
        default:
            return "stable";
    }
}

class Controller
{
public:
    void Reset(Mode mode, uint32_t currentBitrateMbps, uint32_t maxBitrateMbps,
               float configuredResolutionScale = 1.0f,
               float minimumResolutionScale = 0.5f,
               bool liveReconfigureSupported = true)
    {
        mode_ = mode;
        maxBitrateMbps_ = std::max(maxBitrateMbps, kAbsoluteMinBitrateMbps);
        minBitrateMbps_ = std::min(
            kMinBitrateMbps,
            std::max(kAbsoluteMinBitrateMbps, maxBitrateMbps_ / 2u));
        currentBitrateMbps_ = std::clamp(currentBitrateMbps, minBitrateMbps_, maxBitrateMbps_);
        configuredResolutionScale_ = std::clamp(configuredResolutionScale, 0.25f, 1.0f);
        minimumResolutionScale_ = std::clamp(minimumResolutionScale, 0.25f, configuredResolutionScale_);
        liveReconfigureSupported_ = liveReconfigureSupported;
        state_ = State::Stable;
        resolutionTier_ = ResolutionTier::Full;
        stableWindows_ = 0;
        minimumProfileHoldWindows_ = 0;
        profile_ = ProfileNameForTier(resolutionTier_);
        samples_.clear();
    }

    const std::string& CurrentProfile() const { return profile_; }
    float ConfiguredResolutionScale() const { return configuredResolutionScale_; }
    float MinimumResolutionScale() const { return minimumResolutionScale_; }

    Decision Update(const Sample& sample)
    {
        Decision decision = {};
        decision.targetBitrateMbps = currentBitrateMbps_;
        decision.profile = profile_;
        decision.targetResolutionScale = TierResolutionScale(resolutionTier_);

        if (mode_ == Mode::Off)
        {
            state_ = State::Stable;
            resolutionTier_ = ResolutionTier::Full;
            minimumProfileHoldWindows_ = 0;
            profile_ = ProfileNameForTier(resolutionTier_);
            decision.state = state_;
            decision.profile = profile_;
            decision.targetResolutionScale = configuredResolutionScale_;
            return decision;
        }

        samples_.push_back(NormalizeSample(sample));
        if (samples_.size() > kWindowSize)
        {
            samples_.pop_front();
        }
        const Sample& normalized = samples_.back();

        const float averageLatencyMs = Average([](const Sample& item) {
            return item.totalClientLatencyMs;
        });
        const float averageFrameAgeMs = Average([](const Sample& item) {
            return item.displayedFrameAgeMs;
        });
        const float averageReprojectedFrames = Average([](const Sample& item) {
            return static_cast<float>(item.reprojectedFramesDelta);
        });
        const float averageStaleReuses = Average([](const Sample& item) {
            return static_cast<float>(item.staleFrameReusesDelta);
        });

        const bool transportRecovery =
            normalized.keyframeRequestsDelta > 0 ||
            normalized.videoSendDroppedFramesDelta > 1 ||
            normalized.encoderDroppedFramesDelta > 0 ||
            normalized.udpRetransmitsDelta >= kRecoveryUdpRetransmits;
        const bool transportConstrained =
            transportRecovery ||
            normalized.udpRetransmitsDelta > 0 ||
            averageLatencyMs >= kConstrainedLatencyMs;

        // Lossless USB links (usb_ncm, usb_adb) do not suffer radio congestion:
        // do not drop bitrate solely from headset reprojection/stale-reuse
        // counters when transport loss and latency are clean.
        const bool immediateRecovery = sample.isUsbTransport
            ? transportRecovery
            : (transportRecovery ||
               normalized.displayedFrameAgeMs >= kRecoveryFrameAgeMs ||
               normalized.reprojectedFramesDelta >= kRecoveryReprojectedFrames ||
               normalized.staleFrameReusesDelta >= kRecoveryStaleReuses);
        const bool constrained = sample.isUsbTransport
            ? transportConstrained
            : (immediateRecovery ||
               transportConstrained ||
               averageFrameAgeMs >= kConstrainedFrameAgeMs ||
               averageReprojectedFrames >= kConstrainedReprojectedFrames ||
               averageStaleReuses >= kConstrainedStaleReuses ||
               normalized.renderPoseFallbacksDelta >= kConstrainedFallbacks);

        state_ = immediateRecovery ? State::Recovery : (constrained ? State::Constrained : State::Stable);

        const uint32_t minBitrateForLink = sample.isUsbTransport
            ? std::min(maxBitrateMbps_, std::max(minBitrateMbps_, maxBitrateMbps_ / 2u))
            : minBitrateMbps_;

        uint32_t nextBitrate = currentBitrateMbps_;
        if (state_ == State::Recovery || state_ == State::Constrained)
        {
            stableWindows_ = 0;
            const uint32_t numerator = state_ == State::Recovery ? 80u : 90u;
            nextBitrate = std::max(currentBitrateMbps_ * numerator / 100u, minBitrateForLink);
        }
        else
        {
            stableWindows_++;
            if (stableWindows_ >= kStableWindowsBeforeIncrease &&
                currentBitrateMbps_ < maxBitrateMbps_)
            {
                const uint32_t increase = std::max(currentBitrateMbps_ / 20u, 1u);
                nextBitrate = std::min(currentBitrateMbps_ + increase, maxBitrateMbps_);
                stableWindows_ = 0;
            }
        }

        if (nextBitrate != currentBitrateMbps_)
        {
            currentBitrateMbps_ = nextBitrate;
            decision.bitrateChanged = true;
        }

        UpdateResolutionTier();

        decision.targetBitrateMbps = currentBitrateMbps_;
        decision.state = state_;
        decision.profile = profile_;
        decision.targetResolutionScale = TierResolutionScale(resolutionTier_);
        return decision;
    }

private:
    enum class ResolutionTier : uint8_t
    {
        Full = 0,
        Reduced = 1,
        Minimum = 2,
    };

    static constexpr size_t kWindowSize = 5;
    static constexpr uint32_t kAbsoluteMinBitrateMbps = 1;
    static constexpr uint32_t kMinBitrateMbps = 10;
    static constexpr uint32_t kStableWindowsBeforeIncrease = 5;
    static constexpr uint32_t kMinimumProfileHoldWindows = 4;
    static constexpr float kConstrainedLatencyMs = 45.0f;
    static constexpr float kConstrainedFrameAgeMs = 55.0f;
    static constexpr float kRecoveryFrameAgeMs = 85.0f;
    static constexpr float kConstrainedReprojectedFrames = 4.0f;
    static constexpr float kConstrainedStaleReuses = 6.0f;
    static constexpr uint32_t kRecoveryReprojectedFrames = 12;
    static constexpr uint32_t kRecoveryStaleReuses = 18;
    static constexpr uint32_t kConstrainedFallbacks = 2;
    static constexpr uint32_t kRecoveryUdpRetransmits = 8;

    static Sample NormalizeSample(const Sample& raw)
    {
        Sample adjusted = raw;
        if (raw.appSubmittedFps > 0.0f && raw.targetRefreshRateHz > 0)
        {
            const float targetHz = static_cast<float>(raw.targetRefreshRateHz);
            if (raw.appSubmittedFps < targetHz * 0.95f)
            {
                // Separate app-GPU-bound frame starvation from transport pressure:
                // when the app submits below headset refresh rate, subtract the
                // expected frame shortfall and extra inter-frame display age.
                const float intervalSeconds = std::clamp(raw.reportIntervalSeconds, 0.25f, 5.0f);
                const float shortfallFrames =
                    std::max(0.0f, (targetHz - raw.appSubmittedFps) * intervalSeconds);
                const uint32_t explainedShortfall =
                    static_cast<uint32_t>(shortfallFrames * 1.15f + 2.0f);
                adjusted.reprojectedFramesDelta = raw.reprojectedFramesDelta > explainedShortfall
                    ? raw.reprojectedFramesDelta - explainedShortfall
                    : 0u;
                adjusted.staleFrameReusesDelta = raw.staleFrameReusesDelta > explainedShortfall
                    ? raw.staleFrameReusesDelta - explainedShortfall
                    : 0u;

                const float appFramePeriodMs = 1000.0f / std::max(raw.appSubmittedFps, 1.0f);
                const float displayFramePeriodMs = 1000.0f / targetHz;
                const float cadenceAgeExcessMs =
                    std::clamp(appFramePeriodMs - displayFramePeriodMs, 0.0f, 60.0f);
                adjusted.displayedFrameAgeMs =
                    std::max(0.0f, raw.displayedFrameAgeMs - cadenceAgeExcessMs);
            }
        }
        return adjusted;
    }

    template <typename Getter>
    float Average(Getter getter) const
    {
        if (samples_.empty())
        {
            return 0.0f;
        }
        float total = 0.0f;
        for (const Sample& sample : samples_)
        {
            total += getter(sample);
        }
        return total / static_cast<float>(samples_.size());
    }

    bool CanScaleResolution() const
    {
        return mode_ == Mode::Full &&
               liveReconfigureSupported_ &&
               configuredResolutionScale_ > minimumResolutionScale_ + 0.001f;
    }

    void UpdateResolutionTier()
    {
        if (!CanScaleResolution())
        {
            resolutionTier_ = ResolutionTier::Full;
            minimumProfileHoldWindows_ = 0;
            profile_ = ProfileNameForTier(resolutionTier_);
            return;
        }

        if (state_ == State::Recovery)
        {
            resolutionTier_ = ResolutionTier::Minimum;
            minimumProfileHoldWindows_ = kMinimumProfileHoldWindows;
        }
        else if (state_ == State::Constrained)
        {
            if (resolutionTier_ == ResolutionTier::Full)
            {
                resolutionTier_ = ResolutionTier::Reduced;
            }
            minimumProfileHoldWindows_ = kMinimumProfileHoldWindows;
        }
        else if (resolutionTier_ != ResolutionTier::Full)
        {
            if (minimumProfileHoldWindows_ > 0)
            {
                minimumProfileHoldWindows_--;
            }
            else if (resolutionTier_ == ResolutionTier::Minimum)
            {
                resolutionTier_ = ResolutionTier::Reduced;
                minimumProfileHoldWindows_ = kMinimumProfileHoldWindows;
            }
            else
            {
                resolutionTier_ = ResolutionTier::Full;
            }
        }

        profile_ = ProfileNameForTier(resolutionTier_);
    }

    std::string ProfileNameForTier(ResolutionTier tier) const
    {
        if (mode_ != Mode::Full || !liveReconfigureSupported_)
        {
            return "bitrate_only";
        }
        switch (tier)
        {
            case ResolutionTier::Minimum:
                return "minimum";
            case ResolutionTier::Reduced:
                return "reduced";
            case ResolutionTier::Full:
            default:
                return "full";
        }
    }

    float TierResolutionScale(ResolutionTier tier) const
    {
        if (mode_ != Mode::Full || !liveReconfigureSupported_)
        {
            return configuredResolutionScale_;
        }
        switch (tier)
        {
            case ResolutionTier::Minimum:
                return minimumResolutionScale_;
            case ResolutionTier::Reduced:
                return 0.5f * (configuredResolutionScale_ + minimumResolutionScale_);
            case ResolutionTier::Full:
            default:
                return configuredResolutionScale_;
        }
    }

    Mode mode_ = Mode::Bitrate;
    State state_ = State::Stable;
    ResolutionTier resolutionTier_ = ResolutionTier::Full;
    uint32_t currentBitrateMbps_ = 50;
    uint32_t maxBitrateMbps_ = 50;
    uint32_t minBitrateMbps_ = kMinBitrateMbps;
    float configuredResolutionScale_ = 1.0f;
    float minimumResolutionScale_ = 0.5f;
    bool liveReconfigureSupported_ = true;
    uint32_t stableWindows_ = 0;
    uint32_t minimumProfileHoldWindows_ = 0;
    std::string profile_ = "bitrate_only";
    std::deque<Sample> samples_;
};

} // namespace oxrsys::streaming_abr
