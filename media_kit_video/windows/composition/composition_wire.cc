// This file is a part of media_kit
// (https://github.com/media-kit/media-kit).
//
// Copyright © 2021 & onwards, Hitesh Kumar Saini <saini123hitesh@gmail.com>.
// All rights reserved.
// Use of this source code is governed by MIT license that can be found in the
// LICENSE file.
#include "composition_wire.h"

#include <Windows.h>

#include <cmath>

namespace media_kit_video {
namespace composition {

const Map* AsMap(const Value& value) {
  if (std::holds_alternative<Map>(value)) {
    return &std::get<Map>(value);
  }
  return nullptr;
}

Map CopyMap(const Value& value) {
  if (const Map* map = AsMap(value)) {
    return *map;
  }
  return Map{};
}

const Value* Find(const Map& map, const std::string& key) {
  const auto it = map.find(Value(key));
  if (it == map.end()) {
    return nullptr;
  }
  return &it->second;
}

Map PayloadMap(const Map& envelope) {
  if (const Value* payload = Find(envelope, "payload")) {
    if (const Map* map = AsMap(*payload)) {
      return *map;
    }
  }
  return envelope;
}

std::optional<std::string> StrOpt(const Value* value) {
  if (value == nullptr || !std::holds_alternative<std::string>(*value)) {
    return std::nullopt;
  }
  return std::get<std::string>(*value);
}

std::optional<int64_t> IntOpt(const Value* value,
                              int64_t minValue,
                              int64_t maxValue) {
  if (value == nullptr) {
    return std::nullopt;
  }
  if (std::holds_alternative<int32_t>(*value)) {
    const int64_t v = std::get<int32_t>(*value);
    return v >= minValue && v <= maxValue ? std::optional<int64_t>(v)
                                          : std::nullopt;
  }
  if (std::holds_alternative<int64_t>(*value)) {
    const int64_t v = std::get<int64_t>(*value);
    return v >= minValue && v <= maxValue ? std::optional<int64_t>(v)
                                          : std::nullopt;
  }
  if (std::holds_alternative<double>(*value)) {
    const double d = std::get<double>(*value);
    if (!std::isfinite(d) || std::floor(d) != d) {
      return std::nullopt;
    }
    // Check bounds against double range first to avoid UB on cast.
    if (d < static_cast<double>(minValue) || d > static_cast<double>(maxValue)) {
      // For INT64_MAX boundary, exact equality with maxValue as double can
      // round slightly above maxValue, so reject values outside double bounds.
      return std::nullopt;
    }
    if (d >= 9223372036854775808.0) {
      return std::nullopt;
    }
    const int64_t v = static_cast<int64_t>(d);
    return v >= minValue && v <= maxValue ? std::optional<int64_t>(v)
                                          : std::nullopt;
  }
  return std::nullopt;
}

std::optional<double> DoubleOpt(const Value* value) {
  if (value == nullptr) {
    return std::nullopt;
  }
  double result = 0;
  if (std::holds_alternative<double>(*value)) {
    result = std::get<double>(*value);
  } else if (std::holds_alternative<int32_t>(*value)) {
    result = static_cast<double>(std::get<int32_t>(*value));
  } else if (std::holds_alternative<int64_t>(*value)) {
    result = static_cast<double>(std::get<int64_t>(*value));
  } else {
    return std::nullopt;
  }
  return std::isfinite(result) ? std::optional<double>(result) : std::nullopt;
}

std::optional<bool> BoolOpt(const Value* value) {
  if (value == nullptr || !std::holds_alternative<bool>(*value)) {
    return std::nullopt;
  }
  return std::get<bool>(*value);
}

std::wstring WStringFromUtf8(const std::string& utf8) {
  if (utf8.empty()) {
    return std::wstring();
  }
  const int needed = ::MultiByteToWideChar(
      CP_UTF8, 0, utf8.data(), static_cast<int>(utf8.size()), nullptr, 0);
  if (needed <= 0) {
    return std::wstring();
  }
  std::wstring out(static_cast<size_t>(needed), L'\0');
  ::MultiByteToWideChar(CP_UTF8, 0, utf8.data(), static_cast<int>(utf8.size()),
                        out.data(), needed);
  return out;
}

std::string Utf8FromWString(const std::wstring& wide) {
  if (wide.empty()) {
    return std::string();
  }
  const int needed = ::WideCharToMultiByte(
      CP_UTF8, 0, wide.data(), static_cast<int>(wide.size()), nullptr, 0,
      nullptr, nullptr);
  if (needed <= 0) {
    return std::string();
  }
  std::string out(static_cast<size_t>(needed), '\0');
  ::WideCharToMultiByte(CP_UTF8, 0, wide.data(), static_cast<int>(wide.size()),
                        out.data(), needed, nullptr, nullptr);
  return out;
}

Value MakeInt(int64_t value) {
  return Value(value);
}

Map RectToWire(const Rect& rect) {
  Map map;
  map[Value("left")] = Value(rect.x);
  map[Value("top")] = Value(rect.y);
  map[Value("width")] = Value(rect.width);
  map[Value("height")] = Value(rect.height);
  return map;
}

Map AckMap(const std::string& status) {
  Map map;
  map[Value("ack")] = Value(status);
  return map;
}

std::wstring ResolveFontFamilyName(const std::string& family) {
  if (family.empty()) {
    return L"Microsoft YaHei";
  }
  std::wstring wide = WStringFromUtf8(family);
  // PingFang SC is Apple-only; map to a Windows CJK UI font with semibold face.
  if (family == "PingFang SC" || family == ".AppleSystemUIFont") {
    return L"Microsoft YaHei";
  }
  return wide;
}

}  // namespace composition
}  // namespace media_kit_video
