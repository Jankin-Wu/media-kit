// This file is a part of media_kit
// (https://github.com/media-kit/media-kit).
//
// Copyright © 2021 & onwards, Hitesh Kumar Saini <saini123hitesh@gmail.com>.
// All rights reserved.
// Use of this source code is governed by MIT license that can be found in the
// LICENSE file.
#ifndef MEDIA_KIT_VIDEO_WINDOWS_COMPOSITION_DISPLAY_COLOR_POLICY_H_
#define MEDIA_KIT_VIDEO_WINDOWS_COMPOSITION_DISPLAY_COLOR_POLICY_H_

#include <string>

namespace media_kit_video {
namespace composition {

struct SourceColorMetadata {
  std::string transfer;
  std::string primaries;
  bool isPQ() const { return transfer == "pq"; }
  bool isHLG() const { return transfer == "hlg"; }
  bool isBT2020() const { return primaries == "bt.2020"; }
};

struct ColorIntent {
  std::string range = "auto";  // auto | forceSdr | preferHdr
  bool forceSdr = false;
  std::string sourceTransfer;
  std::string sourcePrimaries;
};

struct DisplayColorConfiguration {
  std::string targetPrimaries = "bt.709";
  std::string targetTransfer = "srgb";
  bool pqOutput = false;
  bool disableAutoICC = true;
  std::string targetPeak = "auto";
};

// Decides output transfer. Never guesses PQ: unknown metadata stays SDR, and
// non-BT.2020 PQ is tone-mapped to SDR because Windows DXGI PQ swapchains are
// BT.2020 containers. BT.2020 HLG is converted by mpv to PQ on the same
// BT.2020/PQ swapchain; mpv's HLG OOTF uses `target-peak` as the nominal HLG
// display luminance, so HLG always gets an explicit peak (the display peak
// when known, otherwise HLG's nominal 1000-nit reference display).
inline DisplayColorConfiguration decideDisplayColor(bool displayHasAdvancedColor,
                                                    int peakNits,
                                                    const SourceColorMetadata& source,
                                                    const ColorIntent& intent) {
  const bool forceSdr = intent.forceSdr || intent.range == "forceSdr";
  if (!forceSdr && displayHasAdvancedColor &&
      (intent.range == "preferHdr" || intent.range == "auto")) {
    if (source.isPQ() && source.isBT2020()) {
      DisplayColorConfiguration cfg;
      cfg.targetPrimaries = "bt.2020";
      cfg.targetTransfer = "pq";
      cfg.pqOutput = true;
      cfg.disableAutoICC = true;
      cfg.targetPeak = peakNits > 0 ? std::to_string(peakNits) : "auto";
      return cfg;
    }
    if (source.isHLG() && source.isBT2020()) {
      DisplayColorConfiguration cfg;
      cfg.targetPrimaries = "bt.2020";
      cfg.targetTransfer = "pq";
      cfg.pqOutput = true;
      cfg.disableAutoICC = true;
      cfg.targetPeak = peakNits > 0 ? std::to_string(peakNits) : "1000";
      return cfg;
    }
  }
  DisplayColorConfiguration sdr;
  sdr.targetPrimaries = "bt.709";
  sdr.targetTransfer = "srgb";
  sdr.pqOutput = false;
  sdr.targetPeak = "auto";
  return sdr;
}

}  // namespace composition
}  // namespace media_kit_video

#endif  // MEDIA_KIT_VIDEO_WINDOWS_COMPOSITION_DISPLAY_COLOR_POLICY_H_
