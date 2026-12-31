// This file is a part of media_kit
// (https://github.com/media-kit/media-kit).
//
// Copyright © 2021 & onwards, Hitesh Kumar Saini <saini123hitesh@gmail.com>.
// All rights reserved.
// Use of this source code is governed by MIT license that can be found in the
// LICENSE file.
#ifndef MEDIA_KIT_VIDEO_WINDOWS_COMPOSITION_TEXT_RASTERIZER_H_
#define MEDIA_KIT_VIDEO_WINDOWS_COMPOSITION_TEXT_RASTERIZER_H_

#include <d3d11.h>
#include <dwrite.h>
#include <dwrite_1.h>
#include <wrl/client.h>

#include <cstdint>
#include <list>
#include <memory>
#include <mutex>
#include <string>
#include <unordered_map>

#include "overlay_timeline.h"

namespace media_kit_video {
namespace composition {

struct TextTextureHandle {
  Microsoft::WRL::ComPtr<ID3D11ShaderResourceView> srv;
  double widthPt = 0;
  double heightPt = 0;
};

class TextRasterizer {
 public:
  TextRasterizer();
  ~TextRasterizer();

  void Initialize(ID3D11Device* device);

  void MeasureDanmaku(const std::string& text,
                      const std::string& family,
                      double fontSize,
                      double* outWidth,
                      double* outHeight);

  TextTextureHandle GetDanmakuTexture(const std::string& text,
                                      uint32_t argb,
                                      const std::string& family,
                                      double fontSize,
                                      double scale);

  bool GetSubtitleTexture(const SubtitleSnapshot& snapshot,
                          double areaW,
                          double areaH,
                          const Rect& visibleRect,
                          double scale,
                          TextTextureHandle* outTexture,
                          Rect* outRect);

  static double SubtitleTextHeightForTest(const std::string& joined,
                                         double fontSize);

 private:
  struct CachedTexture {
    Microsoft::WRL::ComPtr<ID3D11Texture2D> texture;
    Microsoft::WRL::ComPtr<ID3D11ShaderResourceView> srv;
    double widthPt = 0;
    double heightPt = 0;
    size_t costBytes = 0;
  };

  struct CacheEntry {
    std::shared_ptr<CachedTexture> value;
    std::list<std::string>::iterator lruIt;
  };

  std::wstring ResolveFamily(const std::string& family);
  Microsoft::WRL::ComPtr<IDWriteTextFormat> GetDanmakuFormat(
      const std::wstring& family,
      double fontSize);
  double MeasureGlyphHeight(const std::wstring& family, double fontSize);
  double MeasureWidthUnlocked(const std::string& text,
                              const std::wstring& familyW,
                              double size);
  bool RasterizeTextLayout(IDWriteTextLayout* layout,
                           double originXDips,
                           double originYDips,
                           double scale,
                           double widthPt,
                           double heightPt,
                           uint32_t fillArgb,
                           double strokeRadiusDips,
                           double strokeAlpha,
                           std::vector<uint8_t>* outPremulBgra);
  std::shared_ptr<CachedTexture> UploadTexture(
      ID3D11Device* device,
      const std::vector<uint8_t>& bgra,
      uint32_t pixelWidth,
      uint32_t pixelHeight,
      double widthPt,
      double heightPt);
  void PruneCacheLocked(size_t incomingCost);
  void TouchEntryLocked(const std::string& key, CacheEntry& entry);

  Microsoft::WRL::ComPtr<ID3D11Device> device_;
  Microsoft::WRL::ComPtr<IDWriteFactory> dwriteFactory_;
  Microsoft::WRL::ComPtr<IDWriteFontCollection> systemFonts_;

  std::mutex mutex_;
  std::unordered_map<std::string, std::wstring> resolvedFamilies_;
  std::unordered_map<std::string, Microsoft::WRL::ComPtr<IDWriteTextFormat>> formats_;
  std::unordered_map<std::string, double> widthCache_;
  std::unordered_map<std::string, double> glyphHeightCache_;

  std::list<std::string> lruList_;
  std::unordered_map<std::string, CacheEntry> cacheMap_;
  size_t cacheBytes_ = 0;

  std::string subtitleKey_;
  TextTextureHandle subtitleHandle_;
  Rect subtitleRect_;
};

}  // namespace composition
}  // namespace media_kit_video

#endif  // MEDIA_KIT_VIDEO_WINDOWS_COMPOSITION_TEXT_RASTERIZER_H_
