// This file is a part of media_kit
// (https://github.com/media-kit/media-kit).
//
// Copyright © 2021 & onwards, Hitesh Kumar Saini <saini123hitesh@gmail.com>.
// All rights reserved.
// Use of this source code is governed by MIT license that can be found in the
// LICENSE file.
#ifndef MEDIA_KIT_VIDEO_WINDOWS_COMPOSITION_COMPOSITION_WIRE_H_
#define MEDIA_KIT_VIDEO_WINDOWS_COMPOSITION_COMPOSITION_WIRE_H_

#include <flutter/encodable_value.h>

#include <cstdint>
#include <optional>
#include <string>

#include "overlay_timeline.h"

namespace media_kit_video {
namespace composition {

using Value = flutter::EncodableValue;
using Map = flutter::EncodableMap;

const Map* AsMap(const Value& value);
Map CopyMap(const Value& value);
const Value* Find(const Map& map, const std::string& key);
Map PayloadMap(const Map& envelope);

std::optional<std::string> StrOpt(const Value* value);
std::optional<int64_t> IntOpt(
    const Value* value,
    int64_t minValue = INT64_MIN,
    int64_t maxValue = INT64_MAX);
std::optional<double> DoubleOpt(const Value* value);
std::optional<bool> BoolOpt(const Value* value);

std::wstring WStringFromUtf8(const std::string& utf8);
std::string Utf8FromWString(const std::wstring& wide);

Value MakeInt(int64_t value);
Map RectToWire(const Rect& rect);
Map AckMap(const std::string& status);
std::wstring ResolveFontFamilyName(const std::string& family);

}  // namespace composition
}  // namespace media_kit_video

#endif  // MEDIA_KIT_VIDEO_WINDOWS_COMPOSITION_COMPOSITION_WIRE_H_
